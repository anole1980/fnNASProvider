import AppKit
import Foundation
import FileProvider
import QuickLookThumbnailing
import UniformTypeIdentifiers
import os

@objc(FileProviderExtension)
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderCustomAction, NSFileProviderServicing {
    private let cacheActionSourcesLock = NSLock()
    private var cacheActionSources: [String: CacheActionsServiceSource] = [:]
    static let log = Logger(subsystem: "com.guobin.fnnas", category: "ext")

    private let domain: NSFileProviderDomain
    private let accountID: String
    private let ipc: CancelIPC
    private let sync: DomainSharedContext
    private var didInvalidateInstance = false
    private var itemPathMap: ItemPathMap { sync.itemPathMap }
    private var currentSettings: ProviderSettings { ProviderSettingsStore.settings(forAccountID: accountID) }

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        AccountStore.ensureLegacyMigration()
        let domainID = domain.identifier.rawValue
        let resolvedID: String
        if let acc = AccountStore.account(forDomainID: domainID) {
            resolvedID = acc.id
        } else if let def = AccountStore.loadAccounts().first(where: { $0.id == AccountStore.defaultAccountID }),
                  let legacy = SharedConfig.load(),
                  domainID == AccountStore.domainIDPrefix + "\(legacy.host).\(legacy.username)" {
            resolvedID = def.id
        } else {
            resolvedID = AccountStore.defaultAccountID
        }
        self.accountID = resolvedID
        self.ipc = CancelIPC(dir: AccountStore.downloadControlDir(for: resolvedID))
        DomainSharedContext.registryLock.lock()
        let s: DomainSharedContext
        if let existing = DomainSharedContext.registry[domainID] {
            s = existing
        } else {
            s = DomainSharedContext(accountID: resolvedID, domain: domain)
            DomainSharedContext.registry[domainID] = s
        }
        s.lock.lock()
        s.liveCount += 1
        s.lock.unlock()
        DomainSharedContext.registryLock.unlock()
        self.sync = s
        super.init()
        startCancelWatcher(fromEnd: true)
        startRefreshWatcher(fromEnd: true)
        loadTrackedDirectoryRecords()
        startDirectoryAutoRefresh()
        Task { await self.warmUpWorkingSet() }
    }

    func invalidate() {
        sync.lock.lock()
        if didInvalidateInstance {
            sync.lock.unlock()
            return
        }
        didInvalidateInstance = true
        sync.liveCount -= 1
        let isLast = sync.liveCount <= 0
        sync.lock.unlock()

        cancelWatchSource?.cancel()
        cancelWatchSource = nil
        refreshWatchSource?.cancel()
        refreshWatchSource = nil
        if isLast {
            dirLock.lock()
            dirRefreshTask?.cancel()
            dirRefreshTask = nil
            dirRefreshTaskID = nil
            dirLock.unlock()
            inFlightLock.lock()
            let inflight = inFlightDownloads.values
            inFlightDownloads.removeAll()
            inFlightLock.unlock()
            for d in inflight { d.progress?.cancel(); d.task.cancel() }
            clientLock.lock()
            client = nil
            clientLock.unlock()
        }
    }

    // MARK: - 状态（按域共享、跨域隔离；同进程同域多个扩展实例共享锚点/缓存/在途下载）

    private var client: FnOSClient? {
        get { sync.client }
        set { sync.client = newValue }
    }
    private var clientLock: NSLock { sync.clientLock }
    private var clientConfigModDate: Date? {
        get { sync.clientConfigModDate }
        set { sync.clientConfigModDate = newValue }
    }
    private var lastConfigCheckAt: Date {
        get { sync.lastConfigCheckAt }
        set { sync.lastConfigCheckAt = newValue }
    }
    private var cache: [String: FnOSEntry] {
        get { sync.cache }
        set { sync.cache = newValue }
    }
    private var cacheLock: NSLock { sync.cacheLock }
    private var userHomePaths: [String] {
        get { sync.userHomePaths }
        set { sync.userHomePaths = newValue }
    }
    private let modifyQueue = ModifyQueue()

    private func remotePath(for identifier: NSFileProviderItemIdentifier) -> String? {
        itemPathMap.path(for: identifier)
    }

    private func parentItemID(for path: String) -> NSFileProviderItemIdentifier {
        if Self.isTrashPath(path) { return trashParentID(for: path) }
        guard let parentPath = ItemID.parentPath(of: path) else { return .rootContainer }
        // userHomePaths 存的是根级条目自身路径（volX/uid/名称），只有其父路径 volX/uid
        // 才是根容器；若按 userHomePaths.contains(parentPath) 判断，会把根级文件夹的
        // 直属文件错误回传为 .rootContainer，导致系统在数据库中把它移到挂载根目录
        if parentPath.split(separator: "/").count < 3 {
            return .rootContainer
        }
        return itemPathMap.identifier(for: parentPath)
    }

    private func makeItem(entry e: FnOSEntry, parent: NSFileProviderItemIdentifier) -> FnOSItem {
        FnOSItem(entry: e, identifier: itemPathMap.identifier(for: e.path), parent: parent,
                 pinStore: itemPathMap.pinStore)
    }

    /// 目录改名/移动时，把缓存里旧路径（含全部后代）整体迁移到新路径，保留 isDirectory 等元数据
    private func repathCache(from oldPath: String, to newPath: String) {
        cacheLock.lock()
        let prefix = oldPath + "/"
        let hits = cache.filter { $0.key == oldPath || $0.key.hasPrefix(prefix) }
        for k in hits.keys { cache.removeValue(forKey: k) }
        for (k, e) in hits {
            let newP = newPath + k.dropFirst(oldPath.count)
            let name = (k == oldPath) ? (newPath as NSString).lastPathComponent : e.name
            cache[newP] = FnOSEntry(name: name, path: newP, isDirectory: e.isDirectory,
                                    size: e.size, mtime: e.mtime, storageId: e.storageId)
        }
        cacheLock.unlock()
    }

    private func remoteEntryExists(_ path: String, client: FnOSClient) async -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard let list = try? await client.list(parent) else { return false }
        return list.contains { $0.name == name }
    }

    // 在途下载跟踪：cancelRequest 按条目取消对应传输
    private struct InFlightDownload {
        let id: UUID
        let task: Task<Void, Never>
        let progress: Progress?
        let path: String?
    }
    private var inFlightDownloads: [NSFileProviderItemIdentifier: InFlightDownload] {
        get { sync.inFlightDownloads }
        set { sync.inFlightDownloads = newValue }
    }
    private var inFlightLock: NSLock { sync.inFlightLock }
    private var cancelWatchSource: DispatchSourceFileSystemObject?
    private var cancelFileOffset = 0
    private var cancelWatchIno: UInt64 = 0
    private var refreshWatchSource: DispatchSourceFileSystemObject?
    private var refreshFileOffset = 0
    private var refreshWatchIno: UInt64 = 0
    private var refreshSeenLock: NSLock { sync.refreshSeenLock }
    private var refreshSeenIDs: [String] {
        get { sync.refreshSeenIDs }
        set { sync.refreshSeenIDs = newValue }
    }
    private var dirLastRemoteCheckAt: [NSFileProviderItemIdentifier: Date] {
        get { sync.dirLastRemoteCheckAt }
        set { sync.dirLastRemoteCheckAt = newValue }
    }

    private func unregisterDownload(for identifier: NSFileProviderItemIdentifier, id: UUID) {
        inFlightLock.lock()
        if let current = inFlightDownloads[identifier], current.id == id {
            inFlightDownloads.removeValue(forKey: identifier)
        }
        inFlightLock.unlock()
        publishInflight()
    }

    /// 把在途下载清单发布到扩展容器，供宿主服务菜单匹配。
    /// display 实时计算（不存登记时旧值）：扩展刚启动时 cache/rootmap 可能未就绪，
    /// warmUp 完成后的重发布会自愈为带消歧后缀的正确名字
    private func publishInflight() {
        inFlightLock.lock()
        let paths = inFlightDownloads.values.compactMap { $0.path }
        inFlightLock.unlock()
        let entries = paths.compactMap { p -> CancelIPC.InflightEntry? in
            guard let d = displayPath(for: p) else { return nil }
            return CancelIPC.InflightEntry(display: d, remote: p)
        }
        ipc.writeInflight(entries)
    }

    /// 根级条目显示名：rootmap 为权威（每次根枚举刷新、写入消歧名），
    /// cache 里可能残留启动竞态期间的裸名，仅作 rootmap 未生成时的兜底
    private func rootDisplayName(for rootPath: String) -> String? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let mapped = ipc.readRootMap()?[rootPath] { return mapped }
        return cache[rootPath]?.name
    }

    /// 远端路径 → 挂载点内相对路径。根级条目路径为 "vol0/<uid>/xxx"，
    /// 与 userHomePaths 前缀匹配后用其显示名（含跨卷消歧后缀）拼出挂载布局
    private func displayPath(for remotePath: String) -> String? {
        cacheLock.lock()
        let homePaths = userHomePaths
        cacheLock.unlock()
        for rootPath in homePaths
        where remotePath == rootPath || remotePath.hasPrefix(rootPath + "/") {
            let rest = remotePath == rootPath
                ? ""
                : String(remotePath.dropFirst(rootPath.count + 1))
            let rootName = rootDisplayName(for: rootPath)
                ?? (rootPath as NSString).lastPathComponent
            return rest.isEmpty ? rootName : rootName + "/" + rest
        }
        return nil
    }

    private func writeRootMapWithLegacyMirror(_ map: [String: String]) {
        ipc.writeRootMap(map)
        if accountID == AccountStore.defaultAccountID {
            CancelIPC.legacy.writeRootMap(map)
        }
    }

    /// 监听 FinderSync 写入的取消指令文件
    private func startCancelWatcher(fromEnd: Bool = false) {
        let fm = FileManager.default
        try? fm.createDirectory(at: ipc.dir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: ipc.requestsURL.path) {
            fm.createFile(atPath: ipc.requestsURL.path, contents: nil)
        }
        if let attrs = try? fm.attributesOfItem(atPath: ipc.requestsURL.path) {
            cancelWatchIno = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            // 初次挂载 watcher 时跳过历史指令；inode 变化重挂时从 0 读新文件
            cancelFileOffset = fromEnd ? ((attrs[.size] as? NSNumber)?.intValue ?? 0) : 0
        }
        let fd = open(ipc.requestsURL.path, O_RDONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename],
            queue: DispatchQueue(label: "com.guobin.fnnas.cancelwatch.\(accountID)"))
        src.setEventHandler { [weak self] in self?.drainCancelRequests() }
        src.setCancelHandler { close(fd) }
        src.resume()
        cancelWatchSource = src
    }

    private func drainCancelRequests() {
        // inode 校验：文件被删除重建则重挂 watcher（否则旧 fd 收不到新文件事件）
        let ino = ((try? FileManager.default.attributesOfItem(atPath: ipc.requestsURL.path))
            .map { ($0[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0 }) ?? 0
        if ino != cancelWatchIno {
            cancelWatchSource?.cancel()
            cancelWatchSource = nil
            startCancelWatcher()
        }
        let (displays, newOffset) = ipc.readCancelRequests(offset: cancelFileOffset)
        cancelFileOffset = newOffset
        guard !displays.isEmpty else { return }
        cancelInflight(matchingDisplay: displays)
    }

    private func startRefreshWatcher(fromEnd: Bool = false) {
        let fm = FileManager.default
        try? fm.createDirectory(at: ipc.dir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: ipc.refreshRequestsURL.path) {
            fm.createFile(atPath: ipc.refreshRequestsURL.path, contents: nil)
        }
        if let attrs = try? fm.attributesOfItem(atPath: ipc.refreshRequestsURL.path) {
            refreshWatchIno = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            refreshFileOffset = fromEnd ? ((attrs[.size] as? NSNumber)?.intValue ?? 0) : 0
        }
        let fd = open(ipc.refreshRequestsURL.path, O_RDONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename],
            queue: DispatchQueue(label: "com.guobin.fnnas.refreshwatch.\(accountID)"))
        src.setEventHandler { [weak self] in self?.drainRefreshRequests() }
        src.setCancelHandler { close(fd) }
        src.resume()
        refreshWatchSource = src
        drainRefreshRequests()
    }

    private func drainRefreshRequests() {
        guard refreshWatchSource != nil else { return }
        let ino = ((try? FileManager.default.attributesOfItem(atPath: ipc.refreshRequestsURL.path))
            .map { ($0[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0 }) ?? 0
        if ino != refreshWatchIno {
            refreshWatchSource?.cancel()
            refreshWatchSource = nil
            refreshFileOffset = 0
            startRefreshWatcher()
            return
        }
        let (reqs, newOffset) = ipc.readRefreshRequests(offset: refreshFileOffset)
        refreshFileOffset = newOffset
        let now = Date().timeIntervalSince1970
        for req in reqs {
            refreshSeenLock.lock()
            let dup = refreshSeenIDs.contains(req.id)
            if !dup {
                refreshSeenIDs.append(req.id)
                if refreshSeenIDs.count > 128 { refreshSeenIDs.removeFirst(refreshSeenIDs.count - 128) }
            }
            refreshSeenLock.unlock()
            if !dup && now - req.ts <= 60 { Task { await self.handleRefreshRequest(req) } }
        }
    }

    private func resolveRefreshRemotePath(_ input: String) -> String? {
        if let range = input.range(of: "/Library/CloudStorage/") {
            let tail = String(input[range.upperBound...])
            guard let slash = tail.firstIndex(of: "/") else { return nil }
            let folder = String(tail[..<slash])
            // 本地 CloudStorage 路径必须属于本域挂载目录，避免跨账号刷新串路径
            guard isOwnMountFolder(folder) else { return nil }
            return resolveDisplayRelToRemote(String(tail[tail.index(after: slash)...]))
        }
        let trimmed = input.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return resolveDisplayRelToRemote(trimmed)
    }

    private func isOwnMountFolder(_ folder: String) -> Bool {
        let map = AccountStore.loadMountMap()
        if let mine = map.first(where: { $0.domainID == domain.identifier.rawValue }) {
            let mineFolder = (mine.mountPath as NSString).lastPathComponent
            return folder == mineFolder || folder == mine.displayName || folder.hasSuffix("-" + mine.displayName)
        }
        if let other = map.first(where: { ( $0.mountPath as NSString).lastPathComponent == folder }) {
            return other.domainID == domain.identifier.rawValue
        }
        return folder == domain.displayName || folder.hasSuffix("-" + domain.displayName)
    }

    private func resolveDisplayRelToRemote(_ rel: String) -> String {
        if rel.isEmpty { return "" }
        let comps = rel.split(separator: "/").map(String.init)
        guard let first = comps.first else { return "" }
        let rootMap = ipc.readRootMap() ?? [:]
        var rootRemote = rootMap.first(where: { $0.value == first })?.key
        if rootRemote == nil {
            rootRemote = rootMap.keys.first(where: { ($0 as NSString).lastPathComponent == first })
        }
        if rootRemote == nil {
            cacheLock.lock()
            rootRemote = userHomePaths.first(where: { ($0 as NSString).lastPathComponent == first })
            cacheLock.unlock()
        }
        if let rootRemote {
            return comps.count > 1 ? rootRemote + "/" + comps.dropFirst().joined(separator: "/") : rootRemote
        }
        return rel
    }

    private func handleRefreshRequest(_ req: CancelIPC.RefreshRequest) async {
        var targets: [(String, NSFileProviderItemIdentifier)] = []
        if req.target == nil || req.target?.isEmpty == true {
            targets = [("挂载根目录", .rootContainer)]
        } else if let raw = req.target, raw != "root" {
            if let remote = resolveRefreshRemotePath(raw) {
                if remote.isEmpty {
                    targets = [("挂载根目录", .rootContainer)]
                } else {
                    targets = [(remote, itemPathMap.identifier(for: remote))]
                }
            } else if raw.contains("/Library/CloudStorage/") {
                // 本地路径属于其他挂载域时明确拒绝，绝不误刷本域根目录
                let resp = CancelIPC.RefreshResponse(id: req.id, ok: false, summary: "目标路径不属于本账号挂载目录")
                ipc.writeRefreshResponse(resp)
                return
            } else {
                targets = [("挂载根目录", .rootContainer)]
            }
        } else {
            targets = [("挂载根目录", .rootContainer)]
        }

        var okCount = 0
        var totalItems = 0
        var errors: [String] = []
        for (label, cid) in targets where cid != .trashContainer {
            do {
                let items = try await enumerate(containerID: cid)
                dirLock.lock()
                dirLastRemoteCheckAt[cid] = Date()
                dirLock.unlock()
                signalWorkingSet()
                signalTrash()
                if cid == .rootContainer {
                    _ = try? await enumerate(containerID: .trashContainer)
                }
                okCount += 1
                totalItems += items.count
                Self.log.info("手动刷新目录完成 \(label, privacy: .public) \(items.count, privacy: .public) 项")
            } catch {
                errors.append("\(label): \(error.localizedDescription)")
            }
        }
        let ok = errors.isEmpty && okCount > 0
        let summary: String
        if ok {
            summary = targets.count == 1
                ? "已刷新 \(targets[0].0)（共 \(totalItems) 项）"
                : "已刷新 \(okCount) 个目录（共 \(totalItems) 项）"
        } else {
            summary = "刷新部分/全部失败（成功 \(okCount)/\(targets.count)）：" + errors.prefix(3).joined(separator: "; ")
        }
        ipc.writeRefreshResponse(CancelIPC.RefreshResponse(id: req.id, ok: ok, summary: summary))
    }

    /// enumerateChanges 增量对账前的节流远端核对：锚点未变只代表本进程旧快照，先确认远端再决定是否报 syncAnchorExpired
    func reconcileChangesRemotely(containerID: NSFileProviderItemIdentifier) async {
        guard containerID != .workingSet else { return }
        let cooldown = currentSettings.manualRefreshCooldownSec
        guard cooldown > 0 else { return }
        dirLock.lock()
        let now = Date()
        if let last = dirLastRemoteCheckAt[containerID], now.timeIntervalSince(last) < TimeInterval(cooldown) {
            dirLock.unlock()
            return
        }
        dirLastRemoteCheckAt[containerID] = now
        dirLock.unlock()
        guard let (entries, items) = try? await loadContainer(containerID: containerID) else { return }
        recordDirectorySnapshot(containerID: containerID, entries: entries, items: items, fromPoll: true)
    }

    /// 按挂载相对路径取消在途下载（宿主服务菜单"取消下载"入口）。
    /// display 实时计算再比对，避免登记时的临时名与真实挂载名不一致
    private func cancelInflight(matchingDisplay displays: [String]) {
        inFlightLock.lock()
        let hits = inFlightDownloads.filter { entry in
            guard let p = entry.value.path else { return false }
            return displays.contains(displayPath(for: p) ?? "\u{0}")
        }
        hits.forEach { inFlightDownloads.removeValue(forKey: $0.key) }
        inFlightLock.unlock()
        for (_, entry) in hits {
            Self.log.info("服务菜单取消下载 \(entry.path ?? "?", privacy: .public)")
            entry.progress?.cancel()
            entry.task.cancel()
        }
        publishInflight()
    }

    private func ensureClient() async throws -> FnOSClient {
        let path = SharedConfig.configPath(accountID: accountID)
        let modDate = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        clientLock.lock()
        let now = Date()
        if let existing = client {
            let freshCheck = now.timeIntervalSince(lastConfigCheckAt) < 2
            if freshCheck {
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
        let newMod = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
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

    // MARK: - 缓存

    func cachedItem(for identifier: NSFileProviderItemIdentifier) throws -> NSFileProviderItem {
        if identifier == .rootContainer {
            return FnOSItem(identifier: .rootContainer, remotePath: nil,
                            name: domain.displayName, parentID: .rootContainer,
                            isDirectory: true, size: 0, mtime: Date(timeIntervalSince1970: 0))
        }
        if identifier == .trashContainer {
            return FnOSItem(identifier: .trashContainer, remotePath: nil,
                            name: "回收站", parentID: .trashContainer,
                            isDirectory: true, size: 0, mtime: Date(timeIntervalSince1970: 0))
        }
        guard let path = remotePath(for: identifier) else { throw FnOSErrors.noSuchItem() }
        let parent = parentItemID(for: path)
        if let e = entry(for: path) {
            return FnOSItem(entry: e, identifier: identifier, parent: parent, pinStore: itemPathMap.pinStore)
        }
        return FnOSItem.placeholder(path: path, identifier: identifier, parentID: parent,
                                    pinStore: itemPathMap.pinStore)
    }

    private func trashParentID(for path: String) -> NSFileProviderItemIdentifier {
        let parts = path.split(separator: "/")
        // volX/uid/.@#local/trash/<name> 直属各卷回收站根 → trashContainer
        if parts.count <= 5 {
            return .trashContainer
        }
        if let parentPath = ItemID.parentPath(of: path) {
            return itemPathMap.identifier(for: parentPath)
        }
        return .trashContainer
    }

    private func entry(for path: String) -> FnOSEntry? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return cache[path]
    }

    private var sizeHealCheckedAt: [String: Date] {
        get { sync.sizeHealCheckedAt }
        set { sync.sizeHealCheckedAt = newValue }
    }

    private func insert(_ e: FnOSEntry) {
        cacheLock.lock(); cache[e.path] = e; cacheLock.unlock()
    }

    private func remove(path: String) {
        cacheLock.lock()
        let prefix = path + "/"
        for k in cache.keys where k == path || k.hasPrefix(prefix) { cache.removeValue(forKey: k) }
        cacheLock.unlock()
        workingSetRemove(path: path)
    }

    /// 跨卷合并视图可能存在重名条目（如两个 Videos、ollama），
    /// 同一目录不允许同名 item，附加卷号后缀消歧；远端路径不变
    private func disambiguateRoot(_ entries: [FnOSEntry]) -> [FnOSEntry] {
        guard currentSettings.disambiguateEnabled else { return entries }
        var nameCount: [String: Int] = [:]
        for e in entries { nameCount[e.name, default: 0] += 1 }
        // 预留原本不重名的实体名称，避免消歧生成名撞上远端真实存在的同名文件夹（如字面量 "Videos (vol1)"）
        var used = Set(entries.filter { nameCount[$0.name] == 1 }.map { $0.name })
        return entries.map { e -> FnOSEntry in
            guard nameCount[e.name, default: 0] > 1 else { return e }
            let vol = e.storageId.map { "vol\($0)" } ?? "远端"
            var candidate = "\(e.name) (\(vol))"
            var seq = 2
            while used.contains(candidate) {
                candidate = "\(e.name) (\(vol)) \(seq)"
                seq += 1
            }
            used.insert(candidate)
            return FnOSEntry(name: candidate, path: e.path,
                             isDirectory: e.isDirectory, size: e.size,
                             mtime: e.mtime, storageId: e.storageId)
        }
    }

    /// 枚举目录（供 enumerator 调用）
    func enumerate(containerID: NSFileProviderItemIdentifier) async throws -> [FnOSItem] {
        let (entries, items) = try await loadContainer(containerID: containerID)
        recordDirectorySnapshot(containerID: containerID, entries: entries, items: items, fromPoll: false)
        return items
    }

    private func loadContainer(containerID: NSFileProviderItemIdentifier) async throws -> ([FnOSEntry], [FnOSItem]) {
        let c = try await ensureClient()
        do {
            if containerID == .rootContainer {
                var seenPaths = Set<String>()
                let raw = try await c.list(nil).filter { seenPaths.insert($0.path).inserted }
                let disambiguated = disambiguateRoot(raw)
                disambiguated.forEach(insert)
                userHomePaths = raw.map { $0.path }
                // 持久化根目录"远端路径→显示名"映射：扩展重启后 cache 为空时
                // displayPath 仍能得到带消歧后缀的名字
                writeRootMapWithLegacyMirror(Dictionary(disambiguated.map { ($0.path, $0.name) },
                                                                 uniquingKeysWith: { _, new in new }))
                return (disambiguated, disambiguated.map { makeItem(entry: $0, parent: .rootContainer) })
            }
            if containerID == .trashContainer {
                if allTrashRootPaths().isEmpty, let raw = try? await c.list(nil) {
                    userHomePaths = raw.map { $0.path }
                }
                var entries: [FnOSEntry] = []
                for trashRoot in allTrashRootPaths() {
                    let listed = (try? await c.list(trashRoot)) ?? []
                    for e in listed where !e.name.hasPrefix("._") && e.name != ".DS_Store" {
                        // 回收站内文件名带 .~#N 去重后缀，显示时还原
                        entries.append(FnOSEntry(name: Self.stripTrashSuffix(e.name), path: e.path,
                                                 isDirectory: e.isDirectory, size: e.size,
                                                 mtime: e.mtime, storageId: e.storageId))
                    }
                }
                entries.forEach(insert)
                Self.log.info("loadContainer .trashContainer roots=\(self.allTrashRootPaths().count, privacy: .public) items=\(entries.count, privacy: .public)")
                return (entries, entries.map { makeItem(entry: $0, parent: .trashContainer) })
            }
            guard let path = remotePath(for: containerID) else { throw FnOSErrors.noSuchItem() }
            var seenSub = Set<String>()
            let entries = try await c.list(path).filter { seenSub.insert($0.path).inserted }
            entries.forEach(insert)
            return (entries, entries.map { makeItem(entry: $0, parent: containerID) })
        } catch let e as FnOSError where e.isSessionError {
            clientLock.lock(); client = nil; clientLock.unlock()
            throw FnOSErrors.serverUnreachable(e.localizedDescription)
        } catch let e as FnOSError where e.isNotFound {
            throw FnOSErrors.noSuchItem()
        }
    }

    /// NAS 回收站按卷隔离：每个用户卷根（vol{v}/{uid}）下各有独立的 .@#local/trash
    private static func volumeTrashRoot(forPath path: String) -> String? {
        let parts = path.split(separator: "/")
        guard parts.count >= 2, parts[0].hasPrefix("vol") else { return nil }
        return "\(parts[0])/\(parts[1])/.@#local/trash"
    }

    private static func isTrashPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return parts.count >= 4 && parts[2] == ".@#local" && parts[3] == "trash"
    }

    private func allTrashRootPaths() -> [String] {
        var seen = Set<String>()
        var roots: [String] = []
        for p in userHomePaths {
            let parts = p.split(separator: "/")
            guard parts.count >= 2 else { continue }
            let root = "\(parts[0])/\(parts[1])/.@#local/trash"
            if seen.insert(root).inserted { roots.append(root) }
        }
        return roots.sorted()
    }

    private func signalTrash() {
        guard let mgr = NSFileProviderManager(for: domain) else {
            Self.log.error("signalTrash: NSFileProviderManager 为 nil")
            return
        }
        mgr.signalEnumerator(for: .trashContainer) { error in
            if let error {
                Self.log.error("signalTrash 失败: \(error.localizedDescription, privacy: .public)")
            } else {
                Self.log.info("signalTrash 成功")
            }
        }
    }

    static func stripTrashSuffix(_ name: String) -> String {
        if let r = name.range(of: "\\.~#\\d+$", options: .regularExpression) {
            return String(name[..<r.lowerBound])
        }
        return name
    }

    // MARK: - NSFileProviderReplicatedExtension

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier,
                    request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        return FnOSEnumerator(containerItemIdentifier: containerItemIdentifier, provider: self)
    }

    func item(for identifier: NSFileProviderItemIdentifier,
              request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress()
        Task {
            do {
                let item = try await resolveItem(identifier)
                completionHandler(item, nil)
            } catch {
                completionHandler(nil, FnOSErrors.map(error))
            }
        }
        return progress
    }

    func resolveItemPublic(_ identifier: NSFileProviderItemIdentifier) async throws -> NSFileProviderItem {
        try await resolveItem(identifier)
    }

    private func resolveItem(_ identifier: NSFileProviderItemIdentifier) async throws -> NSFileProviderItem {
        if identifier == .rootContainer || identifier == .trashContainer {
            return try cachedItem(for: identifier)
        }
        guard let path = remotePath(for: identifier) else { throw FnOSErrors.noSuchItem() }
        if entry(for: path) == nil {
            // 缓存未命中：通过 prop 或父目录枚举刷新
            let parentPath = ItemID.parentPath(of: path)
            let c = try await ensureClient()
            if let parentPath, parentPath.split(separator: "/").count >= 3 {
                for e in (try? await c.list(parentPath)) ?? [] { self.insert(e) }
            } else {
                let raw = (try? await c.list(nil)) ?? []
                for e in disambiguateRoot(raw) { self.insert(e) }
                userHomePaths = raw.map { $0.path }
            }
            if entry(for: path) == nil { throw FnOSErrors.noSuchItem(path) }
        }
        // 缓存命中但尺寸异常小（如错误页钉死的 736 字节）时，item(for:) 不能直接把脏尺寸交给系统；
        // 借 healStaleSize 查 NAS 真值并经工作集/evict 修正 fileproviderd 的 documentSize（按路径节流）
        let healKB = currentSettings.healThresholdKB
        if let it = try cachedItem(for: identifier) as? FnOSItem, !it.isDirectory, healKB > 0, it.byteSize < Int64(healKB) * 1024 {
            let cooldown = TimeInterval(currentSettings.healCooldownSec)
            let shouldCheck = cacheLock.withLock {
                let lastCheck = sizeHealCheckedAt[path] ?? .distantPast
                guard Date().timeIntervalSince(lastCheck) > cooldown else { return false }
                sizeHealCheckedAt[path] = Date()
                return true
            }
            if shouldCheck, let c = try? await ensureClient(),
               let fixed = await healStaleSize(item: it, path: path, client: c) {
                return fixed
            }
        }
        return try cachedItem(for: identifier)
    }

    /// 元数据自愈：NAS 偶发返回的 736 字节错误页曾被误存，导致元数据钉死在错误大小、
    /// 拉取死循环。比对 NAS 真实属性，不符时返回修正条目（同时写回本地缓存）。
    private func healStaleSize(item: FnOSItem, path: String, client: FnOSClient) async -> FnOSItem? {
        guard !item.isDirectory else { return nil }
        // placeholder 条目（cache 未命中兜底：size=0 + epoch 时间）也算待修复
        let isPlaceholder = item.byteSize == 0 && item.modified.timeIntervalSince1970 == 0
        guard isPlaceholder || item.byteSize > 0 else { return nil }
        let parentPath = ItemID.parentPath(of: path)
        // 长连接 session 过期时 file.ls 首次会触发重连，重连期间并发请求可能瞬时报错；
        // 非取消时多试一次，且不能用 try? 静默吞掉错误原因
        var entries: [FnOSEntry]? = nil
        for attempt in 0..<2 {
            if Task.isCancelled { return nil }
            do {
                entries = try await client.list(parentPath)
                break
            } catch {
                if Task.isCancelled { return nil }
                Self.log.warning("元数据自愈查询失败(第\(attempt + 1)次) \(path, privacy: .public): \(String(describing: error), privacy: .public)")
                if attempt == 0 { try? await Task.sleep(nanoseconds: 500_000_000) }
            }
        }
        guard let list = entries, let truth = list.first(where: { $0.path == path }) else { return nil }
        guard isPlaceholder || truth.size != item.byteSize else { return nil }
        Self.log.warning("元数据自愈 \(path, privacy: .public): \(item.byteSize, privacy: .public) → \(truth.size, privacy: .public)")
        let entry = FnOSEntry(name: item.name, path: path, isDirectory: false,
                              size: truth.size, mtime: truth.mtime, storageId: truth.storageId)
        insert(entry)
        let fixed = FnOSItem(identifier: item.itemIdentifier, remotePath: path,
                             name: item.name, parentID: item.parentID,
                             isDirectory: item.isDirectory, size: truth.size, mtime: truth.mtime,
                             pinStore: itemPathMap.pinStore)
        // 仅靠失败回包附带 item 不一定能更新 fileproviderd 库里的 documentSize（内核会按旧尺寸截断 read），
        // 同时推入工作集触发 enumerateChanges，并驱逐本地已缓存的错误尺寸分片，防止命中脏分片不再回调
        feedWorkingSet([fixed])
        NSFileProviderManager(for: domain)?.evictItem(identifier: item.itemIdentifier) { _ in }
        return fixed
    }

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier,
                       version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        guard let path = remotePath(for: itemIdentifier) else {
            completionHandler(nil, nil, FnOSErrors.noSuchItem())
            return Progress()
        }
        var item = (try? cachedItem(for: itemIdentifier)) as? FnOSItem
        let fileSize = item?.byteSize ?? 0
        let progress = Progress(totalUnitCount: max(fileSize, 1))
        let inflightId = UUID()
        let task = Task {
            defer { unregisterDownload(for: itemIdentifier, id: inflightId) }
            do {
                let c = try await ensureClient()
                // size=0（或异常小尺寸）污染条目在下载前先查 NAS 真值修正，避免按 0/错尺寸交付
                let hk = currentSettings.healThresholdKB
                if hk > 0, let it = item, it.byteSize < Int64(hk) * 1024 {
                    if let fixed = await healStaleSize(item: it, path: path, client: c) {
                        item = fixed as? FnOSItem
                        progress.totalUnitCount = max((fixed as? FnOSItem)?.byteSize ?? 1, 1)
                    }
                }
                let expected = item?.byteSize ?? 0
                if let localURL = self.sync.streamSessionManager.materializedFileIfReady(
                    for: itemIdentifier, expectedSize: expected,
                    mtime: item?.modified ?? Date(timeIntervalSince1970: 0)) {
                    Self.log.info("边下边存命中完整缓存，直接物化 \(path, privacy: .public)")
                    progress.completedUnitCount = progress.totalUnitCount
                    completionHandler(localURL, item, nil)
                    return
                }
                let tmpDir = try NSFileProviderManager(for: domain)!.temporaryDirectoryURL()
                let tmpURL = tmpDir.appendingPathComponent(UUID().uuidString)
                Self.log.info("全量下载 \(path, privacy: .public) size=\(expected, privacy: .public)")
                try await c.download(to: tmpURL, remotePath: path, progress: progress,
                                     expectedSize: expected > 0 ? expected : nil)
                if item == nil { item = (try cachedItem(for: itemIdentifier)) as? FnOSItem }
                completionHandler(tmpURL, item, nil)
            } catch {
                Self.log.error("全量下载失败 \(path, privacy: .public): \(String(describing: error), privacy: .public)")
                // 取消类错误必须翻译成 NSUserCancelledError 回传：原样回传 NSURLErrorCancelled
                // 会被 fileproviderd 当作扩展通信故障，Finder 弹"无法与帮助程序通信"
                if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                    completionHandler(nil, nil, NSError(domain: NSCocoaErrorDomain,
                                                        code: NSUserCancelledError))
                    return
                }
                // 元数据被污染（如钉死在 736 字节）会反复触发"大小不符"，此时查 NAS
                // 真实大小并把修正条目回传系统，打破死循环
                var healed: NSFileProviderItem?
                if let e = error as? FnOSError, case .badResponse(let msg) = e,
                   msg.contains("大小不符") || msg.contains("错误页"),
                   let c = try? await ensureClient(),
                   let it = try? cachedItem(for: itemIdentifier) as? FnOSItem {
                    healed = await healStaleSize(item: it, path: path, client: c)
                }
                completionHandler(nil, healed, FnOSErrors.map(error))
            }
        }
        inFlightLock.lock(); inFlightDownloads[itemIdentifier] = InFlightDownload(id: inflightId, task: task, progress: progress, path: path); inFlightLock.unlock()
        publishInflight()
        return progress
    }

    /// 用户在 Finder 中取消物化时由系统调用，中断该条目在途的网络传输
    func cancelRequest(forItemIdentifier itemIdentifier: NSFileProviderItemIdentifier,
                       completionHandler: @escaping () -> Void) {
        inFlightLock.lock()
        let inflight = inFlightDownloads[itemIdentifier]
        inFlightDownloads.removeValue(forKey: itemIdentifier)
        inFlightLock.unlock()
        guard let inflight else {
            Self.log.info("取消请求 \(itemIdentifier.rawValue, privacy: .public)：无在途下载")
            completionHandler()
            return
        }
        Self.log.info("取消下载 \(itemIdentifier.rawValue, privacy: .public)")
        // progress.cancel() 触发底层 cancellationHandler（中断 URLSession 传输 / 取消分片 Task）
        inflight.progress?.cancel()
        inflight.task.cancel()
        publishInflight()
        completionHandler()
    }

    func createItem(basedOn itemTemplate: NSFileProviderItem,
                    fields: NSFileProviderItemFields,
                    contents url: URL?,
                    options: NSFileProviderCreateItemOptions,
                    request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let progress = Progress()
        Task {
            do {
                let c = try await ensureClient()
                let name = itemTemplate.filename
                Self.log.info("createItem name=\(name, privacy: .public) fields=\(fields.rawValue, privacy: .public) opts=\(options.rawValue, privacy: .public) id=\(itemTemplate.itemIdentifier.rawValue, privacy: .public) parent=\(itemTemplate.parentItemIdentifier.rawValue, privacy: .public)")

                // parentItemIdentifier 能解析到真实远端目录（含 rootContainer → volX/uid）时，
                // 视为真实用户新建/重试：先在精确目标父目录查同名实现幂等，再 mkdir/upload。
                // mayAlreadyExist 与 __fp/fs/ 在 macOS VFS 写入中是常规下发参数，不能据此拒绝写操作。
                if itemTemplate.parentItemIdentifier != .trashContainer,
                   let destParent = try? parentRemotePath(of: itemTemplate.parentItemIdentifier) {
                    let destPath = "\(destParent)/\(name)"
                    let isFolderCreate = fields.contains(.parentItemIdentifier) && url == nil && !fields.contains(.contents)

                    if isFolderCreate {
                        let remoteItems = try await c.list(destParent)
                        var real = remoteItems.first(where: { $0.name == name })
                        if real == nil {
                            do {
                                try await c.mkdir(destPath)
                            } catch {
                                // 并发/重试下目录可能已由另一请求建好，复核一次再决定成败
                                if let again = try? await c.list(destParent), again.contains(where: { $0.name == name }) {
                                    Self.log.info("createItem mkdir 报错但远端已存在同名目录，按幂等成功处理: \(name, privacy: .public)")
                                } else {
                                    throw error
                                }
                            }
                            real = (try? await c.list(destParent))?.first(where: { $0.name == name })
                        }
                        let entry = real ?? FnOSEntry(name: name, path: destPath, isDirectory: true,
                                                      size: 0, mtime: Date(), storageId: nil)
                        insert(entry)
                        let created = makeItem(entry: entry, parent: itemTemplate.parentItemIdentifier)
                        feedWorkingSet([created])
                        completionHandler(created, [], false, nil)
                        return
                    }

                    guard let url else { throw FnOSErrors.serverUnreachable("创建条目缺少内容") }
                    let localAttr = try? FileManager.default.attributesOfItem(atPath: url.path)
                    let localSize = (localAttr?[.size] as? NSNumber)?.int64Value ?? 0
                    if options.contains(.mayAlreadyExist), localSize > 0,
                       let existing = try? await c.list(destParent),
                       let hit = existing.first(where: { $0.name == name && !$0.isDirectory && $0.size == localSize }) {
                        insert(hit)
                        let created = makeItem(entry: hit, parent: itemTemplate.parentItemIdentifier)
                        feedWorkingSet([created])
                        completionHandler(created, [], false, nil)
                        return
                    }
                    try await c.upload(localURL: url, destPath: destPath)
                    if let real = try? await c.list(destParent), let up = real.first(where: { $0.name == name }) {
                        insert(up)
                        let created = makeItem(entry: up, parent: itemTemplate.parentItemIdentifier)
                        feedWorkingSet([created])
                        completionHandler(created, [], false, nil)
                        return
                    }
                    let attr = try? FileManager.default.attributesOfItem(atPath: url.path)
                    let entry = FnOSEntry(name: name, path: destPath, isDirectory: false,
                                          size: (attr?[.size] as? NSNumber)?.int64Value ?? 0,
                                          mtime: (attr?[.modificationDate] as? Date) ?? Date(),
                                          storageId: nil)
                    insert(entry)
                    let created = makeItem(entry: entry, parent: itemTemplate.parentItemIdentifier)
                    feedWorkingSet([created])
                    completionHandler(created, [], false, nil)
                    return
                }

                // 父 ID 无法映射到远端路径（如未登记的 __fp/fs/... 磁盘导入）：仅做只读匹配，匹配不到则拒绝导入。
                var candidateParents: [String] = []
                if itemTemplate.parentItemIdentifier == .trashContainer {
                    candidateParents.append(contentsOf: allTrashRootPaths())
                }
                var listFailed = false
                if let rootList = try? await c.list(nil) {
                    for e in rootList where e.isDirectory {
                        if !candidateParents.contains(e.path) { candidateParents.append(e.path) }
                    }
                    let prefixes = Array(Set(rootList.map { ($0.path as NSString).deletingLastPathComponent })).sorted()
                    for p in prefixes where !p.isEmpty && p != "." && !candidateParents.contains(p) {
                        candidateParents.append(p)
                    }
                } else {
                    listFailed = true
                }
                if candidateParents.isEmpty, let ep = try? entryPrefix(), !candidateParents.contains(ep) {
                    candidateParents.append(ep)
                }

                if let knownPath = itemPathMap.path(for: itemTemplate.itemIdentifier),
                   itemTemplate.itemIdentifier != .rootContainer, itemTemplate.itemIdentifier != .trashContainer,
                   knownPath.split(separator: "/").count >= 3 {
                    let kpParent = (knownPath as NSString).deletingLastPathComponent
                    let leaf = (knownPath as NSString).lastPathComponent
                    if let items = try? await c.list(kpParent), let real = items.first(where: { $0.name == leaf }) {
                        insert(real)
                        let parentID: NSFileProviderItemIdentifier = kpParent.split(separator: "/").count < 3
                            ? .rootContainer : itemPathMap.identifier(for: kpParent)
                        completionHandler(makeItem(entry: real, parent: parentID), [], false, nil)
                        return
                    }
                }

                cacheLock.lock()
                let cachedParents = Array(Set(cache.values.filter { $0.name == name }.map { ($0.path as NSString).deletingLastPathComponent })).sorted()
                cacheLock.unlock()
                for p in cachedParents.prefix(12) where !candidateParents.contains(p) {
                    candidateParents.append(p)
                }
                for parent in candidateParents {
                    do {
                        let items = try await c.list(parent)
                        if let real = items.first(where: { $0.name == name }) {
                            insert(real)
                            let parentID: NSFileProviderItemIdentifier = itemTemplate.parentItemIdentifier != .rootContainer
                                ? itemTemplate.parentItemIdentifier
                                : (parent.split(separator: "/").count < 3 ? .rootContainer : itemPathMap.identifier(for: parent))
                            completionHandler(makeItem(entry: real, parent: parentID), [], false, nil)
                            return
                        }
                    } catch {
                        listFailed = true
                    }
                }

                Self.log.info("createItem 未解析父路径且未匹配只读返回 name=\(name, privacy: .public) listFailed=\(listFailed, privacy: .public)")
                completionHandler(nil, [], false, nil)
            } catch {
                Self.log.error("createItem 失败 \(itemTemplate.filename, privacy: .public): \(error.localizedDescription, privacy: .public)")
                completionHandler(nil, [], false, FnOSErrors.map(error))
            }
        }
        return progress
    }

    func modifyItem(_ item: NSFileProviderItem,
                    baseVersion: NSFileProviderItemVersion,
                    changedFields fields: NSFileProviderItemFields,
                    contents newContents: URL?,
                    options: NSFileProviderModifyItemOptions,
                    request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let progress = Progress()
        Task {
            await modifyQueue.run {
                await self.performModifyItem(item, fields: fields, newContents: newContents, options: options,
                                             completionHandler: completionHandler)
            }
        }
        return progress
    }

    private func performModifyItem(_ item: NSFileProviderItem,
                                   fields: NSFileProviderItemFields,
                                   newContents: URL?,
                                   options: NSFileProviderModifyItemOptions,
                                   completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) async {
        do {
            // 远端当前路径以映射表为准（itemIdentifier 永久不变；item.parentItemIdentifier 在模板里是目标父目录）
            guard let oldPath = remotePath(for: item.itemIdentifier) else {
                throw FnOSErrors.noSuchItem()
            }
            // modifyItem 各分支（废纸篓/改名/移动/上传）均已按当前状态做幂等判断，不再按 mayAlreadyExist / __fp/fs/ 提前返回
            Self.log.info("modifyItem name=\(item.filename, privacy: .public) fields=\(fields.rawValue, privacy: .public) opts=\(options.rawValue, privacy: .public) parentIsTrash=\(item.parentItemIdentifier == .trashContainer, privacy: .public)")
            let c = try await ensureClient()
            // 先取旧元数据：文件夹改名/移动后仍须回传 isDirectory=true，绝不能退化成 doc
            let oldEntry = entry(for: oldPath)
            let isDir = oldEntry?.isDirectory ?? (item.contentType?.conforms(to: UTType.folder) ?? false)
            let docNum = item.documentSize as? NSNumber
            let oldSize: Int64 = oldEntry?.size ?? (docNum?.int64Value ?? 0)
            let oldMtime: Date = oldEntry?.mtime ?? ((item.contentModificationDate as? Date) ?? Date())
            let fixedIdentifier = item.itemIdentifier

            // 移入废纸篓 → 文件所在卷的 NAS 回收站
            if item.parentItemIdentifier == .trashContainer {
                let isAlreadyInTrash = Self.isTrashPath(oldPath)
                guard let trashDir = Self.volumeTrashRoot(forPath: oldPath) else {
                    throw FnOSErrors.serverUnreachable("无法确定源文件所在卷的回收站路径")
                }
                var landed: FnOSEntry?
                if isAlreadyInTrash {
                    landed = oldEntry ?? FnOSEntry(name: (oldPath as NSString).lastPathComponent, path: oldPath,
                                                   isDirectory: isDir, size: oldSize,
                                                   mtime: oldMtime, storageId: nil)
                } else {
                    let beforePaths = ((try? await c.list(trashDir)) ?? []).reduce(into: Set<String>()) { $0.insert($1.path) }
                    try await withClient { try await $0.remove([oldPath], moveToTrashbin: true) }
                    for attempt in 0..<15 {
                        let listed = (try? await c.list(trashDir)) ?? []
                        let candidates = listed.filter { e in
                            !e.name.hasPrefix("._") && !beforePaths.contains(e.path) && Self.stripTrashSuffix(e.name) == item.filename
                        }
                        if let hit = candidates.sorted(by: { $0.name.count > $1.name.count }).first {
                            landed = hit
                            break
                        }
                        if attempt < 14 {
                            try await Task.sleep(nanoseconds: 200_000_000)
                        }
                    }
                }
                let entry: FnOSEntry
                if let landed {
                    entry = FnOSEntry(name: Self.stripTrashSuffix(landed.name), path: landed.path,
                                      isDirectory: landed.isDirectory, size: landed.size,
                                      mtime: landed.mtime, storageId: landed.storageId)
                } else {
                    Self.log.error("modifyItem 废纸篓未查到落盘条目，回退预期路径 trashDir=\(trashDir, privacy: .public) name=\(item.filename, privacy: .public)")
                    entry = FnOSEntry(name: item.filename, path: "\(trashDir)/\(item.filename)",
                                      isDirectory: isDir, size: oldSize,
                                      mtime: Date(), storageId: nil)
                }
                itemPathMap.repath(from: oldPath, to: entry.path)
                repathCache(from: oldPath, to: entry.path)
                insert(entry)
                let result = FnOSItem(entry: entry, identifier: fixedIdentifier, parent: .trashContainer)
                // 官方契约：trashed 顶层项留在工作集，其子项从工作集移除
                wsLock.lock()
                let childKeys = Set(wsStore.compactMap { key, value -> String? in
                    guard let p = value.remotePath, p.hasPrefix(oldPath + "/") else { return nil }
                    return key
                })
                wsLock.unlock()
                applyWorkingSetChanges(removingKeys: childKeys, upserting: [result])
                signalWorkingSet()
                signalTrash()
                completionHandler(result, [], false, nil)
                return
            }

            var newPath = oldPath
            let inTrash = oldPath.contains("/.@#local/trash")

            // 放回原处：从回收站 mv 回目标目录（异步任务，等待完成并还原文件名）
            if inTrash && fields.contains(.parentItemIdentifier) {
                let destDir = try parentRemotePath(of: item.parentItemIdentifier)
                try await withClient { try await $0.move([oldPath], to: destDir) }
                let realName = (oldPath as NSString).lastPathComponent
                var movedName: String? = nil
                for _ in 0..<20 {
                    try await Task.sleep(nanoseconds: 500_000_000)
                    if await remoteEntryExists("\(destDir)/\(item.filename)", client: c) {
                        movedName = item.filename; break
                    }
                    if await remoteEntryExists("\(destDir)/\(realName)", client: c) {
                        movedName = realName; break
                    }
                }
                guard let movedName else {
                    throw FnOSErrors.serverUnreachable("放回原处超时（目标目录可能存在同名文件）")
                }
                if movedName != item.filename {
                    try await withClient { try await $0.rename("\(destDir)/\(movedName)", to: item.filename) }
                }
                newPath = "\(destDir)/\(item.filename)"
                itemPathMap.repath(from: oldPath, to: newPath)
                repathCache(from: oldPath, to: newPath)
            } else {
                // 重命名：保留原 itemIdentifier，只更新路径映射与缓存
                if fields.contains(.filename) && item.filename != (newPath as NSString).lastPathComponent {
                    try await withClient { try await $0.rename(newPath, to: item.filename) }
                    let parent = ItemID.parentPath(of: newPath)
                    let renamedPath = (parent.map { $0 + "/" } ?? "") + item.filename
                    itemPathMap.repath(from: newPath, to: renamedPath)
                    repathCache(from: newPath, to: renamedPath)
                    newPath = renamedPath
                    Self.log.info("modifyItem 重命名完成 → \(item.filename, privacy: .public)")
                }
                // 移动：file.mv 为异步任务，确认目标落盘后再回传，避免紧随其后的改名 4100
                if fields.contains(.parentItemIdentifier) {
                    let newParent = try parentRemotePath(of: item.parentItemIdentifier)
                    let target = "\(newParent)/\(item.filename)"
                    if target != newPath {
                        try await withClient { try await $0.move([newPath], to: newParent) }
                        for _ in 0..<50 {
                            if await remoteEntryExists(target, client: c) { break }
                            try await Task.sleep(nanoseconds: 100_000_000)
                        }
                        itemPathMap.repath(from: newPath, to: target)
                        repathCache(from: newPath, to: target)
                        newPath = target
                        Self.log.info("modifyItem 移动完成 → \(target, privacy: .public)")
                    }
                }
            }
            // 内容修改（仅文件）
            if !isDir, fields.contains(.contents), let newContents {
                try await withClient { try await $0.upload(localURL: newContents, destPath: newPath) }
            }

            let attr = newContents.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }
            let entry = FnOSEntry(name: item.filename, path: newPath,
                                  isDirectory: isDir,
                                  size: (attr?[.size] as? NSNumber)?.int64Value ?? oldSize,
                                  mtime: (attr?[.modificationDate] as? Date) ?? oldMtime,
                                  storageId: oldEntry?.storageId ?? nil)
            insert(entry)
            let result = FnOSItem(entry: entry, identifier: fixedIdentifier, parent: item.parentItemIdentifier)
            feedWorkingSet([result])
            signalWorkingSet()
            signalTrash()
            completionHandler(result, [], false, nil)
        } catch {
            Self.log.error("modifyItem 失败 identifier=\(item.itemIdentifier.rawValue, privacy: .public) filename=\(item.filename, privacy: .public): \(error.localizedDescription, privacy: .public)")
            completionHandler(nil, [], false, FnOSErrors.map(error))
        }
    }

    func deleteItem(identifier itemIdentifier: NSFileProviderItemIdentifier,
                    baseVersion: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions,
                    request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        let progress = Progress()
        Task {
            do {
                guard let path = remotePath(for: itemIdentifier) else {
                    throw FnOSErrors.noSuchItem()
                }
                // 已在回收站内的条目 → 彻底删除；否则移入 NAS 回收站
                let inTrash = Self.isTrashPath(path)
                try await withClient { try await $0.remove([path], moveToTrashbin: !inTrash && currentSettings.moveToTrash) }
                itemPathMap.forget(path: path)
                remove(path: path)
                signalWorkingSet()
                signalTrash()
                completionHandler(nil)
            } catch {
                completionHandler(FnOSErrors.map(error))
            }
        }
        return progress
    }

    // MARK: - 工具

    private func parentRemotePath(of identifier: NSFileProviderItemIdentifier) throws -> String {
        if identifier == .rootContainer {
            // 根容器：用户 home 没有单一远端路径；顶层条目直接用 volX/uid 前缀
            // 取第一个用户目录条目的父路径（vol3/1000）
            let c = try? entryPrefix()
            if let c { return c }
            throw FnOSErrors.serverUnreachable("尚未获取用户目录结构")
        }
        guard let p = remotePath(for: identifier) else { throw FnOSErrors.noSuchItem() }
        return p
    }

    /// 用户 home 前缀（如 vol3/1000），从首次枚举缓存推出
    private func entryPrefix() throws -> String {
        if let first = userHomePaths.first {
            return (first as NSString).deletingLastPathComponent
        }
        throw FnOSErrors.serverUnreachable("请先在 Finder 中打开一次 NAS 目录")
    }

    private func signalWorkingSet() {
        guard let mgr = NSFileProviderManager(for: domain) else { return }
        mgr.signalEnumerator(for: .workingSet) { _ in }
    }

    // MARK: - 右键自定义动作（固定到本地 / 取消固定 / 释放空间）

    private static let actionPin = "com.guobin.fnnas.action.pinItem"
    private static let actionUnpin = "com.guobin.fnnas.action.unpinItem"
    private static let actionEvict = "com.guobin.fnnas.action.evictCache"

    func performAction(identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
                       onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
                       completionHandler: @escaping (Error?) -> Void) -> Progress {
        let targets = itemIdentifiers.filter {
            guard $0 != .rootContainer, $0 != .trashContainer, $0 != .workingSet else { return false }
            if let item = try? cachedItem(for: $0) as? FnOSItem, item.parentID == .trashContainer {
                return false
            }
            return true
        }
        let progress = Progress(totalUnitCount: Int64(max(targets.count, 1)))
        switch actionIdentifier.rawValue {
        case Self.actionPin, Self.actionUnpin:
            pinStore.setPinned(actionIdentifier.rawValue == Self.actionPin, for: targets)
            pushPinMetadataUpdates(for: targets)
            progress.completedUnitCount = progress.totalUnitCount
            completionHandler(nil)
        case Self.actionEvict:
            sync.streamSessionManager.discard(itemIdentifiers: targets)
            guard let mgr = NSFileProviderManager(for: domain) else {
                progress.completedUnitCount = progress.totalUnitCount
                completionHandler(FnOSErrors.serverUnreachable("无法访问文件提供程序管理器"))
                return progress
            }
            let lock = NSLock()
            var finished = false
            var firstError: Error?
            let group = DispatchGroup()
            progress.cancellationHandler = {
                lock.lock()
                defer { lock.unlock() }
                if !finished {
                    finished = true
                    completionHandler(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                }
            }
            for id in targets {
                group.enter()
                mgr.evictItem(identifier: id) { error in
                    lock.lock()
                    if firstError == nil, let error { firstError = error }
                    lock.unlock()
                    progress.completedUnitCount += 1
                    group.leave()
                }
            }
            DispatchQueue.global().async {
                group.wait()
                lock.lock()
                if finished {
                    lock.unlock()
                    return
                }
                finished = true
                let err = firstError
                lock.unlock()
                self.signalWorkingSet()
                completionHandler(err)
            }
        default:
            progress.completedUnitCount = progress.totalUnitCount
            completionHandler(NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
        }
        return progress
    }

    private var pinStore: PinStore { itemPathMap.pinStore }

    private func pushPinMetadataUpdates(for identifiers: [NSFileProviderItemIdentifier]) {
        var itemsByKey: [String: FnOSItem] = [:]
        for id in identifiers {
            if let item = try? cachedItem(for: id) as? FnOSItem {
                itemsByKey[id.rawValue] = item
            }
        }
        guard !itemsByKey.isEmpty else { return }
        wsLock.lock()
        for (key, item) in itemsByKey { wsStore[key] = item }
        wsVersion &+= 1
        wsDeltas.append((wsVersion, Set(itemsByKey.keys), []))
        if wsDeltas.count > 64 { wsDeltas.removeFirst(wsDeltas.count - 64) }
        wsLock.unlock()
        signalWorkingSet()
    }

    func supportedServiceSources(for itemIdentifier: NSFileProviderItemIdentifier,
                                 completionHandler: @escaping ([NSFileProviderServiceSource]?, Error?) -> Void) -> Progress {
        cacheActionSourcesLock.lock()
        let existing = cacheActionSources[itemIdentifier.rawValue]
        if existing == nil {
            cacheActionSources[itemIdentifier.rawValue] = CacheActionsServiceSource(itemIdentifier: itemIdentifier, provider: self)
        }
        let cacheSource = cacheActionSources[itemIdentifier.rawValue]!
        cacheActionSourcesLock.unlock()
        let streamSource = sync.streamSessionManager.serviceSource(for: itemIdentifier)
        completionHandler([cacheSource, streamSource], nil)
        return Progress()
    }

    // MARK: - 目录自动刷新

    private struct DirSyncState {
        var fingerprint: String
        var anchor: String
        var idToPath: [String: String]
        var lastBrowsedAt: Date
        var tracked: Bool
    }

    /// 同一 domainID 在同一扩展进程内可能被实例化为多个 FileProviderExtension 对象：
    /// 同步锚点/指纹、工作集版本、路径映射与在途下载必须按域共享，而不同账号（不同 domainID）完全隔离。
    private final class DomainSharedContext {
        static let registryLock = NSLock()
        static var registry: [String: DomainSharedContext] = [:]

        let lock = NSLock()
        var liveCount = 0
        let itemPathMap: ItemPathMap

        var client: FnOSClient?
        let clientLock = NSLock()
        var clientConfigModDate: Date?
        var lastConfigCheckAt: Date = .distantPast

        let cacheLock = NSLock()
        var cache: [String: FnOSEntry] = [:]
        var userHomePaths: [String] = []
        var sizeHealCheckedAt: [String: Date] = [:]

        let thumbQualityLock = NSLock()
        var thumbPreferredQuality: String?

        let refreshSeenLock = NSLock()
        var refreshSeenIDs: [String] = []
        var dirLastRemoteCheckAt: [NSFileProviderItemIdentifier: Date] = [:]

        var inFlightDownloads: [NSFileProviderItemIdentifier: InFlightDownload] = [:]
        let inFlightLock = NSLock()

        let dirLock = NSLock()
        let dirAnchorEpoch = String(UUID().uuidString.prefix(8)).lowercased()
        var dirAnchorSeq: UInt64 = 0
        var dirStates: [NSFileProviderItemIdentifier: DirSyncState] = [:]
        var dirRecordsLoaded = false
        var dirRefreshTask: Task<Void, Never>?
        var dirRefreshTaskID: UUID?
        var dirPollInFlight = false

        let wsLock = NSLock()
        var wsStore: [String: FnOSItem] = [:]
        var wsVersion: UInt64 = UInt64(Date().timeIntervalSince1970)
        var wsDeltas: [(version: UInt64, upserted: Set<String>, deleted: Set<String>)] = []
        var warmUpDone = false

        let accountID: String
        let domain: NSFileProviderDomain
        lazy var streamSessionManager: StreamSessionManager = {
            StreamSessionManager(accountID: accountID, domain: domain, itemPathMap: itemPathMap,
                                 metaLookup: { [weak self] itemID -> (size: Int64, mtime: Date)? in
                                     guard let self, let path = self.itemPathMap.path(for: itemID) else { return nil }
                                     self.cacheLock.lock()
                                     defer { self.cacheLock.unlock() }
                                     guard let e = self.cache[path], !e.isDirectory, e.size > 0 else { return nil }
                                     return (e.size, e.mtime)
                                 })
        }()

        init(accountID: String, domain: NSFileProviderDomain) {
            self.accountID = accountID
            self.domain = domain
            itemPathMap = ItemPathMap(fileURL: URL(fileURLWithPath: SharedConfig.accountDir(accountID))
                .appendingPathComponent("itemmap.json"))
        }
    }

    private var dirLock: NSLock { sync.dirLock }
    private var dirAnchorEpoch: String { sync.dirAnchorEpoch }
    private var dirAnchorSeq: UInt64 {
        get { sync.dirAnchorSeq }
        set { sync.dirAnchorSeq = newValue }
    }
    private var dirStates: [NSFileProviderItemIdentifier: DirSyncState] {
        get { sync.dirStates }
        set { sync.dirStates = newValue }
    }
    private var dirRecordsLoaded: Bool {
        get { sync.dirRecordsLoaded }
        set { sync.dirRecordsLoaded = newValue }
    }
    private var dirRefreshTask: Task<Void, Never>? {
        get { sync.dirRefreshTask }
        set { sync.dirRefreshTask = newValue }
    }
    private var dirRefreshTaskID: UUID? {
        get { sync.dirRefreshTaskID }
        set { sync.dirRefreshTaskID = newValue }
    }
    private var dirPollInFlight: Bool {
        get { sync.dirPollInFlight }
        set { sync.dirPollInFlight = newValue }
    }

    private var trackedDirsFileURL: URL {
        URL(fileURLWithPath: SharedConfig.accountDir(accountID), isDirectory: true)
            .appendingPathComponent("tracked-dirs.json")
    }

    private func nextDirAnchorLocked() -> String {
        dirAnchorSeq &+= 1
        return "dir-\(dirAnchorEpoch)-\(dirAnchorSeq)"
    }

    private static func directoryFingerprint(_ entries: [FnOSEntry]) -> String {
        let rows = entries.map { e in
            "\(e.path)|\(e.name)|\(e.size)|\(Int(e.mtime.timeIntervalSince1970))|\(e.isDirectory ? 1 : 0)"
        }.sorted()
        return "\(rows.count):\(rows.joined(separator: "\n"))"
    }

    private func loadTrackedDirectoryRecords() {
        dirLock.lock()
        defer { dirLock.unlock() }
        guard !dirRecordsLoaded else { return }
        dirRecordsLoaded = true
        dirStates[.rootContainer] = DirSyncState(
            fingerprint: "", anchor: nextDirAnchorLocked(), idToPath: [:],
            lastBrowsedAt: .distantPast, tracked: true)
        if let data = try? Data(contentsOf: trackedDirsFileURL),
           let saved = try? JSONDecoder().decode([String: TimeInterval].self, from: data) {
            for (rawID, ts) in saved.sorted(by: { $0.value > $1.value }).prefix(100) {
                let cid = NSFileProviderItemIdentifier(rawValue: rawID)
                guard cid != .rootContainer, cid != .trashContainer, cid != .workingSet else { continue }
                guard itemPathMap.path(for: cid) != nil else { continue }
                dirStates[cid] = DirSyncState(
                    fingerprint: "", anchor: nextDirAnchorLocked(), idToPath: [:],
                    lastBrowsedAt: Date(timeIntervalSince1970: ts), tracked: true)
            }
        }
    }

    private func saveTrackedDirectoryRecords() {
        dirLock.lock()
        let top = dirStates
            .filter { $0.value.tracked && $0.key != .rootContainer && $0.key != .trashContainer }
            .sorted { $0.value.lastBrowsedAt > $1.value.lastBrowsedAt }
            .prefix(100)
        let map = Dictionary(uniqueKeysWithValues: top.map { ($0.key.rawValue, $0.value.lastBrowsedAt.timeIntervalSince1970) })
        dirLock.unlock()
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? FileManager.default.createDirectory(at: trackedDirsFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: trackedDirsFileURL, options: .atomic)
    }

    private func startDirectoryAutoRefresh() {
        dirLock.lock()
        if let t = dirRefreshTask, !t.isCancelled {
            dirLock.unlock()
            return
        }
        let taskID = UUID()
        dirRefreshTaskID = taskID
        dirRefreshTask = Task { [weak self] in
            var lastRun = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, !Task.isCancelled else { break }
                let interval = self.currentSettings.dirRefreshSec
                guard interval > 0 else { lastRun = Date(); continue }
                guard Date().timeIntervalSince(lastRun) >= TimeInterval(interval) else { continue }
                lastRun = Date()
                await self.pollTrackedDirectories()
            }
            let s = self?.sync
            s?.dirLock.lock()
            if s?.dirRefreshTaskID == taskID {
                s?.dirRefreshTask = nil
                s?.dirRefreshTaskID = nil
            }
            s?.dirLock.unlock()
        }
        dirLock.unlock()
    }

    private func beginDirectoryPoll() -> [NSFileProviderItemIdentifier]? {
        dirLock.lock()
        defer { dirLock.unlock() }
        if dirPollInFlight { return nil }
        dirPollInFlight = true
        let ordered = dirStates
            .filter { $0.key == .rootContainer || $0.key == .trashContainer || $0.value.tracked }
            .sorted { lhs, rhs in
                if lhs.key == .rootContainer { return true }
                if rhs.key == .rootContainer { return false }
                return lhs.value.lastBrowsedAt > rhs.value.lastBrowsedAt
            }
            .map { $0.key }
        var result = Array(ordered.filter { $0 != .trashContainer }.prefix(99))
        result.insert(.trashContainer, at: min(1, result.count))
        return result
    }

    private func endDirectoryPoll() {
        dirLock.lock()
        dirPollInFlight = false
        dirLock.unlock()
    }

    private func pollTrackedDirectories() async {
        guard let candidates = beginDirectoryPoll() else { return }
        defer { endDirectoryPoll() }

        for cid in candidates {
            if Task.isCancelled || currentSettings.dirRefreshSec <= 0 { return }
            guard let (entries, items) = try? await loadContainer(containerID: cid) else { continue }
            recordDirectorySnapshot(containerID: cid, entries: entries, items: items, fromPoll: true)
        }
    }

    private func recordDirectorySnapshot(containerID: NSFileProviderItemIdentifier,
                                         entries: [FnOSEntry], items: [FnOSItem], fromPoll: Bool) {
        let fp = Self.directoryFingerprint(entries)
        var pathsToRemove = Set<String>()
        var persist = false

        dirLock.lock()
        let old = dirStates[containerID]
        if var existing = old, existing.fingerprint == fp {
            if !fromPoll {
                existing.lastBrowsedAt = Date()
                if !existing.tracked { existing.tracked = true; persist = true }
            }
            dirStates[containerID] = existing
            dirLock.unlock()
            feedWorkingSet(items)
            if persist { saveTrackedDirectoryRecords() }
            return
        }
        let anchor = nextDirAnchorLocked()
        let idToPath = Dictionary(items.map { ($0.identifier.rawValue, $0.remotePath ?? "") }, uniquingKeysWith: { a, _ in a })
        let tracked = fromPoll ? (old?.tracked ?? (containerID == .rootContainer)) : true
        let lastBrowsed = fromPoll ? (old?.lastBrowsedAt ?? .distantPast) : Date()
        dirStates[containerID] = DirSyncState(
            fingerprint: fp, anchor: anchor, idToPath: idToPath,
            lastBrowsedAt: lastBrowsed, tracked: tracked)
        if !fromPoll && old?.tracked != true { persist = true }
        let newIDs = Set(idToPath.keys)
        if let old {
            for (id, path) in old.idToPath where !newIDs.contains(id) {
                pathsToRemove.insert(path)
            }
        }
        dirLock.unlock()

        var wsRemovedKeys = Set<String>()
        wsLock.lock()
        for (key, item) in wsStore
        where !newIDs.contains(key) && (item.parentItemIdentifier == containerID || (item.remotePath.map { pathsToRemove.contains($0) } ?? false)) {
            wsRemovedKeys.insert(key)
        }
        wsLock.unlock()
        for path in pathsToRemove {
            itemPathMap.forget(path: path)
            remove(path: path)
        }
        applyWorkingSetChanges(removingKeys: wsRemovedKeys, upserting: items)
        if persist { saveTrackedDirectoryRecords() }
    }

    func directorySyncAnchor(for containerID: NSFileProviderItemIdentifier) -> NSFileProviderSyncAnchor {
        dirLock.lock()
        defer { dirLock.unlock() }
        if let s = dirStates[containerID], !s.fingerprint.isEmpty {
            return NSFileProviderSyncAnchor(rawValue: Data(s.anchor.utf8))
        }
        // 无本进程真实快照时返回一次性占位锚点且不登记为当前锚点：
        // 迫使随后的 enumerateChanges 报 syncAnchorExpired 走全量 enumerateItems，
        // 否则空快照被误判“无变化”，目录既不刷新也不进入追踪。
        return NSFileProviderSyncAnchor(rawValue: Data("init-\(UUID().uuidString)".utf8))
    }

    func isDirectoryAnchorCurrent(_ containerID: NSFileProviderItemIdentifier,
                                  anchor: NSFileProviderSyncAnchor) -> Bool {
        dirLock.lock()
        defer { dirLock.unlock() }
        guard let s = dirStates[containerID], !s.fingerprint.isEmpty else { return false }
        return s.anchor == String(data: anchor.rawValue, encoding: .utf8)
    }

    // MARK: - 工作集（Spotlight / 最近的文件 / 目录 UI 增量传播数据源）

    private var wsLock: NSLock { sync.wsLock }
    private var wsStore: [String: FnOSItem] {
        get { sync.wsStore }
        set { sync.wsStore = newValue }
    }
    private var wsVersion: UInt64 {
        get { sync.wsVersion }
        set { sync.wsVersion = newValue }
    }
    private var wsDeltas: [(version: UInt64, upserted: Set<String>, deleted: Set<String>)] {
        get { sync.wsDeltas }
        set { sync.wsDeltas = newValue }
    }
    private var warmUpDone: Bool {
        get { sync.warmUpDone }
        set { sync.warmUpDone = newValue }
    }
    private var thumbQualityLock: NSLock { sync.thumbQualityLock }
    private var thumbPreferredQuality: String? {
        get { sync.thumbPreferredQuality }
        set { sync.thumbPreferredQuality = newValue }
    }

    private func wsAnchorData(_ v: UInt64) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(rawValue: Data("ws-\(v)".utf8))
    }

    func workingSetAnchor() -> NSFileProviderSyncAnchor {
        wsLock.lock(); defer { wsLock.unlock() }
        return wsAnchorData(wsVersion)
    }

    func workingSetItems() -> [FnOSItem] {
        wsLock.lock(); defer { wsLock.unlock() }
        return Array(wsStore.values)
    }

    /// 将枚举结果纳入工作集；内容无变化时不推进锚点
    func feedWorkingSet(_ items: [FnOSItem]) {
        applyWorkingSetChanges(removingKeys: [], upserting: items)
    }

    private func applyWorkingSetChanges(removingKeys keysToRemove: Set<String>, upserting items: [FnOSItem]) {
        var changed = false
        wsLock.lock()
        var deleted = Set<String>()
        for key in keysToRemove where wsStore.removeValue(forKey: key) != nil {
            deleted.insert(key)
            changed = true
        }
        var upserted = Set<String>()
        for i in items {
            let key = i.identifier.rawValue
            // 移入废纸篓后 mtime/size/name 不变，itemVersion 会相同，但 parent/remotePath 已变；
            // 不比较这两项会让 wsStore 残留旧路径，随后被旧目录快照当删除项 didDeleteItems 从废纸篓抹掉
            if let old = wsStore[key],
               old.itemVersion.contentVersion == i.itemVersion.contentVersion,
               old.itemVersion.metadataVersion == i.itemVersion.metadataVersion,
               old.parentItemIdentifier == i.parentItemIdentifier,
               old.remotePath == i.remotePath {
                continue
            }
            wsStore[key] = i
            deleted.remove(key)
            upserted.insert(key)
            changed = true
        }
        if changed {
            wsVersion &+= 1
            wsDeltas.append((wsVersion, upserted, deleted))
            if wsDeltas.count > 64 { wsDeltas.removeFirst(wsDeltas.count - 64) }
        }
        wsLock.unlock()
        if changed { signalWorkingSet() }
    }

    func workingSetRemove(path: String) {
        wsLock.lock()
        let prefix = "\(path)/"
        let keys = wsStore.filter { _, item in
            guard let p = item.remotePath else { return false }
            return p == path || p.hasPrefix(prefix)
        }.map { $0.key }
        wsLock.unlock()
        applyWorkingSetChanges(removingKeys: Set(keys), upserting: [])
    }

    /// 返回工作集精确增量。增量链断裂（或进程重启）时回退下发当前全量推进锚点收敛，
    /// 绝不抛 syncAnchorExpired——否则 fileproviderd 会陷入 streamReset，卡死目录物化。
    func workingSetChanges(from anchor: NSFileProviderSyncAnchor)
        -> Result<(updates: [FnOSItem], deletions: [NSFileProviderItemIdentifier],
                   newAnchor: NSFileProviderSyncAnchor), Error> {
        wsLock.lock(); defer { wsLock.unlock() }
        let v = String(data: anchor.rawValue, encoding: .utf8)
            .flatMap { $0.hasPrefix("ws-") ? UInt64($0.dropFirst(3)) : nil }
        if let v, v == wsVersion {
            return .success(([], [], wsAnchorData(wsVersion)))
        }
        if let v, v > 0, v < wsVersion {
            let diff = wsVersion - v
            let applicable = wsDeltas.filter { d in d.version > v && d.version <= wsVersion }
                .sorted { $0.version < $1.version }
            if UInt64(applicable.count) == diff,
               applicable.first?.version == v + 1,
               applicable.last?.version == wsVersion {
                var upserts = Set<String>()
                var deletes = Set<String>()
                for d in applicable {
                    for u in d.upserted { deletes.remove(u); upserts.insert(u) }
                    for del in d.deleted { upserts.remove(del); deletes.insert(del) }
                }
                let updates = upserts.compactMap { wsStore[$0] }
                let delIDs = deletes.compactMap { wsStore[$0] == nil ? NSFileProviderItemIdentifier(rawValue: $0) : nil }
                return .success((updates, delIDs, wsAnchorData(wsVersion)))
            }
        }
        return .success((Array(wsStore.values), [], wsAnchorData(wsVersion)))
    }

    /// 扩展启动时对用户目录做两级浅遍历，预填工作集（Spotlight 可见性）
    private func warmUpWorkingSet() {
        wsLock.lock()
        if warmUpDone { wsLock.unlock(); return }
        warmUpDone = true
        wsLock.unlock()
        Task {
            guard let c = try? await ensureClient() else { return }
            var all: [FnOSItem] = []
            do {
                let homes = try await c.list(nil)
                let disambiguated = disambiguateRoot(homes)
                disambiguated.forEach(insert)
                userHomePaths = homes.map { $0.path }
                writeRootMapWithLegacyMirror(Dictionary(disambiguated.map { ($0.path, $0.name) },
                                                                 uniquingKeysWith: { _, new in new }))
                all.append(contentsOf: disambiguated.map { makeItem(entry: $0, parent: .rootContainer) })
                // cache/rootmap 就绪后刷新在途清单，修正启动竞态期间的临时名
                publishInflight()
            } catch { return }
            var pending = all.filter { $0.isDirectory }.map { $0.remotePath! }
            var budget = 3000
            for _ in 0..<2 {
                guard budget > 0 else { break }
                var next: [String] = []
                for p in pending {
                    guard budget > 0 else { break }
                    guard let entries = try? await c.list(p) else { continue }
                    for e in entries {
                        budget -= 1
                        all.append(makeItem(entry: e, parent: itemPathMap.identifier(for: p)))
                        if e.isDirectory { next.append(e.path) }
                        if budget <= 0 { break }
                    }
                }
                pending = next
            }
            wsLock.lock()
            let hadContent = !wsStore.isEmpty
            wsLock.unlock()
            if hadContent {
                feedWorkingSet(all) // 合并浏览中已积累的条目
            } else {
                // 首次填充：直接写入并推进锚点
                wsLock.lock()
                for i in all { wsStore[i.identifier.rawValue] = i }
                wsVersion &+= 1
                wsDeltas.append((wsVersion, Set(all.map { $0.identifier.rawValue }), []))
                if wsDeltas.count > 64 { wsDeltas.removeFirst(wsDeltas.count - 64) }
                wsLock.unlock()
                signalWorkingSet()
            }
        }
    }

    // MARK: - 缩略图
}

