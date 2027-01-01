import Foundation
import FileProvider
import Darwin

struct AccountInfo: Codable, Equatable {
    var id: String          // legacy 首账号 = "default"；新账号 = UUID hex 小写无连字符
    var label: String       // 用户备注名
    var domainID: String    // legacy = 现有 domain identifier；新 = com.guobin.fnnas.acct.<id>
    var displayName: String // domain displayName
    var enabled: Bool
}

struct MountMapEntry: Codable, Equatable {
    var accountID: String
    var domainID: String
    var displayName: String
    var mountPath: String   // ~/Library/CloudStorage/... 下域根目录绝对路径
}

/// 多账号清单、目录布局与平滑迁移（宿主与扩展共用；绝不删除旧根目录文件）
enum AccountStore {
    static let domainIDPrefix = "com.guobin.fnnas."
    static let defaultAccountID = "default"

    static var appSupportURL: URL {
        URL(fileURLWithPath: SharedConfig.appSupportDir, isDirectory: true)
    }

    static var accountsURL: URL {
        appSupportURL.appendingPathComponent("accounts.json")
    }

    static var mountMapURL: URL {
        appSupportURL.appendingPathComponent("mountmap.json")
    }

    private static var lockPath: String {
        SharedConfig.appSupportDir + "/.migration.lock"
    }

    static func accountDirURL(_ id: String) -> URL {
        appSupportURL.appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
    }

    static func downloadControlDir(for accountID: String) -> URL {
        accountDirURL(accountID).appendingPathComponent("DownloadControl", isDirectory: true)
    }

