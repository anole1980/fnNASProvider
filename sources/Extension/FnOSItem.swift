import Foundation
import FileProvider
import UniformTypeIdentifiers

/// identifier 编码：base64url(远端路径)；根容器为系统 rootContainer
enum ItemID {
    static func encode(_ path: String) -> NSFileProviderItemIdentifier {
        let d = Data(path.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return NSFileProviderItemIdentifier(rawValue: "f" + d)
    }

    static func decode(_ id: NSFileProviderItemIdentifier) -> String? {
        guard id != .rootContainer else { return nil }
        var raw = id.rawValue
        guard raw.hasPrefix("f") else { return nil }
        raw.removeFirst()
        var b64 = raw
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let d = Data(base64Encoded: b64) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func parentPath(of path: String) -> String? {
        guard path.contains("/") else { return nil }
        return (path as NSString).deletingLastPathComponent
    }
}

final class FnOSItem: NSObject, NSFileProviderItem {
    let identifier: NSFileProviderItemIdentifier
    let remotePath: String?
    let name: String
    let parentID: NSFileProviderItemIdentifier
    let isDirectory: Bool
    let byteSize: Int64
    let modified: Date
    var pinStore: PinStore?

    init(identifier: NSFileProviderItemIdentifier, remotePath: String?, name: String,
         parentID: NSFileProviderItemIdentifier, isDirectory: Bool, size: Int64, mtime: Date,
         pinStore: PinStore? = nil) {
        self.identifier = identifier
        self.remotePath = remotePath
        self.name = name
        self.parentID = parentID
        self.isDirectory = isDirectory
        self.byteSize = size
        self.modified = mtime
        self.pinStore = pinStore
    }

    convenience init(entry: FnOSEntry, identifier: NSFileProviderItemIdentifier, parent: NSFileProviderItemIdentifier,
                     pinStore: PinStore? = nil) {
        self.init(identifier: identifier, remotePath: entry.path,
                  name: entry.name, parentID: parent,
                  isDirectory: entry.isDirectory, size: entry.size, mtime: entry.mtime, pinStore: pinStore)
    }

    /// 缓存未命中时的兜底信息（由调用方提供稳定 identifier 与 parentID）
    static func placeholder(path: String, identifier: NSFileProviderItemIdentifier, parentID: NSFileProviderItemIdentifier,
                            pinStore: PinStore? = nil) -> FnOSItem {
        FnOSItem(identifier: identifier, remotePath: path, name: (path as NSString).lastPathComponent,
                 parentID: parentID, isDirectory: false, size: 0, mtime: Date(timeIntervalSince1970: 0), pinStore: pinStore)
    }

    // MARK: NSFileProviderItem
    var itemIdentifier: NSFileProviderItemIdentifier { identifier }
    var parentItemIdentifier: NSFileProviderItemIdentifier { parentID }
    var filename: String { name }
    var isFolder: Bool { isDirectory }
    var isDocument: Bool { !isDirectory }
    var documentSize: NSNumber? { isDirectory ? nil : NSNumber(value: byteSize) }
    var contentModificationDate: Date? { modified }
    var creationDate: Date? { modified }
    // 不实现 isDownloaded / isMostRecentVersionDownloaded / capabilities：
    // 由系统追踪真实物化状态。实测任何覆写都会破坏缩略图管线：
    // false → 系统认为已物化文件也不在本地，图标/缩略图全部失效；
    // true  → 系统对 dataless 文件尝试本地生成图标失败，且投机预取器批量下载风暴。
    // （官方示例代码同样不实现这三个属性）
    var contentType: UTType {
        if isDirectory { return UTType.folder }
        let ext = (name as NSString).pathExtension
        return UTType(filenameExtension: ext) ?? UTType.data
    }
    // 系统按 contentVersion 缓存缩略图；远端未变时版本不变，会复用坏时期的负缓存。
    // 需要强制刷新缩略图时递增代际号。
    private static let thumbGen = "g5"
    // capabilities 需要随元数据重新导入才会生效，换元数据代际号强制系统刷新
    private static let metaGen = "m4"
    var itemVersion: NSFileProviderItemVersion {
        // 固定状态只进 metadataVersion，不进 contentVersion，避免缩略图缓存失效
        NSFileProviderItemVersion(
            contentVersion: Data("\(Self.thumbGen)-\(Int(modified.timeIntervalSince1970))-\(byteSize)".utf8),
            metadataVersion: Data("\(Self.metaGen)-\(Int(modified.timeIntervalSince1970))-\(byteSize)-\(name)-pin\(isPinnedByUser ? 1 : 0)".utf8))
    }

    var isPinnedByUser: Bool { pinStore?.isPinned(identifier) ?? false }

    var userInfo: [AnyHashable: Any]? {
        if identifier == .rootContainer || identifier == .trashContainer
            || identifier == .workingSet || parentID == .trashContainer {
            return ["pinned": false, "pinnable": false]
        }
        return ["pinned": isPinnedByUser, "pinnable": true]
    }

    // 系统据此阻止低磁盘空间驱逐；固定后由 fileproviderd 自动调度下载与后续更新
    var contentPolicy: NSFileProviderContentPolicy {
        isPinnedByUser ? .downloadEagerlyAndKeepDownloaded : .inherited
    }
    var isUploaded: Bool { true }
    var isShared: Bool { false }

    // 不实现 capabilities 时系统默认只给 read/write/trash，Finder 会隐藏
    // 删除/重命名/移动菜单（fileproviderctl evaluate 显示 rw----t----- 缺 d/p 位）。
    // 此前"显式 capabilities 导致缩略图失效"的结论系误判（真因是 medium 档 404 与 token 过期）。
    var capabilities: NSFileProviderItemCapabilities {
        // 仅根/废纸篓容器本身限制；注意根目录下的普通文件 parent 也是
        // rootContainer，必须给完整能力，否则 Finder 隐藏其删除菜单
        if identifier == .rootContainer || identifier == .trashContainer {
            return [.allowsReading, .allowsWriting]
        }
        return [.allowsReading, .allowsWriting, .allowsReparenting,
                .allowsRenaming, .allowsTrashing, .allowsDeleting]
    }
}

/// 稳定 itemIdentifier ↔ 远端路径映射。
/// itemIdentifier 对 fileproviderd 是永久身份，不能用会随改名/移动变化的远端路径充当；
/// 映射持久化到扩展容器，扩展进程被回收重启后仍可解析既有 identifier。
final class ItemPathMap {
    private let lock = NSLock()
    private var idToPath: [String: String] = [:]
    private var pathToID: [String: String] = [:]
    private var saveWork: DispatchWorkItem?
    private let fileURL: URL
    let pinStore: PinStore

    init(fileURL: URL) {
        self.fileURL = fileURL
        self.pinStore = PinStore(fileURL: fileURL.deletingLastPathComponent().appendingPathComponent("pinned-items.json"))
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: fileURL),
           let dict = try? JSONDecoder().decode([String: String].self, from: data) {
            idToPath = dict
            for (id, p) in dict { pathToID[p] = id }
        }
    }

    func identifier(for path: String) -> NSFileProviderItemIdentifier {
        lock.lock()
        if let existing = pathToID[path] {
            lock.unlock()
            return NSFileProviderItemIdentifier(rawValue: existing)
        }
        let raw = "i-" + UUID().uuidString
        pathToID[path] = raw
        idToPath[raw] = path
        lock.unlock()
        scheduleSave()
        return NSFileProviderItemIdentifier(rawValue: raw)
    }

    func path(for identifier: NSFileProviderItemIdentifier) -> String? {
        lock.lock()
        let p = idToPath[identifier.rawValue]
        lock.unlock()
        if let p { return p }
        // 兼容早期 base64(路径) 编码的 identifier（前缀 f）
        return ItemID.decode(identifier)
    }

    /// 改名/移动（含目录下全部已知后代）批量重写路径映射，返回受影响的 identifier 与新路径
    @discardableResult
    func repath(from oldPath: String, to newPath: String) -> [NSFileProviderItemIdentifier] {
        guard oldPath != newPath else { return [] }
        lock.lock()
        let prefix = oldPath + "/"
        var ids: [NSFileProviderItemIdentifier] = []
        for (id, oldP) in idToPath where oldP == oldPath || oldP.hasPrefix(prefix) {
            let newP = newPath + oldP.dropFirst(oldPath.count)
            idToPath[id] = newP
            if pathToID[oldP] == id { pathToID.removeValue(forKey: oldP) }
            pathToID[newP] = id
            ids.append(NSFileProviderItemIdentifier(rawValue: id))
        }
        lock.unlock()
        saveNow()
        return ids
    }

    func forget(path: String) {
        lock.lock()
        let prefix = path + "/"
        for (id, p) in idToPath where p == path || p.hasPrefix(prefix) {
            idToPath.removeValue(forKey: id)
            if pathToID[p] != nil { pathToID.removeValue(forKey: p) }
        }
        lock.unlock()
        saveNow()
    }

    private func scheduleSave() {
        lock.lock()
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = work
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func saveNow() {
        lock.lock()
        let snapshot = idToPath
        lock.unlock()
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

/// 按账号持久化「固定到本地」的 itemIdentifier 集合
final class PinStore {
    private let lock = NSLock()
    private var pinnedIDs: Set<String>
    private let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let list = try? JSONDecoder().decode([String].self, from: data) {
            self.pinnedIDs = Set(list)
        } else {
            self.pinnedIDs = []
        }
    }

    func isPinned(_ identifier: NSFileProviderItemIdentifier) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pinnedIDs.contains(identifier.rawValue)
    }

    func setPinned(_ pinned: Bool, for identifiers: [NSFileProviderItemIdentifier]) {
        lock.lock()
        defer { lock.unlock() }
        for id in identifiers {
            if pinned {
                pinnedIDs.insert(id.rawValue)
            } else {
                pinnedIDs.remove(id.rawValue)
            }
        }
        guard let data = try? JSONEncoder().encode(pinnedIDs.sorted()) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
