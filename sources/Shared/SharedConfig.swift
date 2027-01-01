import Foundation

struct ChannelStatus: Codable {
    var kind: String
    var channel: String
    var endpoint: String
    var updatedAt: TimeInterval
}

/// 宿主 App 与扩展共享的配置存取。
/// 扩展（沙箱）NSHomeDirectory() 即自己的容器 Data 目录；
/// 宿主（非沙箱）直接读写扩展容器内的固定路径。
enum SharedConfig {
    static let appexBundleID = "com.guobin.fnnas.fileprovider"

    static var appSupportDir: String {
        if Bundle.main.bundleIdentifier == appexBundleID {
            return NSHomeDirectory() + "/Library/Application Support/FnNASProvider"
        }
        return NSHomeDirectory() + "/Library/Containers/\(appexBundleID)/Data/Library/Application Support/FnNASProvider"
    }

    static var filePath: String { appSupportDir + "/config.json" }

    static func accountDir(_ accountID: String) -> String {
        appSupportDir + "/accounts/" + accountID
    }

    static func configPath(accountID: String) -> String {
        accountDir(accountID) + "/config.json"
    }

    static func channelStatusPath(accountID: String) -> String {
        accountDir(accountID) + "/channel-status.json"
    }

    static func saveChannelStatus(accountID: String, status: ChannelStatus) {
        let dir = accountDir(accountID)
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(status) else { return }
        try? data.write(to: URL(fileURLWithPath: channelStatusPath(accountID: accountID)), options: .atomic)
    }

    static func loadChannelStatus(accountID: String) -> ChannelStatus? {
        guard let data = FileManager.default.contents(atPath: channelStatusPath(accountID: accountID)) else { return nil }
        return try? JSONDecoder().decode(ChannelStatus.self, from: data)
    }

    static func load() -> FnOSConfig? {
        load(path: filePath)
    }

    static func load(accountID: String) -> FnOSConfig? {
        load(path: configPath(accountID: accountID))
    }

    private static func load(path: String) -> FnOSConfig? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(FnOSConfig.self, from: data)
    }

    static func save(_ config: FnOSConfig) throws {
        try write(config, to: filePath)
    }

    static func save(_ config: FnOSConfig, accountID: String) throws {
        let path = configPath(accountID: accountID)
        try write(config, to: path)
        // 兼容外部旧读取方：默认账号凭证同时镜像到根目录 legacy config.json（不删除旧文件）
        if accountID == "default" {
            try? write(config, to: filePath)
        }
    }

    private static func write(_ config: FnOSConfig, to path: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(config)
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }
}