    @discardableResult
    private static func withExclusiveLock<T>(_ body: () -> T) -> T {
        try? FileManager.default.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return body() }
        flock(fd, LOCK_EX)
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        return body()
    }

    static func loadAccounts() -> [AccountInfo] {
        guard let data = FileManager.default.contents(atPath: accountsURL.path) else { return [] }
        return (try? JSONDecoder().decode([AccountInfo].self, from: data)) ?? []
    }

    static func saveAccounts(_ accounts: [AccountInfo]) {
        withExclusiveLock {
            writeAccountsUnlocked(accounts)
        }
    }

    private static func writeAccountsUnlocked(_ accounts: [AccountInfo]) {
        try? FileManager.default.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(accounts) else { return }
        try? data.write(to: accountsURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: accountsURL.path)
    }

    @discardableResult
    static func mutateAccounts(_ body: (inout [AccountInfo]) -> Void) -> [AccountInfo] {
        withExclusiveLock {
            var list = loadAccounts()
            body(&list)
            writeAccountsUnlocked(list)
            return list
        }
    }

    static func account(forDomainID domainID: String) -> AccountInfo? {
        let accounts = loadAccounts()
        if let found = accounts.first(where: { $0.domainID == domainID }) {
            return found
        }
        guard domainID.hasPrefix(domainIDPrefix) else { return nil }
        if let cfg = SharedConfig.load() {
            let legacyID = domainIDPrefix + "\(cfg.host).\(cfg.username)"
            if accounts.isEmpty, domainID == legacyID {
                return AccountInfo(id: defaultAccountID, label: cfg.displayAddressLabel,
                                   domainID: domainID, displayName: "飞牛NAS (\(cfg.displayAddressLabel))", enabled: true)
            }
        }
        return nil
    }

    /// 校验域显示名（NSFileProviderDomain.displayName）：非空、不含 '/' 或 ':'、不与其他账号重名。
    static func validateDisplayName(_ name: String, excludingAccountID: String? = nil) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "域显示名不能为空" }
        if trimmed.contains("/") || trimmed.contains(":") { return "域显示名不能包含 / 或 :" }
        let others = loadAccounts().filter { $0.id != excludingAccountID }
        if others.contains(where: { $0.displayName == trimmed }) {
            return "域显示名已被其他账号占用：\(trimmed)"
        }
        return nil
    }

    @discardableResult
    static func validateNewAccount(label: String, domainID: String, displayName: String) -> String? {
        if label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "账号备注名不能为空" }
        if domainID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "域标识不能为空" }
        if loadAccounts().contains(where: { $0.domainID == domainID }) { return "域标识已存在" }
        return validateDisplayName(displayName, excludingAccountID: nil)
    }

    /// 旧单配置平滑迁移：copy-only、幂等、跨进程 flock 保护；绝不移动或删除旧文件。
    @discardableResult
    static func ensureLegacyMigration() -> [AccountInfo] {
        withExclusiveLock {
            if let data = try? Data(contentsOf: accountsURL),
               let decoded = try? JSONDecoder().decode([AccountInfo].self, from: data) {
                return decoded
            }

            guard let legacy = SharedConfig.load() else {
                writeAccountsUnlocked([])
                return []
            }

            let legacyDomainID = domainIDPrefix + "\(legacy.host).\(legacy.username)"
            let fallbackDisplay = "飞牛NAS (\(legacy.displayAddressLabel))"
            var actualDomainID = legacyDomainID
            var actualDisplay = fallbackDisplay

            // 尝试匹配当前系统里仍存活的域（扩展进程无权限或超时时安全回退）
            let sem = DispatchSemaphore(value: 0)
            final class Box { var domains: [NSFileProviderDomain] = [] }
            let box = Box()
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
                box.domains = (domains ?? []).filter { $0.identifier.rawValue.hasPrefix(domainIDPrefix) }
                sem.signal()
            }
            if sem.wait(timeout: .now() + 2) == .success {
                let live = box.domains
                let chosen = live.first(where: { $0.identifier.rawValue == legacyDomainID }) ?? live.first
                if let chosen {
                    actualDomainID = chosen.identifier.rawValue
                    actualDisplay = chosen.displayName
                }
            }

            let fm = FileManager.default
            let accDir = accountDirURL(defaultAccountID)
            let dcDir = downloadControlDir(for: defaultAccountID)
            try? fm.createDirectory(at: dcDir, withIntermediateDirectories: true)

            func copyIfAbsent(_ src: URL, _ dst: URL) {
                guard !fm.fileExists(atPath: dst.path), fm.fileExists(atPath: src.path) else { return }
                try? fm.copyItem(at: src, to: dst)
            }

            let rootSupport = appSupportURL
            copyIfAbsent(rootSupport.appendingPathComponent("config.json"),
                         accDir.appendingPathComponent("config.json"))
            if !fm.fileExists(atPath: accDir.appendingPathComponent("config.json").path) {
                try? SharedConfig.save(legacy, accountID: defaultAccountID)
            } else {
                // 默认账号配置也镜像一份到 root config（不破坏时间戳逻辑之外的兼容读取）
            }
            copyIfAbsent(rootSupport.appendingPathComponent("itemmap.json"),
                         accDir.appendingPathComponent("itemmap.json"))
            copyIfAbsent(rootSupport.appendingPathComponent("tracked-dirs.json"),
                         accDir.appendingPathComponent("tracked-dirs.json"))
            copyIfAbsent(rootSupport.appendingPathComponent("DownloadControl/rootmap.json"),
                         dcDir.appendingPathComponent("rootmap.json"))

            // 队列文件新建空文件，绝不回放历史取消/刷新指令
            for name in ["cancel-requests.jsonl", "refresh-requests.jsonl"] {
                let p = dcDir.appendingPathComponent(name).path
                if !fm.fileExists(atPath: p) { fm.createFile(atPath: p, contents: nil) }
            }

            let info = AccountInfo(id: defaultAccountID, label: legacy.displayAddressLabel,
                                   domainID: actualDomainID, displayName: actualDisplay, enabled: true)
            writeAccountsUnlocked([info])
            return [info]
        }
    }

    // MARK: - mountmap.json

    static func loadMountMap() -> [MountMapEntry] {
        guard let data = FileManager.default.contents(atPath: mountMapURL.path) else { return [] }
        return (try? JSONDecoder().decode([MountMapEntry].self, from: data)) ?? []
    }

    static func saveMountMap(_ entries: [MountMapEntry]) {
        try? FileManager.default.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: mountMapURL, options: .atomic)
    }

    static func mountPath(forAccountID accountID: String) -> String? {
        if let hit = loadMountMap().first(where: { $0.accountID == accountID }), !hit.mountPath.isEmpty {
            return hit.mountPath
        }
        if let acc = loadAccounts().first(where: { $0.id == accountID }) {
            let base = NSHomeDirectory() + "/Library/CloudStorage/"
            for name in ["飞牛NAS-" + acc.displayName, "FnNAS-" + acc.displayName, acc.displayName] {
                if FileManager.default.fileExists(atPath: base + name) { return base + name }
            }
            return base + "飞牛NAS-" + acc.displayName
        }
        return nil
    }

    /// 宿主侧刷新 mountmap.json（仅查询域与本地路径，不添加/移除域）
    static func refreshMountMap() {
        var liveDomains: [NSFileProviderDomain] = []
        let sem = DispatchSemaphore(value: 0)
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
            liveDomains = (domains ?? []).filter { $0.identifier.rawValue.hasPrefix(domainIDPrefix) }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 4)

        let fm = FileManager.default
        let cloudDir = NSHomeDirectory() + "/Library/CloudStorage"
        let folders = (try? fm.contentsOfDirectory(atPath: cloudDir)) ?? []
        let accounts = loadAccounts()

        func resolveMountPath(displayName: String, manager: NSFileProviderManager?) -> String {
            if let mgr = manager {
                let urlSem = DispatchSemaphore(value: 0)
                var result: URL?
                mgr.getUserVisibleURL(for: NSFileProviderItemIdentifier.rootContainer) { url, _ in
                    result = url
                    urlSem.signal()
                }
                if urlSem.wait(timeout: .now() + 3) == .success, let result, !result.path.isEmpty {
                    return result.path
                }
            }
            let norm: (String) -> String = { $0.replacingOccurrences(of: " ", with: "") }
            for f in folders where f == displayName || f.hasSuffix("-\(displayName)") || f.hasSuffix("- \(displayName)") {
                return cloudDir + "/" + f
            }
            for f in folders where norm(f) == norm(displayName) || norm(f).hasSuffix("-" + norm(displayName)) {
                return cloudDir + "/" + f
            }
            for f in folders where f.hasSuffix("-\(displayName)") || f == "FnNAS-\(displayName)" {
                return cloudDir + "/" + f
            }
            return cloudDir + "/" + displayName
        }

        var entries: [MountMapEntry] = []
        for acc in accounts {
            let live = liveDomains.first { $0.identifier.rawValue == acc.domainID }
            guard acc.enabled || live != nil else { continue }
            let domain = live ?? NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: acc.domainID),
                                                     displayName: acc.displayName)
            let mgr = live != nil ? NSFileProviderManager(for: domain) : nil
            let path = resolveMountPath(displayName: acc.displayName, manager: mgr)
            entries.append(MountMapEntry(accountID: acc.id, domainID: acc.domainID,
                                         displayName: acc.displayName, mountPath: path))
        }
        // 已注册但未写入 accounts.json 的飞牛域也兜底入表，便于路径归属判断
        for d in liveDomains where !entries.contains(where: { $0.domainID == d.identifier.rawValue }) {
            let mgr = NSFileProviderManager(for: d)
            let path = resolveMountPath(displayName: d.displayName, manager: mgr)
            let matchedAccount = accounts.first { $0.domainID == d.identifier.rawValue }?.id ?? "default"
            entries.append(MountMapEntry(accountID: matchedAccount, domainID: d.identifier.rawValue,
                                         displayName: d.displayName, mountPath: path))
        }
        saveMountMap(entries)
    }
}
