import Foundation
import FileProvider
import os

// MARK: - 边下边存：宿主 ↔ 扩展 XPC 协议（与 Quark 宿主侧协议选择器保持严格一致）

@objc(RFStreamSessionProtocol)
protocol RFStreamSessionProtocol {
    @objc(startSessionWithExpectedSize:mtime:concurrency:reply:)
    func startSession(expectedSize: Int64, mtime: Double, concurrency: Int,
                      reply: @escaping (NSDictionary?, String?) -> Void)

    @objc(fetchRangeWithStart:length:reply:)
    func fetchRange(start: Int64, length: Int64,
                    reply: @escaping (NSData?, String?) -> Void)

    @objc(pauseSessionWithMode:reply:)
    func pauseSession(mode: String,
                      reply: @escaping (NSDictionary?, String?) -> Void)

    @objc(queryStatusWithReply:)
    func queryStatus(reply: @escaping (NSDictionary?, String?) -> Void)
}

// MARK: - 并发门（优先级：0 前台播放器插队，1 后台全量顺序；支持取消排队）

private actor ChunkGate {
    private let limit: Int
    private var running = 0
    private var waiters: [(token: UUID, priority: Int, cont: CheckedContinuation<Void, Error>)] = []

    init(limit: Int) {
        self.limit = max(1, min(16, limit))
    }

    func acquire(token: UUID, priority: Int) async throws {
        if Task.isCancelled { throw CancellationError() }
        if running < limit {
            running += 1
            return
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                waiters.append((token, priority, cont))
            }
        } onCancel: {
            Task { await self.cancelWaiter(token) }
        }
    }

    private func cancelWaiter(_ token: UUID) {
        if let idx = waiters.firstIndex(where: { $0.token == token }) {
            let w = waiters.remove(at: idx)
            w.cont.resume(throwing: CancellationError())
        }
    }

    func release() {
        while !waiters.isEmpty {
            let sorted = waiters.sorted { $0.priority < $1.priority }
            let next = sorted[0]
            if let idx = waiters.firstIndex(where: { $0.token == next.token }) {
                waiters.remove(at: idx)
            } else {
                continue
            }
            next.cont.resume()
            return
        }
        running = max(0, running - 1)
    }
}

// MARK: - 单个文件的下载会话（同一会话同时喂后台全量与前台播放器，字节绝不重复拉取）

