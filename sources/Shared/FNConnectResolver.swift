import Foundation
import CommonCrypto

struct ResolvedEndpoint: Codable, Equatable {
    var kind: String    // lan / public / ddns / relay
    var host: String    // 裸主机名或 IP（IPv6 不带方括号）
    var port: Int       // relay 固定 443；直连用 httpsPort
    var cookies: String = ""

    var urlHost: String {
        host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    }
    var authority: String {
        port == 443 ? urlHost : "\(urlHost):\(port)"
    }
    var httpBase: String { "https://\(authority)" }
    var wsBase: String { "wss://\(authority)" }

    var channelName: String {
        switch kind {
        case "lan": return "局域网直连"
        case "public": return "公网直连"
        case "ddns": return "DDNS 直连"
        default: return "FN Connect 中转"
        }
    }

    var channelSummary: String { "\(channelName) (\(host))" }
}

struct FNConnectLookupInfo {
    var relays: [String]
    var lanIPv4: [String]
    var publicIPs: [String]
    var ddns: [String]
    var httpsPort: Int
}

private final class TrustAllProbeDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

final class FNConnectResolver {
    private static let authxPrefix = "NDzZTVxnRKP8Z0jXg1VAMonaG8akvh"
    private static let apiKey = "zIGtkc3dqZnJpd29qZXJqa2w7c"