/// 串行执行 modifyItem，保证 Finder 连续“移动→改名”等操作按顺序落到 NAS，不交错竞争
private actor ModifyQueue {
    private var tail: Task<Void, Never>?

    func run(_ body: @escaping () async -> Void) async {
        let prev = tail
        let task = Task { () -> Void in
            if let prev { _ = await prev.value }
            await body()
        }
        tail = Task { _ = await task.value }
        await task.value
    }
}

extension FileProviderExtension: NSFileProviderThumbnailing {
    /// NAS /thumb/getIcon 并非每个文件都有所有档位（实测 big/list 常见，small/medium 常 404），
    /// 记住上次成功档位并按序回退，避免每张图都试 4 次请求。


    private func fetchThumbData(_ c: FnOSClient, path: String, requestedLongest: CGFloat) async -> Data? {
        let base: [String]
        let prefOrder = currentSettings.thumbQualityOrder
        if prefOrder == "save" || requestedLongest < 96 {
            base = ["list", "medium", "big"]
        } else if prefOrder == "balanced" {
            base = ["medium", "big", "list"]
        } else {
            base = ["big", "medium", "list"]
        }
        // 记住的成功档位只放到队首优先尝试，后面必须保留完整回退链：
        // 各档位是否生成因文件而异（实测同一批文件 list/small 404 而 big/medium 有），只试单档会造成假缺失。
        thumbQualityLock.lock()
        let preferred = thumbPreferredQuality
        thumbQualityLock.unlock()
        let ordered: [String]
        if let preferred, base.contains(preferred) {
            ordered = [preferred] + base.filter { $0 != preferred }
        } else {
            ordered = base
        }
        var reasons: [String] = []
        for q in ordered {
            do {
                let d = try await c.thumbnail(for: path, quality: q)
                if Self.isImageMagic(d) {
                    thumbQualityLock.lock()
                    thumbPreferredQuality = q
                    thumbQualityLock.unlock()
                    return d
                }
                reasons.append("\(q):非图片(\(d.count)B)")
            } catch {
                reasons.append("\(q):\(error.localizedDescription.prefix(40))")
            }
        }
        Self.log.info("NAS 缩略图各档位均失败 path=\(path, privacy: .public): \(reasons.joined(separator: ", "), privacy: .public)")
        return nil
    }

