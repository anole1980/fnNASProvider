import Foundation

/// 宿主与扩展共享的可配置项（对应 openspec/changes/rich-provider-settings）。
/// 全部字段提供与原先硬编码一致的默认值，旧 config.json 无 settings 键时解码为默认配置。
struct ProviderSettings: Codable, Equatable {
    var requestTimeoutSec: Int = 60
    var partialMinMB: Int = 2
    var partialMaxMB: Int = 64
    var partialTimeoutSec: Int = 30
    var uploadChunkMB: Int = 10
    var healThresholdKB: Int = 1
    var healCooldownSec: Int = 60
    var localThumbMaxMB: Int = 64
    var thumbDirCacheTTLMin: Int = 10
    var thumbQualityOrder: String = "clear"
    var moveToTrash: Bool = true
    var disambiguateEnabled: Bool = true
    var dlConcurrency: Int = 4
    var dlChunkMB: Int = 8
    var inPlacePlayback: Bool = true
    var playerOrder: String = "auto"
    var idleExitMinutes: Int = 5
    var spotlightNoMat: Bool = true
    var dirRefreshSec: Int = 60
    var manualRefreshCooldownSec: Int = 3

    static var defaults: ProviderSettings {
        var s = ProviderSettings()
        if Bundle.main.bundleIdentifier?.hasPrefix("com.guobin.quarkpan") == true {
            s.uploadChunkMB = 8
        }
        return s
    }

    private enum CodingKeys: String, CodingKey {
        case requestTimeoutSec, partialMinMB, partialMaxMB, partialTimeoutSec
        case uploadChunkMB, healThresholdKB, healCooldownSec, localThumbMaxMB
        case thumbDirCacheTTLMin, thumbQualityOrder, moveToTrash, disambiguateEnabled
        case dlConcurrency, dlChunkMB, inPlacePlayback, playerOrder
        case idleExitMinutes, spotlightNoMat, dirRefreshSec, manualRefreshCooldownSec
    }

    init() {}

    init(from decoder: Decoder) throws {
        let d = ProviderSettings.defaults
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        requestTimeoutSec = try c.decodeIfPresent(Int.self, forKey: .requestTimeoutSec) ?? d.requestTimeoutSec
        partialMinMB = try c.decodeIfPresent(Int.self, forKey: .partialMinMB) ?? d.partialMinMB
        partialMaxMB = try c.decodeIfPresent(Int.self, forKey: .partialMaxMB) ?? d.partialMaxMB
        partialTimeoutSec = try c.decodeIfPresent(Int.self, forKey: .partialTimeoutSec) ?? d.partialTimeoutSec
        uploadChunkMB = try c.decodeIfPresent(Int.self, forKey: .uploadChunkMB) ?? d.uploadChunkMB
        healThresholdKB = try c.decodeIfPresent(Int.self, forKey: .healThresholdKB) ?? d.healThresholdKB
        healCooldownSec = try c.decodeIfPresent(Int.self, forKey: .healCooldownSec) ?? d.healCooldownSec
        localThumbMaxMB = try c.decodeIfPresent(Int.self, forKey: .localThumbMaxMB) ?? d.localThumbMaxMB
        thumbDirCacheTTLMin = try c.decodeIfPresent(Int.self, forKey: .thumbDirCacheTTLMin) ?? d.thumbDirCacheTTLMin
        thumbQualityOrder = try c.decodeIfPresent(String.self, forKey: .thumbQualityOrder) ?? d.thumbQualityOrder
        moveToTrash = try c.decodeIfPresent(Bool.self, forKey: .moveToTrash) ?? d.moveToTrash
        disambiguateEnabled = try c.decodeIfPresent(Bool.self, forKey: .disambiguateEnabled) ?? d.disambiguateEnabled
        dlConcurrency = min(8, max(1, try c.decodeIfPresent(Int.self, forKey: .dlConcurrency) ?? d.dlConcurrency))
        dlChunkMB = try c.decodeIfPresent(Int.self, forKey: .dlChunkMB) ?? d.dlChunkMB
        inPlacePlayback = try c.decodeIfPresent(Bool.self, forKey: .inPlacePlayback) ?? d.inPlacePlayback
        playerOrder = try c.decodeIfPresent(String.self, forKey: .playerOrder) ?? d.playerOrder
        idleExitMinutes = try c.decodeIfPresent(Int.self, forKey: .idleExitMinutes) ?? d.idleExitMinutes
        spotlightNoMat = try c.decodeIfPresent(Bool.self, forKey: .spotlightNoMat) ?? d.spotlightNoMat
        let rawDirRefresh = try c.decodeIfPresent(Int.self, forKey: .dirRefreshSec) ?? d.dirRefreshSec
        dirRefreshSec = rawDirRefresh > 0 ? max(10, rawDirRefresh) : 0
        manualRefreshCooldownSec = max(0, try c.decodeIfPresent(Int.self, forKey: .manualRefreshCooldownSec) ?? d.manualRefreshCooldownSec)
    }
}