actor StreamSession {
    struct DiskMeta: Codable {
        var size: Int64
        var mtime: Double
        var chunks: [Int]
        var subs: [Int: Int]?
    }

    struct ChunkJob {
        let token: UUID
        let task: Task<Void, Error>
    }

    static let chunkBytes: Int64 = 8 * 1024 * 1024
    static let subChunkBytes: Int64 = 1024 * 1024
    static let subPerChunk = 8
    private static let fullSubMask = (1 << subPerChunk) - 1

    nonisolated let itemIdentifier: NSFileProviderItemIdentifier
    nonisolated let workDir: URL
    private nonisolated let dataURL: URL
    private nonisolated let metaURL: URL

    let fileSize: Int64
    let mtime: Double
    let totalChunks: Int

    private weak var manager: StreamSessionManager?
    private let domain: NSFileProviderDomain
    private let remotePath: String
    private let concurrency: Int
    private let bgLimit: Int
    private let bgGate: ChunkGate
    private let fgGate: ChunkGate

    private var completed: Set<Int> = []
    private var subMask: [Int: Int] = [:]
    private var inflight: [Int: ChunkJob] = [:]
    private var inflightSubs: [Int: ChunkJob] = [:]
    private var foregroundHoldUntil: Date = .distantPast
    private var fullLoopTask: Task<Void, Never>?
    private var fullLoopGen: Int = 0
    private var watchdogTask: Task<Void, Never>?

    private var writeHandle: FileHandle?
    private var readHandle: FileHandle?

    private(set) var paused = false
    private(set) var discarded = false
    private var materializeRequested = false
    private var lastMaterializeError: String?
    private var lastActivityAt = Date()

    init(itemID: NSFileProviderItemIdentifier, fileSize: Int64, mtime: Double,
         remotePath: String, concurrency: Int, domain: NSFileProviderDomain,
         manager: StreamSessionManager, workDir: URL) throws {
        self.itemIdentifier = itemID
        self.fileSize = fileSize
        self.mtime = mtime
        self.totalChunks = max(1, Int((fileSize + Self.chunkBytes - 1) / Self.chunkBytes))
        self.remotePath = remotePath
        self.concurrency = max(1, min(8, concurrency))
        let bg = max(1, min(4, self.concurrency / 2))
        self.bgLimit = bg
        self.bgGate = ChunkGate(limit: bg)
        self.fgGate = ChunkGate(limit: 4)
        self.domain = domain
        self.manager = manager
        self.workDir = workDir
        self.dataURL = workDir.appendingPathComponent("data.bin")
        self.metaURL = workDir.appendingPathComponent("meta.json")

        let fm = FileManager.default
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        var loadedChunks: [Int] = []
        var loadedSubs: [Int: Int] = [:]
        if let data = try? Data(contentsOf: metaURL),
           let meta = try? JSONDecoder().decode(DiskMeta.self, from: data),
           meta.size == fileSize, Int(meta.mtime) == Int(mtime),
           let attrs = try? fm.attributesOfItem(atPath: dataURL.path),
           (attrs[.size] as? NSNumber)?.int64Value == fileSize {
            loadedChunks = meta.chunks
            loadedSubs = meta.subs ?? [:]
        }

        let fh: FileHandle
        if fm.fileExists(atPath: dataURL.path) {
            fh = try FileHandle(forWritingTo: dataURL)
        } else {
            fm.createFile(atPath: dataURL.path, contents: nil)
            fh = try FileHandle(forWritingTo: dataURL)
        }
        if loadedChunks.isEmpty {
            try fh.truncate(atOffset: UInt64(fileSize))
        }
        writeHandle = fh
        readHandle = try FileHandle(forReadingFrom: dataURL)

        for idx in loadedChunks where idx >= 0 && idx < totalChunks {
            completed.insert(idx)
        }
        for (idx, mask) in loadedSubs where idx >= 0 && idx < totalChunks && !completed.contains(idx) {
            let m = mask & Self.fullSubMask
            if m == Self.fullSubMask {
                completed.insert(idx)
            } else if m != 0 {
                subMask[idx] = m
            }
        }
        if isCompleteInternal { materializeRequested = true }

        let w = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, !Task.isCancelled else { return }
                await self.checkWatchdog()
            }
        }
        watchdogTask = w
    }

    private var isCompleteInternal: Bool {
        completed.count >= totalChunks
    }

    var isComplete: Bool { isCompleteInternal }

    func openAndResume() {
        lastActivityAt = Date()
        foregroundHoldUntil = .distantPast
        guard !discarded else { return }
        if !isCompleteInternal {
            paused = false
            startFullLoopIfNeeded()
        }
    }

    private func noteForegroundActivity() {
        lastActivityAt = Date()
    }

    func statusDict() -> [String: Any] {
        var done: Int64 = 0
        for idx in completed {
            let s = Int64(idx) * Self.chunkBytes
            done += min(Self.chunkBytes, max(0, fileSize - s))
        }
        for (c, mask) in subMask {
            let chunkStart = Int64(c) * Self.chunkBytes
            done += min(Int64(mask.nonzeroBitCount) * Self.subChunkBytes, max(0, fileSize - chunkStart))
        }
        return [
            "fileSize": fileSize,
            "completedBytes": min(done, fileSize),
            "isComplete": isCompleteInternal,
            "paused": paused,
            "discarded": discarded,
            "materializeRequested": materializeRequested,
            "materializeError": lastMaterializeError ?? "",
        ]
    }

    // MARK: 前台播放器读取（自动唤醒暂停会话）

    func readRangeForPlayback(start: Int64, length: Int64) async throws -> Data {
        noteForegroundActivity()
        guard !discarded else { throw FnOSErrors.serverUnreachable("播放会话已取消") }
        guard fileSize > 0, start >= 0, start < fileSize else { return Data() }
        if paused && !isCompleteInternal {
            openAndResume()
        }
        let end = min(start + max(length, 1), fileSize)
        let firstSub = Int(start / Self.subChunkBytes)
        let lastSub = Int((end - 1) / Self.subChunkBytes)
        var missing: [Int] = []
        for gSub in firstSub...lastSub where !isSubBlockCompleted(gSub) {
            missing.append(gSub)
        }
        if !missing.isEmpty {
            noteForegroundMiss()
            let jobs = missing.map { ensureSubJob($0) }
            for (i, job) in jobs.enumerated() {
                do {
                    try await job.task.value
                } catch {
                    if discarded { throw error }
                    if Task.isCancelled { throw CancellationError() }
                    if paused { openAndResume() }
                    let retry = ensureSubJob(missing[i])
                    try await retry.task.value
                }
            }
        }
        return try readLocal(start: start, count: Int(end - start))
    }

    private func isSubBlockCompleted(_ gSub: Int) -> Bool {
        let c = gSub / Self.subPerChunk
        let s = gSub % Self.subPerChunk
        if completed.contains(c) { return true }
        return ((subMask[c] ?? 0) & (1 << s)) != 0
    }

    private func noteForegroundMiss() {
        foregroundHoldUntil = Date().addingTimeInterval(3)
        if !inflight.isEmpty {
            for (_, job) in inflight { job.task.cancel() }
        }
    }

    private func readLocal(start: Int64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        if readHandle == nil {
            readHandle = try FileHandle(forReadingFrom: dataURL)
        }
        guard let fh = readHandle else { throw FnOSErrors.serverUnreachable("本地缓存文件不可读") }
        try fh.seek(toOffset: UInt64(start))
        let data = try fh.read(upToCount: count) ?? Data()
        guard data.count == count else {
            throw FnOSErrors.serverUnreachable("本地缓存读取长度不足")
        }
        return data
    }

    // MARK: 单飞分块下载 + 优先级并发门

    private func ensureChunkJob(_ idx: Int) -> ChunkJob {
        if let existing = inflight[idx] { return existing }
        let chunkLen = min(Self.chunkBytes, max(0, fileSize - Int64(idx) * Self.chunkBytes))
        let start = Int64(idx) * Self.chunkBytes
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.performChunkDownload(idx: idx, token: token, start: start, chunkLen: chunkLen)
        }
        let job = ChunkJob(token: token, task: task)
        inflight[idx] = job
        return job
    }

    private func performChunkDownload(idx: Int, token: UUID, start: Int64, chunkLen: Int64) async throws {
        var acquired = false
        do {
            try await bgGate.acquire(token: token, priority: 1)
            acquired = true
            try Task.checkCancellation()
            guard !discarded else { throw CancellationError() }
            guard !completed.contains(idx) else {
                if inflight[idx]?.token == token { inflight[idx] = nil }
                await bgGate.release()
                return
            }
            guard let mgr = manager else { throw CancellationError() }
            let data = try await mgr.downloadChunk(path: remotePath, start: start, maxLength: chunkLen)
            try Task.checkCancellation()
            guard Int64(data.count) == chunkLen else {
                throw FnOSErrors.serverUnreachable("分块字节数不符: \(data.count) / \(chunkLen)")
            }
            try writeChunk(data: data, at: start)
            completed.insert(idx)
            subMask[idx] = nil
            if inflight[idx]?.token == token { inflight[idx] = nil }
            persistMeta()
            await bgGate.release()
            checkAllComplete()
        } catch {
            if inflight[idx]?.token == token { inflight[idx] = nil }
            if acquired { await bgGate.release() }
            throw error
        }
    }

    private func ensureSubJob(_ gSub: Int) -> ChunkJob {
        if let existing = inflightSubs[gSub] { return existing }
        let start = Int64(gSub) * Self.subChunkBytes
        let len = min(Self.subChunkBytes, max(0, fileSize - start))
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.performSubBlockDownload(gSub: gSub, token: token, start: start, subLen: len)
        }
        let job = ChunkJob(token: token, task: task)
        inflightSubs[gSub] = job
        return job
    }

    private func performSubBlockDownload(gSub: Int, token: UUID, start: Int64, subLen: Int64) async throws {
        var acquired = false
        do {
            try await fgGate.acquire(token: token, priority: 0)
            acquired = true
            try Task.checkCancellation()
            guard !discarded else { throw CancellationError() }
            if isSubBlockCompleted(gSub) {
                if inflightSubs[gSub]?.token == token { inflightSubs[gSub] = nil }
                await fgGate.release()
                return
            }
            guard let mgr = manager else { throw CancellationError() }
            let data = try await mgr.downloadChunk(path: remotePath, start: start, maxLength: subLen)
            try Task.checkCancellation()
            guard Int64(data.count) == subLen else {
                throw FnOSErrors.serverUnreachable("子块字节数不符: \(data.count) / \(subLen)")
            }
            try writeChunk(data: data, at: start)
            let c = gSub / Self.subPerChunk
            let s = gSub % Self.subPerChunk
            let m = (subMask[c] ?? 0) | (1 << s)
            if m == Self.fullSubMask {
                completed.insert(c)
                subMask[c] = nil
            } else {
                subMask[c] = m
            }
            if inflightSubs[gSub]?.token == token { inflightSubs[gSub] = nil }
            persistMeta()
            await fgGate.release()
            checkAllComplete()
        } catch {
            if inflightSubs[gSub]?.token == token { inflightSubs[gSub] = nil }
            if acquired { await fgGate.release() }
            throw error
        }
    }

    private func writeChunk(data: Data, at offset: Int64) throws {
        if writeHandle == nil {
            writeHandle = try FileHandle(forWritingTo: dataURL)
        }
        guard let fh = writeHandle else { throw FnOSErrors.serverUnreachable("本地缓存不可写") }
        try fh.seek(toOffset: UInt64(offset))
        try fh.write(contentsOf: data)
    }

    private func persistMeta() {
        let meta = DiskMeta(size: fileSize, mtime: mtime, chunks: completed.sorted(), subs: subMask.isEmpty ? nil : subMask)
        guard let data = try? JSONEncoder().encode(meta) else { return }
        try? data.write(to: metaURL, options: .atomic)
    }

    private func checkAllComplete() {
        guard isCompleteInternal, !materializeRequested, !discarded else { return }
        materializeRequested = true
        persistMeta()
        FileProviderExtension.log.info("边下边存 100% 完成，请求系统物化 \(self.remotePath, privacy: .public)")
        guard #available(macOS 13.0, *) else { return }
        if let mgr = NSFileProviderManager(for: domain) {
            let iid = itemIdentifier
            let pathForLog = remotePath
            Task {
                do {
                    try await mgr.requestDownloadForItem(withIdentifier: iid, requestedRange: nil)
                    FileProviderExtension.log.info("系统已受理物化请求 \(pathForLog, privacy: .public)")
                } catch {
                    FileProviderExtension.log.error("请求系统物化失败 \(pathForLog, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    // MARK: 后台全量循环

    private func startFullLoopIfNeeded() {
        guard fullLoopTask == nil, !paused, !discarded, !isCompleteInternal else { return }
        fullLoopGen &+= 1
        let gen = fullLoopGen
        fullLoopTask = Task { [weak self] in
            await self?.runFullLoop(gen: gen)
        }
    }

    private func runFullLoop(gen: Int) async {
        while !Task.isCancelled, !paused, !discarded, fullLoopGen == gen, !isCompleteInternal {
            if foregroundHoldUntil > Date() {
                try? await Task.sleep(nanoseconds: 300_000_000)
                continue
            }
            let pending = (0..<totalChunks).filter {
                !completed.contains($0) && inflight[$0] == nil
            }.prefix(bgLimit)
            if pending.isEmpty {
                if inflight.isEmpty { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
                continue
            }
            let jobs = pending.map { ensureChunkJob($0) }
            var failed = false
            for job in jobs {
                do {
                    try await job.task.value
                } catch {
                    if !(error is CancellationError) { failed = true }
                }
            }
            if failed, !Task.isCancelled, !paused {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        if fullLoopGen == gen {
            fullLoopTask = nil
        }
    }

    // MARK: 暂停 / 恢复 / 丢弃

    func applyExternalPause(mode: String) {
        lastActivityAt = Date()
        if mode == "discard" {
            discardInternal()
        } else {
            pauseInternal()
        }
    }

    private func pauseInternal() {
        guard !discarded else { return }
        if isCompleteInternal { paused = true; return }
        guard !paused else { return }
        paused = true
        fullLoopGen &+= 1
        fullLoopTask?.cancel()
        fullLoopTask = nil
        for (_, job) in inflight { job.task.cancel() }
        inflight.removeAll()
        FileProviderExtension.log.info("边下边存会话暂停（保留进度） \(self.remotePath, privacy: .public)")
    }

    func discardForEviction() {
        discardInternal()
    }

    private func discardInternal() {
        guard !discarded else { return }
        discarded = true
        paused = true
        fullLoopGen &+= 1
        fullLoopTask?.cancel()
        fullLoopTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        for (_, job) in inflight { job.task.cancel() }
        inflight.removeAll()
        for (_, job) in inflightSubs { job.task.cancel() }
        inflightSubs.removeAll()
        try? writeHandle?.close()
        try? readHandle?.close()
        writeHandle = nil
        readHandle = nil
        try? FileManager.default.removeItem(at: workDir)
        FileProviderExtension.log.info("边下边存会话已丢弃缓存 \(self.remotePath, privacy: .public)")
    }

    func closeHandlesOnly() {
        try? writeHandle?.close()
        try? readHandle?.close()
        writeHandle = nil
        readHandle = nil
    }

    private func checkWatchdog() {
        guard !paused, !discarded, !isCompleteInternal else { return }
        if Date().timeIntervalSince(lastActivityAt) > 90 {
            FileProviderExtension.log.info("边下边存会话 90s 无前台活动，自动暂停保护 \(self.remotePath, privacy: .public)")
            pauseInternal()
        }
    }
}

// MARK: - 域级会话管理器（存于 DomainSharedContext，跨扩展实例共享）

final class StreamSessionManager {
    static let serviceName = NSFileProviderServiceName(rawValue: "com.guobin.fileprovider.stream-session")
    static let chunkBytes = StreamSession.chunkBytes

    private let accountID: String
    private let domain: NSFileProviderDomain
    let itemPathMap: ItemPathMap
    private let metaLookup: (NSFileProviderItemIdentifier) -> (size: Int64, mtime: Date)?

    private let sessionsLock = NSLock()
    private var currentByItem: [String: StreamSession] = [:]
    private var sources: [String: StreamSessionServiceSource] = [:]

    private let clientLock = NSLock()
    private var client: FnOSClient?
    private var clientConfigModDate: Date?
    private var lastConfigCheckAt: Date = .distantPast

    init(accountID: String, domain: NSFileProviderDomain, itemPathMap: ItemPathMap,
         metaLookup: @escaping (NSFileProviderItemIdentifier) -> (size: Int64, mtime: Date)?) {
        self.accountID = accountID
        self.domain = domain
        self.itemPathMap = itemPathMap
        self.metaLookup = metaLookup
        cleanupExpiredDirs()
    }

    func serviceSource(for itemID: NSFileProviderItemIdentifier) -> StreamSessionServiceSource {
        sessionsLock.lock()
        defer { sessionsLock.unlock() }
        if let s = sources[itemID.rawValue] { return s }
        let s = StreamSessionServiceSource(itemIdentifier: itemID, manager: self)
        sources[itemID.rawValue] = s
        return s
    }

    private func safeComponent(_ raw: String) -> String {
        raw.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
    }

    nonisolated static func workDirPath(accountID: String, itemKey: String, mtime: Double, size: Int64) -> URL {
        let root = SharedConfig.accountDir(accountID) + "/stream-cache"
        return URL(fileURLWithPath: root + "/\(itemKey)-\(Int(mtime))-\(size)", isDirectory: true)
    }

    private func workDir(for itemID: NSFileProviderItemIdentifier, size: Int64, mtime: Double) -> URL {
        Self.workDirPath(accountID: accountID, itemKey: safeComponent(itemID.rawValue), mtime: mtime, size: size)
    }

    private func effectiveMeta(for itemID: NSFileProviderItemIdentifier,
                               expectedSize: Int64, mtime: Double) -> (size: Int64, mtime: Double) {
        if let looked = metaLookup(itemID), looked.size > 0 {
            return (looked.size, looked.mtime.timeIntervalSince1970)
        }
        return (expectedSize, mtime)
    }

    func startSession(itemID: NSFileProviderItemIdentifier, expectedSize: Int64, mtime: Double,
                      concurrency: Int) async throws -> StreamSession {
        guard let path = itemPathMap.path(for: itemID) else { throw FnOSErrors.noSuchItem() }
        var meta = effectiveMeta(for: itemID, expectedSize: expectedSize, mtime: mtime)
        if meta.size <= 0 {
            // 缓存无尺寸时查一次 NAS 父目录拿真值，避免按 0 字节建会话
            if let parent = ItemID.parentPath(of: path),
               let name = path.split(separator: "/").last.map(String.init),
               let list = try? await withClient({ try await $0.list(parent) }),
               let hit = list.first(where: { $0.name == name && !$0.isDirectory }) {
                meta = (hit.size, hit.mtime.timeIntervalSince1970)
            }
        }
        guard meta.size > 0 else { throw FnOSErrors.serverUnreachable("无法确认文件大小") }

        sessionsLock.lock()
        let existing = currentByItem[itemID.rawValue]
        sessionsLock.unlock()
        if let s = existing, s.fileSize == meta.size, Int(s.mtime) == Int(meta.mtime) {
            await s.openAndResume()
            return s
        }

        let dir = workDir(for: itemID, size: meta.size, mtime: meta.mtime)
        let session = try StreamSession(itemID: itemID, fileSize: meta.size, mtime: meta.mtime,
                                        remotePath: path, concurrency: concurrency,
                                        domain: domain, manager: self, workDir: dir)
        sessionsLock.lock()
        currentByItem[itemID.rawValue] = session
        sessionsLock.unlock()
        await session.openAndResume()
        FileProviderExtension.log.info("边下边存会话创建 \(path, privacy: .public) size=\(meta.size, privacy: .public)")
        return session
    }

    private func ensureClient() async throws -> FnOSClient {
        let cfgPath = SharedConfig.configPath(accountID: accountID)
        let modDate = (try? FileManager.default.attributesOfItem(atPath: cfgPath))?[.modificationDate] as? Date
        clientLock.lock()
        let now = Date()
        if let existing = client {
            if now.timeIntervalSince(lastConfigCheckAt) < 2 {
                clientLock.unlock()
                return existing
            }
            if modDate != nil && modDate == clientConfigModDate {
                lastConfigCheckAt = now
                clientLock.unlock()
                return existing
            }
        }
        clientLock.unlock()

        guard let config = SharedConfig.load(accountID: accountID) else {
            throw FnOSErrors.notAuthenticated()
        }
        let aid = accountID
        let c = FnOSClient(config: config, accountID: accountID, settingsProvider: {
            ProviderSettingsStore.settings(forAccountID: aid)
        })
        do {
            try await c.login()
        } catch let e as FnOSError where e.isAuthError {
            throw FnOSErrors.notAuthenticated()
        } catch {
            throw FnOSErrors.serverUnreachable(error.localizedDescription)
        }
        let newMod = (try? FileManager.default.attributesOfItem(atPath: cfgPath))?[.modificationDate] as? Date
        clientLock.lock()
        client = c
        clientConfigModDate = newMod
        lastConfigCheckAt = Date()
        clientLock.unlock()
        return c
    }

    private func withClient<T>(_ body: (FnOSClient) async throws -> T) async throws -> T {
        let c = try await ensureClient()
        do {
            return try await body(c)
        } catch let e as FnOSError where e.isSessionError {
            clientLock.lock(); client = nil; clientLock.unlock()
            let c2 = try await ensureClient()
            return try await body(c2)
        }
    }

    func downloadChunk(path: String, start: Int64, maxLength: Int64) async throws -> Data {
        do {
            return try await withClient { try await $0.downloadRange(remotePath: path, start: start, maxLength: maxLength) }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let urlErr = error as? URLError, urlErr.code == .cancelled { throw CancellationError() }
            throw error
        }
    }

    // 供扩展原 fetchContents 调用：有完整缓存时硬链接（或拷贝）到系统临时目录并立即交付
    func materializedFileIfReady(for itemID: NSFileProviderItemIdentifier,
                                 expectedSize: Int64, mtime: Date) -> URL? {
        guard expectedSize > 0 else { return nil }
        let meta = effectiveMeta(for: itemID, expectedSize: expectedSize, mtime: mtime.timeIntervalSince1970)
        guard meta.size == expectedSize else { return nil }
        let dir = workDir(for: itemID, size: meta.size, mtime: meta.mtime)
        let metaURL = dir.appendingPathComponent("meta.json")
        let dataURL = dir.appendingPathComponent("data.bin")
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: metaURL),
              let saved = try? JSONDecoder().decode(StreamSessionDiskMetaBox.self, from: data),
              saved.size == meta.size, Int(saved.mtime) == Int(meta.mtime) else { return nil }
        let total = max(1, Int((meta.size + StreamSessionManager.chunkBytes - 1) / StreamSessionManager.chunkBytes))
        let set = Set(saved.chunks)
        guard set.count >= total, set.allSatisfy({ $0 >= 0 && $0 < total }) else { return nil }
        guard let attrs = try? fm.attributesOfItem(atPath: dataURL.path),
              (attrs[.size] as? NSNumber)?.int64Value == meta.size else { return nil }

        guard let nsMgr = NSFileProviderManager(for: domain),
              let tmpDir = try? nsMgr.temporaryDirectoryURL() else { return nil }
        let dest = tmpDir.appendingPathComponent(UUID().uuidString)
        do {
            if (try? fm.linkItem(at: dataURL, to: dest)) == nil {
                try fm.copyItem(at: dataURL, to: dest)
            }
            try? fm.removeItem(at: dir)
            return dest
        } catch {
            try? fm.removeItem(at: dest)
            return nil
        }
    }

    func discard(itemIdentifiers: [NSFileProviderItemIdentifier]) {
        sessionsLock.lock()
        let targets: [StreamSession] = itemIdentifiers.compactMap { currentByItem[$0.rawValue] }
        sessionsLock.unlock()
        for s in targets {
            Task { await s.discardForEviction() }
        }
        // 同步清理磁盘上未挂入内存的旧缓存目录（仅本域对应 item 的目录前缀）
        let root = URL(fileURLWithPath: SharedConfig.accountDir(accountID) + "/stream-cache", isDirectory: true)
        let prefixes = itemIdentifiers.map { safeComponent($0.rawValue) + "-" }
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: root.path) {
            for entry in entries where prefixes.contains(where: { entry.hasPrefix($0) }) {
                try? FileManager.default.removeItem(at: root.appendingPathComponent(entry))
            }
        }
    }

    private func cleanupExpiredDirs() {
        let root = URL(fileURLWithPath: SharedConfig.accountDir(accountID) + "/stream-cache", isDirectory: true)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        let now = Date()
        for entry in entries {
            let dir = root.appendingPathComponent(entry)
            guard let attrs = try? fm.attributesOfItem(atPath: dir.path),
                  let mod = attrs[.modificationDate] as? Date,
                  now.timeIntervalSince(mod) > 7 * 86400 else { continue }
            try? fm.removeItem(at: dir)
        }
    }
}

// 独立于私有 actor 类型的磁盘元数据解码结构（避免暴露 private 嵌套类型）
private struct StreamSessionDiskMetaBox: Codable {
    var size: Int64
    var mtime: Double
    var chunks: [Int]
}

// MARK: - NSFileProviderService 服务源与 XPC 转发

final class StreamSessionServiceSource: NSObject, NSFileProviderServiceSource {
    let serviceName = StreamSessionManager.serviceName
    private let listener = NSXPCListener.anonymous()
    private let delegateHandler: StreamSessionSourceDelegate

    init(itemIdentifier: NSFileProviderItemIdentifier, manager: StreamSessionManager) {
        self.delegateHandler = StreamSessionSourceDelegate(itemIdentifier: itemIdentifier, manager: manager)
        super.init()
        listener.delegate = delegateHandler
        listener.resume()
    }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint {
        listener.endpoint
    }
}

private final class StreamSessionSourceDelegate: NSObject, NSXPCListenerDelegate {
    let itemIdentifier: NSFileProviderItemIdentifier
    let manager: StreamSessionManager
    private let lock = NSLock()
    private var connections = Set<NSXPCConnection>()

    init(itemIdentifier: NSFileProviderItemIdentifier, manager: StreamSessionManager) {
        self.itemIdentifier = itemIdentifier
        self.manager = manager
        super.init()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        let handler = StreamSessionConnectionHandler(itemIdentifier: itemIdentifier, manager: manager)
        newConnection.exportedInterface = NSXPCInterface(with: RFStreamSessionProtocol.self)
        newConnection.exportedObject = handler
        lock.lock()
        connections.insert(newConnection)
        lock.unlock()
        newConnection.invalidationHandler = { [weak self, weak newConnection] in
            guard let self, let conn = newConnection else { return }
            self.lock.lock()
            self.connections.remove(conn)
            self.lock.unlock()
        }
        newConnection.resume()
        return true
    }
}

private final class StreamSessionConnectionHandler: NSObject, RFStreamSessionProtocol {
    private let itemIdentifier: NSFileProviderItemIdentifier
    private let manager: StreamSessionManager
    private let lock = NSLock()
    private var session: StreamSession?

    init(itemIdentifier: NSFileProviderItemIdentifier, manager: StreamSessionManager) {
        self.itemIdentifier = itemIdentifier
        self.manager = manager
        super.init()
    }

    private func currentSession() -> StreamSession? {
        lock.lock(); defer { lock.unlock() }
        return session
    }

    func startSession(expectedSize: Int64, mtime: Double, concurrency: Int,
                      reply: @escaping (NSDictionary?, String?) -> Void) {
        let itemID = itemIdentifier
        let mgr = manager
        Task {
            do {
                let s = try await mgr.startSession(itemID: itemID, expectedSize: expectedSize,
                                                   mtime: mtime, concurrency: concurrency)
                self.lock.lock()
                let old = self.session
                self.session = s
                self.lock.unlock()
                // 若新连接替换了旧会话（不同版本），不立即打断旧会话，由旧会话自身的 watchdog/句柄自然收尾
                _ = old
                let dict = await s.statusDict()
                reply(dict as NSDictionary, nil)
            } catch {
                reply(nil, error.localizedDescription)
            }
        }
    }

    func fetchRange(start: Int64, length: Int64, reply: @escaping (NSData?, String?) -> Void) {
        guard let s = currentSession() else {
            reply(nil, "播放会话尚未开始")
            return
        }
        Task {
            do {
                let data = try await s.readRangeForPlayback(start: start, length: length)
                reply(data as NSData, nil)
            } catch {
                reply(nil, error.localizedDescription)
            }
        }
    }

    func pauseSession(mode: String, reply: @escaping (NSDictionary?, String?) -> Void) {
        guard let s = currentSession() else {
            reply(["ok": true] as NSDictionary, nil)
            return
        }
        Task {
            await s.applyExternalPause(mode: mode)
            reply(["ok": true] as NSDictionary, nil)
        }
    }

    func queryStatus(reply: @escaping (NSDictionary?, String?) -> Void) {
        guard let s = currentSession() else {
            reply(nil, "会话尚未开始")
            return
        }
        Task {
            let dict = await s.statusDict()
            reply(dict as NSDictionary, nil)
        }
    }
}
