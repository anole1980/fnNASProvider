import Foundation
import CryptoKit
import Security
import CommonCrypto

// MARK: - 配置

struct FnOSConfig: Codable, Equatable {
    var host: String
    var port: Int
    var username: String
    var password: String
    var settings: ProviderSettings? = nil
    var fnId: String? = nil

    var effectiveFnId: String? {
        guard let raw = fnId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return raw
    }

    var displayAddressLabel: String {
        effectiveFnId ?? host
    }
}

// MARK: - 文件条目

struct FnOSEntry {
    let name: String
    let path: String        // 完整远端路径 volX/uid/...
    let isDirectory: Bool
    let size: Int64
    let mtime: Date
    let storageId: Int?
}

// MARK: - 错误

enum FnOSError: LocalizedError {
    case notLoggedIn
    case badResponse(String)
    case remoteError(Int, String?)
    case transport(String)
    case endpointMismatch

    var isAuthError: Bool {
        if case .remoteError(131072, _) = self { return true }
        return false
    }
    var isSessionError: Bool {
        if case .remoteError(let code, _) = self { return code == 4224 || code == 65534 }
        return false
    }
    var isTransport: Bool {
        if case .transport = self { return true }
        return false
    }
    var isNotFound: Bool {
        if case .remoteError(4100, _) = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .notLoggedIn: return "未登录"
        case .badResponse(let s): return "响应异常: \(s)"
        case .transport(let s): return "连接异常: \(s)"
        case .endpointMismatch: return "连接目标不是目标 FN ID 对应的 NAS（设备指纹不符）"
        case .remoteError(let code, let msg):
            let known: [Int: String] = [
                4100: "文件或目录不存在", 4101: "无效的文件名或路径", 4102: "已存在",
                4352: "权限不足", 4224: "未登录", 65534: "验签失败", 131072: "用户名或密码错误",
            ]
            let text = msg ?? known[code] ?? "错误码 \(code)"
            return "NAS 返回错误: \(text)"
        }
    }
}

// MARK: - 客户端

import os

final class FnOSClient: NSObject, URLSessionWebSocketDelegate, URLSessionDownloadDelegate {
    static let log = Logger(subsystem: "com.guobin.fnnas", category: "client")
    let config: FnOSConfig
    private(set) var uid: Int = 0
    private(set) var token: String = ""
    private var secretRaw = Data()

    private var wsTask: URLSessionWebSocketTask?
    private lazy var wsSession = makeSession()
    lazy var httpSession = makeSession()
    private let lock = NSLock()
    private var pending: [String: CheckedContinuation<Data, Error>] = [:]
    private var progressHandlers: [Int: Progress] = [:]
    private let reqQueue = DispatchQueue(label: "fnnas.rpc")

    private static let charSet = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"

    private let settingsProvider: (() -> ProviderSettings)?

    private var effectiveSettings: ProviderSettings {
        settingsProvider?() ?? ProviderSettings.effective(config.settings)
    }

    private let accountID: String?
    private(set) var activeEndpoint: ResolvedEndpoint?
    private var activeTransfers = 0
    private var optimizerTask: Task<Void, Never>?

    init(config: FnOSConfig, accountID: String? = nil, settingsProvider: (() -> ProviderSettings)? = nil) {
        self.config = config
        self.accountID = accountID
        self.settingsProvider = settingsProvider
        super.init()
    }

    private var baseAuthority: String {
        if let ep = activeEndpoint { return ep.authority }
        let h = config.host.contains(":") && !config.host.hasPrefix("[") ? "[\(config.host)]" : config.host
        return config.port == 443 ? h : "\(h):\(config.port)"
    }
    private var httpBase: String { "https://\(baseAuthority)" }
    private var wsBase: String { "wss://\(baseAuthority)" }
    private var authCookieHeader: String {
        let base = "fnos-token=\(token)"
        if let extra = activeEndpoint?.cookies, !extra.isEmpty { return "\(base); \(extra)" }
        return base
    }

    private func makeSession() -> URLSession {
        let cfg = URLSessionConfiguration.default
        cfg.httpShouldSetCookies = false
        cfg.timeoutIntervalForRequest = TimeInterval(effectiveSettings.requestTimeoutSec)
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }

    // 自签名证书直接放行
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    // 下载进度上报
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) { }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        lock.lock()
        let p = progressHandlers[downloadTask.taskIdentifier]
        lock.unlock()
        guard let p else { return }
        if totalBytesExpectedToWrite > 0, p.totalUnitCount != totalBytesExpectedToWrite {
            p.totalUnitCount = totalBytesExpectedToWrite
        }
        p.completedUnitCount = totalBytesWritten
    }

    // MARK: 登录

    private func openWebSocket() throws -> URLSessionWebSocketTask {
        guard let url = URL(string: "\(wsBase)/websocket?type=main") else {
            throw FnOSError.transport("WebSocket 地址无效")
        }
        var req = URLRequest(url: url)
        if activeEndpoint?.kind == "relay", let fnId = config.effectiveFnId {
            req.setValue("https://fnos.net", forHTTPHeaderField: "Origin")
            req.setValue("https://fnos.net/\(fnId)/", forHTTPHeaderField: "Referer")
            if let extra = activeEndpoint?.cookies, !extra.isEmpty {
                req.setValue(extra, forHTTPHeaderField: "Cookie")
            }
        }
        let task = wsSession.webSocketTask(with: req)
        task.resume()
        return task
    }

    private func wsSendJSON(_ dict: [String: Any]) async throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: dict)
        try await wsSendRaw(data)
        return data
    }

    private func wsSendRaw(_ data: Data) async throws {
        guard let task = wsTask, task.state == .running else {
            throw FnOSError.transport("连接未建立")
        }
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                task.send(.string(String(data: data, encoding: .utf8)!)) { err in
                    if let err { cont.resume(throwing: err) } else { cont.resume() }
                }
            }
        } catch {
            let e = error as NSError
            Self.log.error("wsSendJSON失败: \(e.code) \(e.localizedDescription, privacy: .public)")
            throw FnOSError.transport("发送失败: \(e.code) \(error.localizedDescription)")
        }
    }

    private func wsReceive(matching reqid: String, timeout: TimeInterval = 30) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            pending[reqid] = cont
            lock.unlock()
            reqQueue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                if let c = self.pending.removeValue(forKey: reqid) {
                    self.lock.unlock()
                    c.resume(throwing: FnOSError.badResponse("请求超时"))
                } else {
                    self.lock.unlock()
                }
            }
            pump()
        }
    }

    private func pump() {
        guard let task = wsTask else { return }
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                self.lock.lock()
                let all = Array(self.pending.values)
                self.pending.removeAll()
                self.lock.unlock()
                all.forEach { $0.resume(throwing: err) }
            case .success(let msg):
                if case .string(let text) = msg, let data = text.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let reqid = obj["reqid"] as? String ?? obj["backId"] as? String {
                    self.lock.lock()
                    let cont = self.pending.removeValue(forKey: reqid)
                    self.lock.unlock()
                    if let cont { cont.resume(returning: data) }
                }
                self.pump()
            }
        }
    }

    func login() async throws {
        guard let fnId = config.effectiveFnId else {
            try await loginOnCurrentEndpoint()
            return
        }

        var candidates = await FNConnectResolver.shared.orderedCandidates(fnId: fnId)
        guard !candidates.isEmpty else {
            throw FnOSError.transport("FN ID \(fnId) 未找到可用连接通道")
        }
        // 当前已在局域网直连时优先保持原端点，避免多网卡场景来回跳
        if let cur = activeEndpoint, cur.kind == "lan", let idx = candidates.firstIndex(of: cur), idx != 0 {
            candidates.remove(at: idx)
            candidates.insert(cur, at: 0)
        }

        let expectedMachine = FNConnectResolver.shared.cachedEntry(for: fnId)?.machineID
        var lastError: Error = FnOSError.transport("无可用端点")
        for ep in candidates {
            activeEndpoint = ep
            do {
                let machineID = try await loginOnCurrentEndpoint()
                if let expected = expectedMachine, !expected.isEmpty,
                   let got = machineID, !got.isEmpty, expected != got, ep.kind != "relay" {
                    wsTask?.cancel(with: .goingAway, reason: nil)
                    token = ""
                    secretRaw = Data()
                    throw FnOSError.endpointMismatch
                }
                Self.log.info("FN ID 通道已连接: \(ep.channelSummary, privacy: .public)")
                FNConnectResolver.shared.recordSuccess(fnId: fnId, machineID: machineID,
                                                       endpoints: [ep] + candidates.filter { $0 != ep })
                if let accountID {
                    SharedConfig.saveChannelStatus(accountID: accountID, status: ChannelStatus(
                        kind: ep.kind, channel: ep.channelName, endpoint: ep.host,
                        updatedAt: Date().timeIntervalSince1970))
                }
                startChannelOptimizer(fnId: fnId)
                return
            } catch {
                lastError = error
                Self.log.error("FN ID 候选 \(ep.host, privacy: .public) 登录失败: \(String(describing: error), privacy: .public)")
            }
        }
        activeEndpoint = nil
        throw lastError
    }

    @discardableResult
    private func loginOnCurrentEndpoint() async throws -> String? {
        wsTask?.cancel(with: .goingAway, reason: nil)
        token = ""
        secretRaw = Data()
        wsTask = try openWebSocket()

        // 1. RSA 公钥
        let pubReqID = newReqID()
        try await wsSendJSON(["req": "util.crypto.getRSAPub", "reqid": pubReqID])
        let pubReply = try await wsReceive(matching: pubReqID)
        guard let pubObj = try? JSONSerialization.jsonObject(with: pubReply) as? [String: Any],
              let pubPEM = pubObj["pub"] as? String,
              let si = pubObj["si"] as? String else {
            throw FnOSError.badResponse("获取 RSA 公钥失败")
        }
        let secKey = try Self.loadRSAPublicKey(pem: pubPEM)

        // 2. 加密登录
        let reqid = newReqID()
        let payload: [String: Any] = [
            "req": "user.login", "reqid": reqid,
            "user": config.username, "password": config.password,
            "deviceType": "Browser", "deviceName": "macOS-FnNASProvider",
            "stay": true, "si": si,
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: payload)
        let keyStr = String((0..<32).map { _ in Self.charSet.randomElement()! })
        let aesKey = Data(keyStr.utf8)
        var iv = Data(count: 16)
        _ = iv.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }

        let cipher = try Self.aesCBC(data: payloadData, key: aesKey, iv: iv, encrypt: true)
        let rsaEnc = try Self.rsaEncrypt(data: Data(keyStr.utf8), key: secKey)
        try await wsSendJSON([
            "req": "encrypted",
            "iv": iv.base64EncodedString(),
            "rsa": rsaEnc.base64EncodedString(),
            "aes": cipher.base64EncodedString(),
        ])
        let reply = try await wsReceive(matching: reqid)
        guard let obj = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              obj["result"] as? String == "succ" else {
            let errno = (try? JSONSerialization.jsonObject(with: reply) as? [String: Any])?["errno"] as? Int
            throw FnOSError.remoteError(errno ?? -1, errno == 131072 ? "用户名或密码错误" : nil)
        }
        uid = obj["uid"] as? Int ?? 0
        token = obj["token"] as? String ?? ""
        guard let secretB64 = obj["secret"] as? String,
              let encSecret = Data(base64Encoded: secretB64) else {
            throw FnOSError.badResponse("缺少 secret")
        }
        secretRaw = try Self.aesCBC(data: encSecret, key: aesKey, iv: iv, encrypt: false)
        Self.log.info("登录成功 uid=\(self.uid, privacy: .public)")
        startPing()
        return obj["machineId"] as? String
    }

    /// 处于 relay 时后台定期检查局域网直连是否恢复，空闲时自动回切。
    private func startChannelOptimizer(fnId: String) {
        optimizerTask?.cancel()
        optimizerTask = nil
        guard activeEndpoint?.kind == "relay",
              ProcessInfo.processInfo.environment["FNCONNECT_FORCE_RELAY"] != "1" else { return }
        optimizerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 45_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard self.activeEndpoint?.kind == "relay" else { return }
                let busy: Bool = self.lock.withLock {
                    self.activeTransfers > 0 || !self.pending.isEmpty
                }
                if busy { continue }
                let lanCands = await FNConnectResolver.shared.orderedCandidates(fnId: fnId, lanOnly: true)
                guard let lan = lanCands.first(where: { $0.kind == "lan" }) else { continue }
                let prevEndpoint = self.activeEndpoint
                self.activeEndpoint = lan
                do {
                    _ = try await self.loginOnCurrentEndpoint()
                    Self.log.info("已回切局域网直连: \(lan.host, privacy: .public)")
                    if let aid = self.accountID {
                        SharedConfig.saveChannelStatus(accountID: aid, status: ChannelStatus(
                            kind: lan.kind, channel: lan.channelName, endpoint: lan.host,
                            updatedAt: Date().timeIntervalSince1970))
                    }
                    return
                } catch {
                    Self.log.error("局域网回切失败，保持中转: \(String(describing: error), privacy: .public)")
                    self.activeEndpoint = prevEndpoint
                    _ = try? await self.loginOnCurrentEndpoint()
                }
            }
        }
    }

    private var pingTask: Task<Void, Never>?
    private func startPing() {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 55_000_000_000)
                // ping 失败说明连接已死：主动断开，让下次 rpc 走快速重连路径
                self.wsTask?.sendPing { [weak self] err in
                    if err != nil { self?.wsTask?.cancel(with: .goingAway, reason: nil) }
                }
            }
        }
    }

    // MARK: RPC

    private func newReqID() -> String {
        String(format: "%024llx", UInt64.random(in: 1...UInt64.max))
    }

    @discardableResult
    func rpc(_ req: String, _ params: [String: Any?] = [:]) async throws -> [String: Any] {
        var lastError: Error = FnOSError.transport("未知连接错误")
        for attempt in 1...3 {
            do {
                return try await rpcOnce(req, params)
            } catch {
                let e = error
                // 远端业务错误（权限/不存在/参数等）直接抛出；传输层/会话错误重连后重试
                if let f = e as? FnOSError, !(f.isTransport || f.isSessionError) {
                    if case .notLoggedIn = f {} else { throw e }
                }
                lastError = e
                if attempt == 3 { break }
                Self.log.error("rpc \(req, privacy: .public) 第\(attempt)次失败(\(String(describing: lastError), privacy: .public))，重连重试")
                try await reconnect()
            }
        }
        Self.log.error("rpc \(req, privacy: .public) 三次重试后仍失败: \(String(describing: lastError), privacy: .public)")
        throw lastError
    }

    /// 断线重连（并发去重：多个调用共享同一次重连）
    private let connLock = NSLock()
    private var reconnectTask: Task<Void, Error>?
    private var reconnectGen = 0

    private func reconnect() async throws {
        let (task, gen): (Task<Void, Error>, Int) = connLock.withLock {
            if reconnectTask == nil {
                reconnectTask = Task { [weak self] () throws -> Void in
                    guard let self else { return }
                    try await self.login()
                }
                reconnectGen &+= 1
            }
            return (reconnectTask!, reconnectGen)
        }
        defer { connLock.withLock { if reconnectGen == gen { reconnectTask = nil } } }
        do {
            try await task.value
        } catch let e as FnOSError {
            throw e
        } catch {
            throw FnOSError.transport("重连失败: \(error.localizedDescription)")
        }
    }

    /// 供非 rpc 通道（缩略图等纯 HTTP 请求）在 token 失效时强制重登。
    /// rpc 有会话错误自动重连，但 getIcon 等直连接口失败即 404，必须显式刷新。
    func refreshSession() async throws {
        try await reconnect()
    }

    private func rpcOnce(_ req: String, _ params: [String: Any?]) async throws -> [String: Any] {
        guard !token.isEmpty, !secretRaw.isEmpty else { throw FnOSError.notLoggedIn }
        var dict: [String: Any] = ["req": req, "reqid": newReqID()]
        for (k, v) in params where v != nil { dict[k] = v! }
        let payloadData = try JSONSerialization.data(withJSONObject: dict)
        let sig = try Self.hmacSHA256Base64(payloadData, key: secretRaw)
        let signed = sig.data(using: .utf8)! + payloadData
        let reqid = dict["reqid"] as! String
        try await wsSendRaw(signed)
        let reply: Data
        do {
            reply = try await wsReceive(matching: reqid, timeout: 120)
        } catch let e as FnOSError {
            throw e
        } catch {
            throw FnOSError.transport("接收失败: \(error.localizedDescription)")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            throw FnOSError.badResponse("响应解析失败")
        }
        if obj["errno"] != nil && (obj["errno"] as? Int ?? 0) != 0 {
            throw FnOSError.remoteError(obj["errno"] as! Int, obj["errmsg"] as? String)
        }
        if let result = obj["result"] as? String, result == "fail" {
            throw FnOSError.remoteError(-1, obj["result"] as? String)
        }
        return obj
    }

    // MARK: 文件操作

    private func homePath(for entry: [String: Any]) -> String {
        if let v = entry["v"] as? Int { return "vol\(v)/\(uid)" }
        return "vol0/\(uid)"
    }

    func list(_ path: String?) async throws -> [FnOSEntry] {
        let resp = try await rpc("file.ls", ["path": path])
        guard let files = resp["files"] as? [[String: Any]] else { return [] }
        let prefix = path
        return files.map { e in
            let name = e["name"] as? String ?? ""
            let full = path == nil ? "\(homePath(for: e))/\(name)" : "\(prefix!)/\(name)"
            let isDir = (e["dir"] as? Int) == 1 || (e["dir"] as? Bool) == true
            let size = (e["size"] as? Int).map(Int64.init) ?? (e["size"] as? Int64) ?? 0
            let mtim = (e["mtim"] as? Int).map(TimeInterval.init) ?? (e["mtim"] as? Double) ?? 0
            return FnOSEntry(name: name, path: full, isDirectory: isDir,
                             size: size, mtime: Date(timeIntervalSince1970: mtim),
                             storageId: e["v"] as? Int)
        }
    }

    func mkdir(_ path: String) async throws {
        try await rpc("file.mkdir", ["path": path])
    }

    func rename(_ path: String, to newName: String) async throws {
        try await rpc("file.rename", ["path": path, "newName": newName])
    }

    func remove(_ paths: [String], moveToTrashbin: Bool = true) async throws {
        try await rpc("file.rm", ["files": paths, "moveToTrashbin": moveToTrashbin])
    }

    func move(_ paths: [String], to destDir: String) async throws {
        try await rpc("file.mv", ["files": paths, "pathTo": destDir, "overwrite": false])
    }

    func downloadURL(for path: String) async throws -> URL {
        let resp = try await rpc("file.download", ["files": [path]])
        guard let arr = resp["download"] as? [[String: Any]],
              let uri = arr.first?["uri"] as? String else {
            throw FnOSError.badResponse("未取得下载地址")
        }
        if uri.hasPrefix("http://") || uri.hasPrefix("https://") {
            // 服务端若返回绝对 URI，替换 authority 为当前活动通道，避免 relay 下返回不可达的内网地址
            if var comps = URLComponents(string: uri),
               let base = URLComponents(string: httpBase) {
                comps.scheme = base.scheme
                comps.host = base.host
                comps.port = base.port
                if let u = comps.url { return u }
            }
        }
        guard let u = URL(string: "\(httpBase)\(uri)") else {
            throw FnOSError.badResponse("下载地址无效")
        }
        return u
    }

    func download(to fileURL: URL, remotePath: String, resumeFrom: Int64 = 0, progress: Progress? = nil,
                  expectedSize: Int64? = nil) async throws {
        lock.withLock { activeTransfers += 1 }
        defer { lock.withLock { activeTransfers -= 1 } }
        let url = try await downloadURL(for: remotePath)
        var req = URLRequest(url: url)
        req.setValue(authCookieHeader, forHTTPHeaderField: "Cookie")
        if resumeFrom > 0 {
            req.setValue("bytes=\(resumeFrom)-", forHTTPHeaderField: "Range")
        }
        var urlSessionTask: URLSessionDownloadTask?
        let (tmpURL, response): (URL, URLResponse) = try await withCheckedThrowingContinuation { cont in
            let task = httpSession.downloadTask(with: req) { url, resp, err in
                if let err {
                    cont.resume(throwing: err)
                } else if let url, let resp {
                    cont.resume(returning: (url, resp))
                } else {
                    cont.resume(throwing: FnOSError.badResponse("下载失败: 无结果"))
                }
            }
            urlSessionTask = task
            if let progress {
                lock.withLock { progressHandlers[task.taskIdentifier] = progress }
                // 系统取消（如请求进程退出）时立即中断传输
                progress.cancellationHandler = { task.cancel() }
            }
            task.resume()
        }
        defer {
            if let t = urlSessionTask {
                _ = lock.withLock { progressHandlers.removeValue(forKey: t.taskIdentifier) }
            }
        }
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200 || (resumeFrom > 0 && http.statusCode == 206) else {
            throw FnOSError.badResponse("下载失败 HTTP \(response)")
        }
        // 服务器偶发以 200 返回 JSON/HTML 错误页（曾实测 736 字节），绝不能当文件内容落盘
        if let ct = http.value(forHTTPHeaderField: "Content-Type"),
           ct.contains("application/json") || ct.contains("text/html") {
            try? FileManager.default.removeItem(at: tmpURL)
            throw FnOSError.badResponse("下载返回错误页 Content-Type=\(ct)")
        }
        if let expected = expectedSize {
            let attrs = try? FileManager.default.attributesOfItem(atPath: tmpURL.path)
            let got = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            if got != expected - resumeFrom {
                try? FileManager.default.removeItem(at: tmpURL)
                throw FnOSError.badResponse("下载大小不符: 实际 \(got) / 期望 \(expected - resumeFrom)")
            }
        }
        // 错误页可能不带 JSON Content-Type（且大小恰好一致），补充内容嗅探兜底
        if let fh = try? FileHandle(forReadingFrom: tmpURL) {
            let head = fh.readData(ofLength: 64)
            try? fh.close()
            if let s = String(data: head, encoding: .utf8),
               s.hasPrefix("{") && s.contains("\"errno\"") {
                try? FileManager.default.removeItem(at: tmpURL)
                throw FnOSError.badResponse("下载返回错误页(内容嗅探)")
            }
        }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if resumeFrom > 0, FileManager.default.fileExists(atPath: fileURL.path) {
            // 追加到已有文件
            let fh = try FileHandle(forWritingTo: fileURL)
            defer { try? fh.close() }
            let data = try Data(contentsOf: tmpURL)
            try fh.seek(toOffset: UInt64(resumeFrom))
            try fh.write(contentsOf: data)
            try FileManager.default.removeItem(at: tmpURL)
        } else {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            try FileManager.default.moveItem(at: tmpURL, to: fileURL)
        }
    }

    /// 按字节区间下载（Range 请求），返回数据。服务器不支持 Range 或区间越界时抛错。
    func downloadRange(remotePath: String, start: Int64, maxLength: Int64) async throws -> Data {
        lock.withLock { activeTransfers += 1 }
        defer { lock.withLock { activeTransfers -= 1 } }
        let url = try await downloadURL(for: remotePath)
        var req = URLRequest(url: url)
        req.timeoutInterval = TimeInterval(effectiveSettings.partialTimeoutSec)
        req.setValue(authCookieHeader, forHTTPHeaderField: "Cookie")
        req.setValue("bytes=\(start)-\(start + maxLength - 1)", forHTTPHeaderField: "Range")
        let (tmpURL, response) = try await httpSession.download(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw FnOSError.badResponse("Range 下载失败: 无响应")
        }
        guard http.statusCode == 206 else {
            try? FileManager.default.removeItem(at: tmpURL)
            throw FnOSError.badResponse("Range 下载失败 HTTP \(http.statusCode)")
        }
        let data = try Data(contentsOf: tmpURL)
        try? FileManager.default.removeItem(at: tmpURL)
        // NAS 偶发以 HTTP 206 返回错误页（曾实测 736 字节 JSON），长度恰好匹配时无法靠
        // 大小校验拦截，必须嗅探内容
        if let head = String(data: data.prefix(64), encoding: .utf8) {
            let lower = head.lowercased()
            if (head.hasPrefix("{") && head.contains("\"errno\""))
                || lower.contains("<html") || lower.contains("<!doctype html") {
                throw FnOSError.badResponse("Range 下载返回错误页: \(head.prefix(60))")
            }
        }
        return data
    }

    /// 分块上传（第一块走临时路径，后续块带 Trim-From 偏移走最终路径），
    /// 块失败时按远端实际大小自动续传，最多重试 5 次。
    func upload(localURL: URL, destPath: String) async throws {
        lock.withLock { activeTransfers += 1 }
        defer { lock.withLock { activeTransfers -= 1 } }
        let attr = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let size = (attr[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attr[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
        guard size > 0 else { return }

        let resp = try await rpc("file.checkUpload",
                                 ["size": Int(size), "path": destPath, "overwrite": true])
        guard let uploadName = resp["uploadName"] as? String else {
            throw FnOSError.badResponse("checkUpload 未返回 uploadName")
        }
        let dir = (destPath as NSString).deletingLastPathComponent
        let tempPath = "\(dir)/\(uploadName)"

        let chunkSize: Int64 = Int64(max(4, effectiveSettings.uploadChunkMB)) * 1024 * 1024
        var offset: Int64 = 0
        var retries = 0
        while offset < size {
            let end = min(offset + chunkSize, size)
            let trimPath = offset == 0 ? tempPath : destPath
            do {
                try await uploadChunk(localURL: localURL, range: offset..<end,
                                      from: offset, trimPath: trimPath, mtime: mtime)
                offset = end
                retries = 0
            } catch {
                retries += 1
                guard retries <= 5 else { throw error }
                // 查询远端实际大小，从断点继续
                if let remote = try? await remoteFileSize(destPath),
                   remote > offset, remote < size {
                    offset = remote
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        // 清理服务端分片残留（直接删除，不进回收站）
        var leftovers = [tempPath]
        for i in 1...3 { leftovers.append("\(destPath).~#\(i)") }
        try? await remove(leftovers, moveToTrashbin: false)
    }

    /// 获取缩略图（/thumb/getIcon，size: list|medium|big；小尺寸 list 可能 404，调用方需容错）
    func thumbnail(for path: String, quality: String) async throws -> Data {
        var comps = URLComponents(string: "\(httpBase)/thumb/getIcon")!
        comps.queryItems = [
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "size", value: quality),
            URLQueryItem(name: "token", value: token),
        ]
        var req = URLRequest(url: comps.url!)
        req.timeoutInterval = TimeInterval(effectiveSettings.requestTimeoutSec)
        req.setValue(authCookieHeader, forHTTPHeaderField: "Cookie")
        let (data, response) = try await httpSession.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw FnOSError.badResponse("缩略图 HTTP \(code) bytes=\(data.count)")
        }
        return data
    }

    /// 查询远端文件大小（经父目录枚举）
    func remoteFileSize(_ path: String) async throws -> Int64? {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let entries = try await list(parent)
        return entries.first { $0.name == name }?.size
    }

    private func uploadChunk(localURL: URL, range: Range<Int64>, from: Int64,
                             trimPath: String, mtime: TimeInterval) async throws {
        let boundary = "trim-upload-file"
        let fileName = (trimPath as NSString).lastPathComponent
        var head = "--\(boundary)\r\n"
        head += "Content-Disposition: form-data; name=\"trim-upload-file\"; filename=\"\(fileName)\"\r\n"
        head += "Content-Type: application/octet-stream\r\n\r\n"
        let tail = "\r\n--\(boundary)--\r\n"

        let bodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fnnas-up-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: bodyURL.path, contents: nil)
        let out = try FileHandle(forWritingTo: bodyURL)
        defer { try? out.close(); try? FileManager.default.removeItem(at: bodyURL) }
        try out.write(contentsOf: Data(head.utf8))
        let src = try FileHandle(forReadingFrom: localURL)
        defer { try? src.close() }
        try src.seek(toOffset: UInt64(range.lowerBound))
        var remaining = range.upperBound - range.lowerBound
        while remaining > 0 {
            let n = min(remaining, Int64(1 << 20))
            let data = try src.read(upToCount: Int(n)) ?? Data()
            if data.isEmpty { break }
            try out.write(contentsOf: data)
            remaining -= Int64(data.count)
        }
        try out.write(contentsOf: Data(tail.utf8))
        try out.close()

        let enc = Self.jsEncodeURI(trimPath)
        let sign = try Self.hmacSHA256Base64(Data(enc.utf8), key: secretRaw)
        var req = URLRequest(url: URL(string: "\(httpBase)/upload")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue(enc, forHTTPHeaderField: "Trim-Path")
        req.setValue(String(from), forHTTPHeaderField: "Trim-From")
        req.setValue("true", forHTTPHeaderField: "Trim-Overwrite")
        req.setValue(String(Int(mtime)), forHTTPHeaderField: "Trim-Mtim")
        req.setValue(token, forHTTPHeaderField: "Trim-Token")
        req.setValue(sign, forHTTPHeaderField: "Trim-Sign")
        let (data, response) = try await httpSession.upload(for: req, fromFile: bodyURL)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw FnOSError.badResponse("上传分块失败 HTTP \(response): \(String(data: data, encoding: .utf8) ?? "")")
        }
    }

    // MARK: - 加密工具

    static func hmacSHA256Base64(_ data: Data, key: Data) throws -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: [UInt8](data), using: SymmetricKey(data: key))
        return Data(mac).base64EncodedString()
    }

    static func aesCBC(data: Data, key: Data, iv: Data, encrypt: Bool) throws -> Data {
        var out = Data(count: data.count + 32)
        var outLen = 0
        let outCount = out.count
        let status = out.withUnsafeMutableBytes { ob in
            data.withUnsafeBytes { db in
                iv.withUnsafeBytes { ib in
                    key.withUnsafeBytes { kb in
                        CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                                CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                kb.baseAddress, key.count,
                                ib.baseAddress,
                                db.baseAddress, data.count,
                                ob.baseAddress, outCount, &outLen)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw FnOSError.badResponse("AES 失败 \(status)") }
        out = out.prefix(outLen)
        return out
    }

    static func rsaEncrypt(data: Data, key: SecKey) throws -> Data {
        var err: Unmanaged<CFError>?
        guard let out = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, data as CFData, &err) else {
            let desc = err?.takeRetainedValue().localizedDescription ?? "unknown"
            throw FnOSError.badResponse("RSA 加密失败: \(desc)")
        }
        return out as Data
    }

    // SPKI PEM → SecKey (RSA PKCS1)
    static func loadRSAPublicKey(pem: String) throws -> SecKey {
        let b64 = pem
            .components(separatedBy: .newlines)
            .filter { !$0.contains("-----") }
            .joined()
        guard let der = Data(base64Encoded: b64) else { throw FnOSError.badResponse("PEM 解析失败") }
        let pkcs1 = try extractPKCS1(fromSPKI: der)
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(pkcs1 as CFData,
                                             [kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                              kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary,
                                             &err) else {
            throw FnOSError.badResponse("RSA 公钥解析失败")
        }
        return key
    }

    private static func derLength(_ data: Data, offset: Int) -> (Int, Int) { // (value, nextOffset)
        let b = [UInt8](data)
        let first = b[offset]
        if first & 0x80 == 0 { return (Int(first), offset + 1) }
        let n = Int(first & 0x7f)
        var v = 0
        for i in 0..<n { v = (v << 8) | Int(b[offset + 1 + i]) }
        return (v, offset + 1 + n)
    }

    private static func extractPKCS1(fromSPKI der: Data) throws -> Data {
        let b = [UInt8](der)
        guard b[0] == 0x30 else { throw FnOSError.badResponse("DER 异常") }
        let (_, content1) = derLength(der, offset: 1)          // AlgorithmIdentifier TLV 起点
        guard b[content1] == 0x30 else { throw FnOSError.badResponse("DER 异常") }
        let (algLen, content2) = derLength(der, offset: content1 + 1)
        let bitStringOffset = content2 + algLen
        guard bitStringOffset < b.count, b[bitStringOffset] == 0x03 else {
            throw FnOSError.badResponse("未找到 BIT STRING")
        }
        let (bitLen, bitContent) = derLength(der, offset: bitStringOffset + 1)
        let start = bitContent + 1 // 跳过 unused bits 字节
        return Data(b[start..<(bitContent + bitLen)])
    }

    // JS encodeURI 语义
    static func jsEncodeURI(_ s: String) -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'();/?:@&=+$,#")
        var out = ""
        for byte in s.utf8 {
            let c = Character(UnicodeScalar(byte))
            if allowed.contains(c) { out.append(c) }
            else { out += String(format: "%%%02X", byte) }
        }
        return out
    }
}