    func fetchThumbnails(for itemIdentifiers: [NSFileProviderItemIdentifier],
                         requestedSize size: CGSize,
                         perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
                         completionHandler: @escaping (Error?) -> Void) -> Progress {
        Self.log.info("fetchThumbnails \(itemIdentifiers.count, privacy: .public) 项 size=\(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public)")
        let progress = Progress(totalUnitCount: Int64(itemIdentifiers.count))
        Task {
            let longest = max(size.width, size.height)
            do {
                _ = try await ensureClient()
            } catch {
                completionHandler(FnOSErrors.serverUnreachable(error.localizedDescription))
                return
            }
            var okCount = 0
            let total = itemIdentifiers.count
            var idx = 0
            var refreshedSession = false
            while idx < itemIdentifiers.count {
                if progress.isCancelled { break }
                let batch = Array(itemIdentifiers[idx..<min(idx + 6, itemIdentifiers.count)])
                idx += batch.count
                var results = await fetchThumbBatch(batch, requestedLongest: longest)
                if results.allSatisfy({ $0.1 == nil }), !refreshedSession, !progress.isCancelled {
                    refreshedSession = true
                    Self.log.info("整批缩略图失败，强制刷新会话后重试一批")
                    if let c = try? await ensureClient() { try? await c.refreshSession() }
                    results = await fetchThumbBatch(batch, requestedLongest: longest)
                }
                for (id, data) in results {
                    if let data {
                        okCount += 1
                        perThumbnailCompletionHandler(id, data, nil)
                    } else if progress.isCancelled {
                        perThumbnailCompletionHandler(id, nil, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                    } else {
                        // 失败回传错误而非 (nil, nil)：避免系统把临时失败当"服务端无缩略图"写入负缓存
                        perThumbnailCompletionHandler(id, nil, FnOSErrors.serverUnreachable("缩略图暂时获取失败"))
                    }
                    progress.completedUnitCount += 1
                }
            }
            Self.log.info("fetchThumbnails 完成 \(okCount, privacy: .public)/\(total, privacy: .public)")
            completionHandler(nil)
        }
        return progress
    }

    private func fetchThumbBatch(_ batch: [NSFileProviderItemIdentifier], requestedLongest: CGFloat) async -> [(NSFileProviderItemIdentifier, Data?)] {
        await withTaskGroup(of: (NSFileProviderItemIdentifier, Data?).self,
                            returning: [(NSFileProviderItemIdentifier, Data?)].self) { group in
            for id in batch {
                group.addTask {
                    (id, await self.fetchThumbDataForOne(id, requestedLongest: requestedLongest))
                }
            }
            var out: [(NSFileProviderItemIdentifier, Data?)] = []
            for await pair in group { out.append(pair) }
            return out
        }
    }

    private func fetchThumbDataForOne(_ id: NSFileProviderItemIdentifier, requestedLongest: CGFloat) async -> Data? {
        guard let path = remotePath(for: id) else { return nil }
        let ext = (path as NSString).pathExtension.lowercased()
        guard let c = try? await ensureClient() else { return nil }
        if Self.nasThumbExtensions.contains(ext) {
            if let data = await fetchThumbData(c, path: path, requestedLongest: requestedLongest) {
                return data
            }
            // 图片在 NAS 未生成缩略图时，小文件回退本地下载后用 QuickLook 生成
            if Self.imageThumbExtensions.contains(ext) {
                return await generateLocalThumbnail(c, path: path, requestedLongest: requestedLongest)
            }
            return nil
        }
        if Self.localThumbExtensions.contains(ext) {
            return await generateLocalThumbnail(c, path: path, requestedLongest: requestedLongest)
        }
        return nil
    }

    private static let imageThumbExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "bmp", "webp", "heic", "heif", "tiff", "tif",
    ]