/// 全局设置（所有账号共享；存 appSupportDir/global-settings.json）
struct GlobalSettings: Codable, Equatable {
    var playerOrder: String = "auto"
    var spotlightNoMat: Bool = true
    var idleExitMinutes: Int = 5

    init(playerOrder: String = "auto", spotlightNoMat: Bool = true, idleExitMinutes: Int = 5) {
        self.playerOrder = playerOrder
        self.spotlightNoMat = spotlightNoMat
        self.idleExitMinutes = idleExitMinutes
    }

    private enum CodingKeys: String, CodingKey { case playerOrder, spotlightNoMat, idleExitMinutes }

    init(from decoder: Decoder) throws {
        let d = GlobalSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        playerOrder = try c.decodeIfPresent(String.self, forKey: .playerOrder) ?? d.playerOrder
        spotlightNoMat = try c.decodeIfPresent(Bool.self, forKey: .spotlightNoMat) ?? d.spotlightNoMat
        idleExitMinutes = try c.decodeIfPresent(Int.self, forKey: .idleExitMinutes) ?? d.idleExitMinutes
    }
}

enum GlobalSettingsStore {
    private static let lock = NSLock()
    private static var cached: GlobalSettings?
    private static var cachedAt: Date = .distantPast

    static var filePath: String { SharedConfig.appSupportDir + "/global-settings.json" }

    static var current: GlobalSettings {
        lock.lock()
        defer { lock.unlock() }
        if let c = cached, Date().timeIntervalSince(cachedAt) < 2 { return c }
        let g: GlobalSettings
        if let data = FileManager.default.contents(atPath: filePath),
           let decoded = try? JSONDecoder().decode(GlobalSettings.self, from: data) {
            g = decoded
        } else {
            g = GlobalSettings()
        }
        cached = g
        cachedAt = Date()
        return g
    }

    static func save(_ value: GlobalSettings) {
        try? FileManager.default.createDirectory(atPath: SharedConfig.appSupportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(value) {
            try? data.write(to: URL(fileURLWithPath: filePath), options: .atomic)
        }
        lock.lock()
        cached = value
        cachedAt = Date()
        lock.unlock()
    }

    static func update(_ body: (inout GlobalSettings) -> Void) {
        var g = current
        body(&g)
        save(g)
    }
}

extension ProviderSettings {
    static func effective(_ accountSettings: ProviderSettings?,
                          global: GlobalSettings = GlobalSettingsStore.current) -> ProviderSettings {
        var s = accountSettings ?? .defaults
        s.playerOrder = global.playerOrder
        s.spotlightNoMat = global.spotlightNoMat
        s.idleExitMinutes = global.idleExitMinutes
        return s
    }
}

/// 扩展侧热读取入口（按账号 2 秒内存缓存，避免跨账号串配置）。
enum ProviderSettingsStore {
    private static let lock = NSLock()
    private static var accountCache: [String: (value: ProviderSettings, at: Date)] = [:]
    private static var cachedCurrent: (value: ProviderSettings, at: Date)?

    static func settings(forAccountID id: String) -> ProviderSettings {
        lock.lock()
        if let hit = accountCache[id], Date().timeIntervalSince(hit.at) < 2 {
            lock.unlock()
            return hit.value
        }
        lock.unlock()
        let raw = SharedConfig.load(accountID: id)?.settings
            ?? (id == "default" ? SharedConfig.load()?.settings : nil)
        let s = ProviderSettings.effective(raw)
        lock.lock()
        accountCache[id] = (s, Date())
        lock.unlock()
        return s
    }

    static var current: ProviderSettings {
        lock.lock()
        if let c = cachedCurrent, Date().timeIntervalSince(c.at) < 2 {
            lock.unlock()
            return c.value
        }
        lock.unlock()
        let accounts = AccountStore.loadAccounts()
        let firstID = accounts.first?.id
        let raw: ProviderSettings?
        if let firstID {
            raw = SharedConfig.load(accountID: firstID)?.settings ?? (firstID == "default" ? SharedConfig.load()?.settings : nil)
        } else {
            raw = SharedConfig.load()?.settings
        }
        let s = ProviderSettings.effective(raw)
        lock.lock()
        cachedCurrent = (s, Date())
        lock.unlock()
        return s
    }

    static func invalidate() {
        lock.lock()
        accountCache.removeAll()
        cachedCurrent = nil
        lock.unlock()
    }
}

extension ProviderSettings {
    static var current: ProviderSettings { ProviderSettingsStore.current }
}