    private let delegate = TrustAllProbeDelegate()
    private lazy var directSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpShouldSetCookies = false
        cfg.timeoutIntervalForRequest = 5
        // 直连候选不走系统代理，避免代理/VPN 把局域网地址代理失败
        cfg.connectionProxyDictionary = [:]
        return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }()
    private lazy var cloudSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpShouldSetCookies = false
        cfg.timeoutIntervalForRequest = 12
        return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }()

    static let shared = FNConnectResolver()
    private init() {}

    // MARK: - 缓存（按 fnId 存于 sidecar 文件，不触碰 config.json mtime）

    private struct CacheFile: Codable {
        var entries: [String: Entry]
    }
    struct Entry: Codable {
        var machineID: String?
        var lastEndpoints: [ResolvedEndpoint]
        var updatedAt: TimeInterval
    }

    private var cacheURL: URL {
        URL(fileURLWithPath: SharedConfig.appSupportDir, isDirectory: true)
            .appendingPathComponent("fnconnect-cache.json")
    }
    private let cacheLock = NSLock()

    private func loadCacheFile() -> CacheFile {
        guard let data = FileManager.default.contents(atPath: cacheURL.path),
              let decoded = try? JSONDecoder().decode(CacheFile.self, from: data) else {
            return CacheFile(entries: [:])
        }
        return decoded
    }

    func cachedEntry(for fnId: String) -> Entry? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return loadCacheFile().entries[fnId]
    }

    func recordSuccess(fnId: String, machineID: String?, endpoints: [ResolvedEndpoint]) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        var file = loadCacheFile()
        var e = file.entries[fnId] ?? Entry(machineID: nil, lastEndpoints: [], updatedAt: 0)
        if e.machineID == nil || e.machineID?.isEmpty == true, let machineID, !machineID.isEmpty {
            e.machineID = machineID
        }
        e.lastEndpoints = Array(endpoints.prefix(6))
        e.updatedAt = Date().timeIntervalSince1970
        file.entries[fnId] = e
        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(file) {
            try? data.write(to: cacheURL, options: .atomic)
        }
    }

    // MARK: - 定位接口

    func lookup(fnId: String) async throws -> FNConnectLookupInfo {
        guard let url = URL(string: "https://fnos.net/api/v1/fn/con") else {
            throw FnOSError.transport("定位 URL 构造失败")
        }
        let body = try JSONSerialization.data(withJSONObject: ["fnId": fnId], options: [])
        let nonce = String(Int.random(in: 100000...999999))
        let ts = String(Int64(Date().timeIntervalSince1970 * 1000))
        let bodyHash = md5Hex(body)
        let signingText = "\(Self.authxPrefix)_/api/v1/fn/con_\(nonce)_\(ts)_\(bodyHash)_\(Self.apiKey)"
        let sign = md5Hex(Data(signingText.utf8))
        let fnSign = sha256Hex("trim_connect`\(fnId)`\(ts)`anna")

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("nonce=\(nonce)&timestamp=\(ts)&sign=\(sign)", forHTTPHeaderField: "authx")
        req.setValue(fnSign, forHTTPHeaderField: "fn-sign")
        req.setValue("https://fnos.net", forHTTPHeaderField: "Origin")
        req.setValue("https://fnos.net/\(fnId)/", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) FnNASProvider/1.0", forHTTPHeaderField: "User-Agent")

        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await cloudSession.data(for: req)
        } catch {
            throw FnOSError.transport("FN ID 定位网络失败: \(error.localizedDescription)")
        }
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw FnOSError.transport("FN ID 定位 HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["code"] as? Int == 0,
              let d = obj["data"] as? [String: Any] else {
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] ?? -1
            throw FnOSError.badResponse("FN ID 定位返回异常 code=\(code)（FN ID 可能不存在或未开启远程访问）")
        }

        let portDict = d["port"] as? [String: Any]
        let httpsPort = intValue(portDict?["httpsPort"]) ?? 5667
        let relays = hostList(d["fn"])
        let lan4 = hostList(d["ipv4"]).filter { !$0.hasPrefix("169.254.") && $0 != "0.0.0.0" }
        let pub = hostList(d["publicIpv4"]) + hostList(d["publicIpv6"]).filter { $0 != "::" }
        let ddns = hostList(d["ddns"])
        return FNConnectLookupInfo(relays: relays, lanIPv4: lan4, publicIPs: pub, ddns: ddns, httpsPort: httpsPort)
    }

    // MARK: - 候选排序与可达性探测

    /// 返回按优先级排列的候选：局域网直连 > 公网/DDNS 直连 > relay。所有返回的候选均经过基础探测（relay 未过 /trimcon 也会兜底带上）。
    func orderedCandidates(fnId: String, forceRelay: Bool = false, lanOnly: Bool = false) async -> [ResolvedEndpoint] {
        let forceRelay = forceRelay || ProcessInfo.processInfo.environment["FNCONNECT_FORCE_RELAY"] == "1"
        do {
            let info = try await lookup(fnId: fnId)
            let relays = Array(info.relays.prefix(4)).map { ResolvedEndpoint(kind: "relay", host: $0, port: 443) }
            if forceRelay {
                return await probeRelays(relays, fnId: fnId)
            }

            let localPrefix = Self.localIPv4Prefixes()
            let lanHosts = info.lanIPv4.sorted { a, b in
                Self.lanScore(a, localPrefixes: localPrefix) > Self.lanScore(b, localPrefixes: localPrefix)
            }
            var direct: [(Int, ResolvedEndpoint)] = []
            for h in lanHosts {
                direct.append((direct.count, ResolvedEndpoint(kind: "lan", host: h, port: info.httpsPort)))
            }
            if !lanOnly {
                for h in info.publicIPs.prefix(4) {
                    direct.append((direct.count, ResolvedEndpoint(kind: "public", host: h, port: info.httpsPort)))
                }
                for h in info.ddns.prefix(2) {
                    direct.append((direct.count, ResolvedEndpoint(kind: "ddns", host: h, port: info.httpsPort)))
                }
            }

            let directSnapshot = direct
            async let probedDirect = probeDirectBatch(directSnapshot, timeout: lanOnly ? 1.8 : 2.4)
            async let probedRelays = lanOnly ? [ResolvedEndpoint]() : probeRelays(relays, fnId: fnId)
            let liveDirect = await probedDirect
            let liveRelays = await probedRelays

            let liveLAN = liveDirect.filter { $0.kind == "lan" }
            let liveOther = liveDirect.filter { $0.kind != "lan" }
            var out = liveLAN + liveOther
            if !lanOnly {
                // 直连候选为空或稍后全部登录失败时，relay 兜底
                out += liveRelays
            }
            return Array(out.prefix(8))
        } catch {
            // 定位服务不可达（如纯局域网无外网）：回退上次解析成功的端点
            let cached = cachedEntry(for: fnId)?.lastEndpoints ?? []
            return Array(cached.filter { !lanOnly || $0.kind == "lan" }.prefix(6))
        }
    }

    private func probeDirectBatch(_ items: [(Int, ResolvedEndpoint)], timeout: TimeInterval) async -> [ResolvedEndpoint] {
        guard !items.isEmpty else { return [] }
        return await withTaskGroup(of: (Int, ResolvedEndpoint)?.self, returning: [ResolvedEndpoint].self) { group in
            for item in items {
                group.addTask { [self] in
                    guard let probed = await self.probeEndpoint(item.1, fnId: nil, timeout: timeout) else { return nil }
                    return (item.0, probed)
                }
            }
            var results: [(Int, ResolvedEndpoint)] = []
            for await r in group {
                if let r { results.append(r) }
            }
            // 稳定排序：按候选原有优先级（子网匹配度/类型），而非谁先回包
            return results.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }

    private func probeRelays(_ relays: [ResolvedEndpoint], fnId: String) async -> [ResolvedEndpoint] {
        guard !relays.isEmpty else { return [] }
        return await withTaskGroup(of: (Int, ResolvedEndpoint)?.self) { group -> [ResolvedEndpoint] in
            for (idx, r) in relays.enumerated() {
                group.addTask { [self] in
                    let probed = await self.probeEndpoint(r, fnId: fnId, timeout: 3.0)
                    return (idx, probed ?? r)
                }
            }
            var results: [(Int, ResolvedEndpoint)] = []
            for await r in group {
                if let r { results.append(r) }
            }
            return results.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }

    /// 用轻量 /trimcon 探测候选是否存活；成功返回附带 cookie 的端点，失败返回 nil。
    private func probeEndpoint(_ ep: ResolvedEndpoint, fnId: String?, timeout: TimeInterval) async -> ResolvedEndpoint? {
        guard let url = URL(string: "\(ep.httpBase)/trimcon") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        if ep.kind == "relay", let fnId {
            req.setValue("https://fnos.net", forHTTPHeaderField: "Origin")
            req.setValue("https://fnos.net/\(fnId)/", forHTTPHeaderField: "Referer")
        }
        do {
            let (data, resp) = try await directSession.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            // relay 探测时避免把引导页当可用中继（trimcon 应为空体或非 HTML）
            let ct = http.value(forHTTPHeaderField: "Content-Type") ?? ""
            if ep.kind == "relay" && ct.contains("text/html") && data.contains("api/v1/fn/con".data(using: .utf8)!) {
                return nil
            }
            var copy = ep
            if let sc = http.value(forHTTPHeaderField: "Set-Cookie") {
                let pair = sc.components(separatedBy: ";").first ?? sc
                if pair.contains("=") { copy.cookies = pair }
            }
            return copy
        } catch {
            return nil
        }
    }

    // MARK: - 工具

    private static func lanScore(_ ip: String, localPrefixes: Set<String>) -> Int {
        let comps = ip.split(separator: ".").map(String.init)
        let prefix = comps.count >= 3 ? comps.prefix(3).joined(separator: ".") : ""
        if localPrefixes.contains(prefix) { return 100 }
        if ip.hasPrefix("192.168.") { return 80 }
        if ip.hasPrefix("10.") { return 70 }
        return 50
    }

    private static func localIPv4Prefixes() -> Set<String> {
        var result = Set<String>()
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: hostBuf)
                let parts = ip.split(separator: ".").map(String.init)
                if parts.count == 4 { result.insert(parts.prefix(3).joined(separator: ".")) }
            }
        }
        return result
    }

    private func md5Hex(_ data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_MD5(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func sha256Hex(_ s: String) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        let bytes = Array(s.utf8)
        bytes.withUnsafeBytes { ptr in
            _ = CC_SHA256(ptr.baseAddress, CC_LONG(bytes.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func intValue(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    private func extractHost(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        if !s.contains("://") { s = "https://" + s }
        guard let u = URLComponents(string: s), let h = u.host, !h.isEmpty else { return nil }
        return h.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
    }

    private func hostList(_ v: Any?) -> [String] {
        guard let arr = v as? [Any] else { return [] }
        var out: [String] = []
        for item in arr {
            if let s = item as? String {
                if let h = extractHost(s), !out.contains(h) { out.append(h) }
            } else if let d = item as? [String: Any] {
                for k in ["host", "ip", "domain", "address", "url"] {
                    if let s = d[k] as? String, let h = extractHost(s) {
                        if !out.contains(h) { out.append(h) }
                        break
                    }
                }
            }
        }
        return out
    }
}