    /// NAS /thumb/getIcon 能直接出封面的类型（实测图片 + 视频均有）
    private static let nasThumbExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "bmp", "webp", "heic", "heif", "tiff", "tif",
        "mp4", "mkv", "mov", "avi", "webm", "m4v", "wmv", "flv", "ts",
    ]

    /// NAS 不提供缩略图、需下载后本地生成的文档类型
    private static let localThumbExtensions: Set<String> = [
        "pdf", "doc", "docx", "ppt", "pptx", "xls", "xlsx",
        "pages", "numbers", "key", "rtf", "txt",
    ]

    /// 本地生成缩略图的下载大小上限：超过则放弃（避免为图标拖全量下载）
    private static let localThumbMaxSize: Int64 = 64 * 1024 * 1024

    /// 下载文件到临时目录后用 QuickLook 生成缩略图。仅在 Finder 请求可见条目时触发，
    /// 且系统按 contentVersion 缓存结果，同一文件不会反复生成。
    private func generateLocalThumbnail(_ c: FnOSClient, path: String, requestedLongest: CGFloat) async -> Data? {
        let maxLocalMB = currentSettings.localThumbMaxMB
        guard maxLocalMB > 0 else {
            Self.log.info("本地缩略图跳过（配置已关闭）path=\(path, privacy: .public)")
            return nil
        }
        var isDir = entry(for: path)?.isDirectory ?? false
        var size = entry(for: path)?.size ?? 0
        if entry(for: path) == nil || size <= 0 {
            let parent = (path as NSString).deletingLastPathComponent
            if let listed = try? await c.list(parent),
               let hit = listed.first(where: { $0.path == path || $0.name == (path as NSString).lastPathComponent }) {
                insert(hit)
                isDir = hit.isDirectory
                size = hit.size
            }
        }
        let maxBytes = Int64(maxLocalMB) * 1024 * 1024
        guard !isDir, size > 0, size <= maxBytes else {
            Self.log.info("本地缩略图跳过 \(path, privacy: .public): isDir=\(isDir, privacy: .public) size=\(size, privacy: .public)")
            return nil
        }
        do {
            let tmpDir = try NSFileProviderManager(for: domain)!.temporaryDirectoryURL()
            let ext = (path as NSString).pathExtension
            let extLower = ext.lowercased()
            let tmpURL = tmpDir.appendingPathComponent(UUID().uuidString + (ext.isEmpty ? "" : ".\(ext)"))
            defer { try? FileManager.default.removeItem(at: tmpURL) }
            Self.log.info("本地缩略图开始下载生成 \(path, privacy: .public) size=\(size, privacy: .public)")
            try await c.download(to: tmpURL, remotePath: path, expectedSize: size)

            if Self.imageThumbExtensions.contains(extLower) {
                if let jpg = Self.renderImageJPEG(tmpURL: tmpURL, maxPixel: min(max(requestedLongest, 512), 2048)),
                   jpg.count > 100 {
                    return jpg
                }
                let head = (try? Data(contentsOf: tmpURL))?.prefix(16).map { String(format: "%02x", $0) }.joined() ?? "nil"
                Self.log.info("图片直接解码转 JPEG 失败，尝试 QL path=\(path, privacy: .public) head16=\(head, privacy: .public)")
            }

            let side = min(max(requestedLongest, 256), 2048)
            let req = QLThumbnailGenerator.Request(fileAt: tmpURL,
                                                   size: CGSize(width: side, height: side),
                                                   scale: 1,
                                                   representationTypes: [.thumbnail])
            let outURL = tmpDir.appendingPathComponent(UUID().uuidString + ".jpg")
            defer { try? FileManager.default.removeItem(at: outURL) }
            try await QLThumbnailGenerator.shared.saveBestRepresentation(for: req, to: outURL, contentType: UTType.jpeg.identifier)
            let data = try Data(contentsOf: outURL)
            if data.count <= 100 {
                Self.log.info("本地缩略图产物过小 \(path, privacy: .public) bytes=\(data.count, privacy: .public)")
                return nil
            }
            return data
        } catch {
            Self.log.info("本地缩略图生成失败 \(path, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    static func renderImageJPEG(tmpURL: URL, maxPixel: CGFloat) -> Data? {
        guard let image = NSImage(contentsOf: tmpURL),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cg.width > 0, cg.height > 0 else { return nil }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let s = min(1, maxPixel / max(w, h))
        let tw = max(1, Int((w * s).rounded())), th = max(1, Int((h * s).rounded()))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: tw, pixelsHigh: th,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: tw, height: th),
                   from: NSRect(x: 0, y: 0, width: w, height: h), operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }

    private static func isImageMagic(_ d: Data) -> Bool {
        guard d.count >= 12 else { return false }
        let b = [UInt8](d.prefix(12))
        if b[0] == 0x89 && b[1] == 0x50 { return true }                    // PNG
        if b[0] == 0xFF && b[1] == 0xD8 { return true }                    // JPEG
        if b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 { return true }    // GIF
        if b[0] == 0x42 && b[1] == 0x4D { return true }                    // BMP
        if b[0] == 0x49 && b[1] == 0x49 && b[2] == 0x2A { return true }    // TIFF (LE)
        if b[0] == 0x4D && b[1] == 0x4D && b[3] == 0x2A { return true }    // TIFF (BE)
        if b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50 { return true } // WebP
        return false
    }
}

// MARK: - 按需分片拉取（流式打开大文件，mp4 无需完整下载）

extension FileProviderExtension: NSFileProviderPartialContentFetching {
    func fetchPartialContents(for itemIdentifier: NSFileProviderItemIdentifier,
                              version requestedVersion: NSFileProviderItemVersion,
                              request: NSFileProviderRequest,
                              minimalRange requestedRange: NSRange,
                              aligningTo alignment: Int,
                              options: NSFileProviderFetchContentsOptions,
                              completionHandler: @escaping (URL?, NSFileProviderItem?, NSRange, NSFileProviderMaterializationFlags, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let inflightId = UUID()
        let remotePath = remotePath(for: itemIdentifier)
        let task = Task {
            defer { unregisterDownload(for: itemIdentifier, id: inflightId) }
            do {
                guard let path = remotePath else {
                    throw FnOSErrors.noSuchItem()
                }
                var item = try cachedItem(for: itemIdentifier)
                // placeholder（cache 未命中兜底：size=0 + epoch）绝不能回传系统，
                // 否则元数据被钉死为 1970/0 字节；请求区间超过缓存大小时也说明尺寸可能过期，先查 NAS 修正
                if let it = item as? FnOSItem, !it.isDirectory {
                    let start0 = Int64(requestedRange.location)
                    let len0 = max(Int64(requestedRange.length), 1)
                    let placeholder = it.byteSize == 0 && it.modified.timeIntervalSince1970 == 0
                    var pastEnd = false
                    if it.byteSize > 0 && start0 + len0 > it.byteSize {
                        pastEnd = cacheLock.withLock {
                            let lastCheck = sizeHealCheckedAt[path] ?? .distantPast
                            guard Date().timeIntervalSince(lastCheck) > TimeInterval(currentSettings.healCooldownSec) else { return false }
                            sizeHealCheckedAt[path] = Date()
                            return true
                        }
                    }
                    if placeholder || pastEnd {
                        let c0 = try await ensureClient()
                        if let fixed = await healStaleSize(item: it, path: path, client: c0) {
                            item = fixed
                        }
                    }
                }
                if options.contains(.strictVersioning),
                   let remote = item.itemVersion,
                   requestedVersion.contentVersion != remote.contentVersion {
                    if #available(macOS 13.0, *) { throw NSFileProviderError(.versionNoLongerAvailable) }
                    // 旧系统无 versionNoLongerAvailable：降级为直接提供当前数据
                }
                let align = Int64(max(alignment, 1))
                let start = Int64(requestedRange.location)
                let minLen = max(Int64(requestedRange.length), 1)
                let alignedStart = start - (start % align)
                let ps = currentSettings
                var end = start + max(minLen, Int64(max(1, ps.partialMinMB)) * 1024 * 1024)
                let fileSize = (item as? FnOSItem)?.byteSize ?? 0
                if fileSize > 0 {
                    end = min(end, fileSize)
                    // 不覆盖到文件尾时，末端必须向下对齐到 alignment 倍数，
                    // 否则系统判定非法返回并无限重试同一区间（moov 读取失败）
                    if end < fileSize {
                        end = max((end / align) * align, alignedStart + align)
                    }
                } else {
                    end = ((end + align - 1) / align) * align
                }
                // 单次最多 64MB，除非系统要求的区间本身更大
                end = min(end, max(alignedStart + Int64(max(16, ps.partialMaxMB)) * 1024 * 1024, start + minLen))
                if end < fileSize { end = max((end / align) * align, alignedStart + align) }
                let fetchLen = end - alignedStart
                guard fetchLen > 0, start < max(fileSize, 1) else {
                    // 区间越界（元数据异常）：按瞬态错误让系统重试
                    throw FnOSErrors.serverUnreachable("请求区间超出文件大小")
                }
                progress.totalUnitCount = fetchLen
                let c = try await ensureClient()
                // 系统按整文件拉取（offset=0 且覆盖全部字节）时先核对 NAS 真实大小：
                // 元数据被错误页污染（钉死 736 字节）在此拦截，防止存入截断/垃圾内容
                if alignedStart == 0, fetchLen >= fileSize, fileSize > 0,
                   let it = item as? FnOSItem,
                   let fixed = await healStaleSize(item: it, path: path, client: c) {
                    completionHandler(nil, fixed, NSRange(location: 0, length: 0), [],
                                      FnOSErrors.serverUnreachable("元数据过期，已修正等待重拉"))
                    return
                }
                Self.log.info("分片拉取 \(path, privacy: .public) offset=\(alignedStart, privacy: .public) len=\(fetchLen, privacy: .public)")
                let data = try await c.downloadRange(remotePath: path, start: alignedStart, maxLength: fetchLen)
                if Task.isCancelled { throw CancellationError() }
                let tmpDir = try NSFileProviderManager(for: domain)!.temporaryDirectoryURL()
                let tmpURL = tmpDir.appendingPathComponent(UUID().uuidString)
                FileManager.default.createFile(atPath: tmpURL.path, contents: nil)
                let fh = try FileHandle(forWritingTo: tmpURL)
                try fh.seek(toOffset: UInt64(alignedStart))
                try fh.write(contentsOf: data)
                try fh.close()
                progress.completedUnitCount = fetchLen
                completionHandler(tmpURL, item,
                                  NSRange(location: Int(alignedStart), length: data.count),
                                  [], nil)
            } catch {
                // 取消类错误翻译成 NSUserCancelledError，避免系统弹"无法与帮助程序通信"
                if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                    completionHandler(nil, nil, NSRange(location: 0, length: 0), [],
                                      NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                    return
                }
                // 拉取失败若是元数据污染所致，自愈并回传修正条目
                var healed: NSFileProviderItem?
                if let e = error as? FnOSError, case .badResponse(let msg) = e,
                   msg.contains("大小不符") || msg.contains("错误页"),
                   let p = self.remotePath(for: itemIdentifier),
                   let c = try? await ensureClient(),
                   let it = try? cachedItem(for: itemIdentifier) as? FnOSItem {
                    healed = await healStaleSize(item: it, path: p, client: c)
                }
                completionHandler(nil, healed, NSRange(location: 0, length: 0), [], FnOSErrors.map(error))
            }
        }
        progress.cancellationHandler = { task.cancel() }
        inFlightLock.lock(); inFlightDownloads[itemIdentifier] = InFlightDownload(id: inflightId, task: task, progress: progress, path: remotePath); inFlightLock.unlock()
        publishInflight()
        return progress
    }
}

@objc(RFCacheActionsProtocol)
protocol RFCacheActionsProtocol {
    func performCacheAction(_ action: String, reply: @escaping (Bool, String?) -> Void)
    func queryPinned(_ reply: @escaping (Bool) -> Void)
}

extension FileProviderExtension {
    func isPinnedForCacheService(_ itemIdentifier: NSFileProviderItemIdentifier) -> Bool {
        pinStore.isPinned(itemIdentifier)
    }
}

private final class CacheActionsServiceSource: NSObject, NSFileProviderServiceSource {
    let serviceName = NSFileProviderServiceName(rawValue: "com.guobin.fileprovider.cache-actions")
    private let handler: CacheActionsXPCHandler

    init(itemIdentifier: NSFileProviderItemIdentifier, provider: FileProviderExtension) {
        self.handler = CacheActionsXPCHandler(itemIdentifier: itemIdentifier, provider: provider)
        super.init()
    }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint {
        handler.listener.endpoint
    }
}

private final class CacheActionsXPCHandler: NSObject, RFCacheActionsProtocol, NSXPCListenerDelegate {
    let listener: NSXPCListener
    private let itemIdentifier: NSFileProviderItemIdentifier
    private weak var provider: FileProviderExtension?

    init(itemIdentifier: NSFileProviderItemIdentifier, provider: FileProviderExtension) {
        self.itemIdentifier = itemIdentifier
        self.provider = provider
        self.listener = NSXPCListener.anonymous()
        super.init()
        listener.delegate = self
        listener.resume()
    }

    func performCacheAction(_ action: String, reply: @escaping (Bool, String?) -> Void) {
        guard let provider else {
            reply(false, "File Provider 扩展已停止")
            return
        }
        let actionID: NSFileProviderExtensionActionIdentifier
        switch action {
        case "pin": actionID = NSFileProviderExtensionActionIdentifier(rawValue: "com.guobin.fnnas.action.pinItem")
        case "unpin": actionID = NSFileProviderExtensionActionIdentifier(rawValue: "com.guobin.fnnas.action.unpinItem")
        case "evict": actionID = NSFileProviderExtensionActionIdentifier(rawValue: "com.guobin.fnnas.action.evictCache")
        default:
            reply(false, "不支持的操作: \(action)")
            return
        }
        _ = provider.performAction(identifier: actionID, onItemsWithIdentifiers: [itemIdentifier]) { error in
            reply(error == nil, error?.localizedDescription)
        }
    }

    func queryPinned(_ reply: @escaping (Bool) -> Void) {
        reply(provider?.isPinnedForCacheService(itemIdentifier) ?? false)
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(with: RFCacheActionsProtocol.self)
        newConnection.exportedObject = self
        newConnection.resume()
        return true
    }
}
