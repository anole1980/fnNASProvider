import Foundation
import AppKit
import FileProvider

// MARK: - 账号与域辅助

let domainIDPrefix = "com.guobin.fnnas."

func domainFor(account: AccountInfo) -> NSFileProviderDomain {
    let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: account.domainID),
                                     displayName: account.displayName)
    domain.supportsSyncingTrash = true
    return domain
}

func legacyDomainID(for config: FnOSConfig) -> String {
    domainIDPrefix + "\(config.displayAddressLabel).\(config.username)"
}

func domainFor(config: FnOSConfig) -> NSFileProviderDomain {
    if let def = AccountStore.loadAccounts().first(where: { $0.id == AccountStore.defaultAccountID }) {
        return domainFor(account: def)
    }
    let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: legacyDomainID(for: config)),
                                     displayName: "飞牛NAS (\(config.displayAddressLabel))")
    domain.supportsSyncingTrash = true
    return domain
}

func accountRecord(for accountID: String) -> AccountInfo? {
    if let hit = AccountStore.loadAccounts().first(where: { $0.id == accountID }) {
        return hit
    }
    if accountID == AccountStore.defaultAccountID, let cfg = SharedConfig.load() {
        let legacyDomain = domainFor(config: cfg)
        return AccountInfo(id: "default", label: cfg.displayAddressLabel, domainID: legacyDomain.identifier.rawValue,
                           displayName: legacyDomain.displayName, enabled: true)
    }
    return nil
}

func loadConfigForAccount(_ accountID: String) -> FnOSConfig? {
    SharedConfig.load(accountID: accountID) ?? (accountID == AccountStore.defaultAccountID ? SharedConfig.load() : nil)
}

func defaultTargetAccountID() -> String {
    AccountStore.loadAccounts().first?.id ?? AccountStore.defaultAccountID
}

func resolveAccountID(_ raw: String?) -> String {
    guard let raw, !raw.isEmpty else { return defaultTargetAccountID() }
    let accounts = AccountStore.loadAccounts()
    if let hit = accounts.first(where: { $0.id == raw }) { return hit.id }
    if let hit = accounts.first(where: { $0.label.caseInsensitiveCompare(raw) == .orderedSame }) { return hit.id }
    return raw
}

func registeredDomains(completion: @escaping ([NSFileProviderDomain]) -> Void) {
    NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
        completion((domains ?? []).filter { $0.identifier.rawValue.hasPrefix(domainIDPrefix) })
    }
}

private func upsertAccountRecord(_ account: AccountInfo) {
    AccountStore.mutateAccounts { list in
        if let idx = list.firstIndex(where: { $0.id == account.id }) {
            list[idx] = account
        } else {
            list.append(account)
        }
    }
}

/// 仅为指定账号注册挂载（绝不触碰其他账号域）
func enableAccountDomain(accountID: String, completion: @escaping (Error?) -> Void) {
    guard let acc = accountRecord(for: accountID), loadConfigForAccount(accountID) != nil else {
        completion(FnOSError.badResponse("账号 \(accountID) 缺少 config.json 配置"))
        return
    }
    NSFileProviderManager.add(domainFor(account: acc)) { error in
        if error == nil {
            AccountStore.mutateAccounts { list in
                if let idx = list.firstIndex(where: { $0.id == accountID }) {
                    list[idx].enabled = true
                }
            }
            DispatchQueue.global().async { AccountStore.refreshMountMap() }
        }
        completion(error)
    }
}

/// 仅卸载指定账号的挂载（保留账号凭证与配置目录）
func disableAccountDomain(accountID: String, completion: @escaping (Error?) -> Void) {
    guard let acc = accountRecord(for: accountID) else {
        completion(FnOSError.badResponse("找不到账号 \(accountID)"))
        return
    }
    NSFileProviderManager.remove(domainFor(account: acc)) { error in
        AccountStore.mutateAccounts { list in
            if let idx = list.firstIndex(where: { $0.id == accountID }) {
                list[idx].enabled = false
            }
        }
        DispatchQueue.global().async { AccountStore.refreshMountMap() }
        completion(error)
    }
}

/// 显式移除账号：仅移除该账号域，并从 accounts.json 移除、本地目录移入 RemovedAccounts 备份
func removeAccountCompletely(accountID: String, completion: @escaping (Error?) -> Void) {
    guard let acc = accountRecord(for: accountID) else {
        completion(FnOSError.badResponse("找不到账号 \(accountID)"))
        return
    }
    NSFileProviderManager.remove(domainFor(account: acc)) { _ in
        AccountStore.mutateAccounts { list in
            list.removeAll { $0.id == accountID }
        }
        let fm = FileManager.default
        let src = AccountStore.accountDirURL(accountID)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backupDir = AccountStore.appSupportURL.appendingPathComponent("RemovedAccounts", isDirectory: true)
        let dst = backupDir.appendingPathComponent("\(accountID)-\(stamp)", isDirectory: true)
        try? fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: src.path) {
            try? fm.moveItem(at: src, to: dst)
        }
        DispatchQueue.global().async { AccountStore.refreshMountMap() }
        completion(nil)
    }
}

func listAccountsWithDomains(_ completion: @escaping ([(account: AccountInfo, domain: NSFileProviderDomain?)]) -> Void) {
    registeredDomains { domains in
        let accounts = AccountStore.loadAccounts()
        let rows = accounts.map { acc -> (AccountInfo, NSFileProviderDomain?) in
            (acc, domains.first { $0.identifier.rawValue == acc.domainID })
        }
        completion(rows)
    }
}

/// 先写入 IPC 请求再 XPC signal 唤醒目标账号的扩展域
func wakeFileProviderExtensionForRefresh(accountID: String? = nil) {
    let targetID = resolveAccountID(accountID)
    guard let acc = accountRecord(for: targetID) else { return }
    let domain = domainFor(account: acc)
    let sem = DispatchSemaphore(value: 0)
    if let mgr = NSFileProviderManager(for: domain) {
        mgr.signalEnumerator(for: .workingSet) { _ in sem.signal() }
        _ = sem.wait(timeout: .now() + 8)
    }
}

func performRemoteRefresh(target: String?, accountID: String? = nil, timeoutPerAttempt: TimeInterval = 15) -> CancelIPC.RefreshResponse? {
    let targetID = resolveAccountID(accountID)
    let ipc = CancelIPC(dir: AccountStore.downloadControlDir(for: targetID))
    let id = ipc.enqueueRefreshRequest(target: target)
    for attempt in 0..<3 {
        wakeFileProviderExtensionForRefresh(accountID: targetID)
        if let resp = ipc.waitRefreshResponse(id: id, timeout: timeoutPerAttempt) { return resp }
        if attempt == 2 { break }
    }
    return nil
}

// MARK: - CLI

private func printUsage() {
    print("""
    FnNAS File Provider 宿主
      用法:
        FnNAS                                        打开配置窗口
        FnNAS --configure <host> <port> <user> <password> [--account <id或备注>]
        FnNAS --configure-fnid <fnId> <user> <password> [--account <id或备注>]
        FnNAS --enable [--account <id或备注>]          登录并注册指定账号 Finder 集成
        FnNAS --disable [--account <id或备注>]         仅移除指定账号 Finder 集成
        FnNAS --status                               查看全部账号与已注册 domain
        FnNAS --test-list [path] [--account <id>]     列出远端目录（诊断）
        FnNAS --probe-fnconnect <fnId> [--account <id>]  只读验证 FN ID 通道（复用账号凭据，不写配置）
        FnNAS --refresh [path] [--account <id>]       从 NAS 刷新指定账号目录并通知 Finder
        FnNAS --evict <itemIdentifier...> [--account <id>]
    """)
}

/// 提取 --account 参数并返回去掉该选项后的参数列表；显式给出未匹配的 --account 时返回 nil
private func extractAccountOption(_ args: [String]) -> (String?, [String]) {
    var rest = args
    if let idx = rest.firstIndex(of: "--account") {
        let val = (idx + 1 < rest.count) ? rest[idx + 1] : nil
        rest.remove(at: idx)
        if idx < rest.count { rest.remove(at: idx) }
        guard let raw = val, !raw.isEmpty else { return (nil, rest) }
        let accounts = AccountStore.loadAccounts()
        if let hit = accounts.first(where: { $0.id == raw }) { return (hit.id, rest) }
        if let hit = accounts.first(where: { $0.domainID == raw }) { return (hit.id, rest) }
        if let hit = accounts.first(where: { $0.label.caseInsensitiveCompare(raw) == .orderedSame }) { return (hit.id, rest) }
        return (nil, rest)
    }
    return (defaultTargetAccountID(), rest)
}

private func runCLI(_ rawArgs: [String]) -> Never {
    AccountStore.ensureLegacyMigration()
    let (resolvedAccountID, args) = extractAccountOption(rawArgs)
    guard let accountID = resolvedAccountID else {
        print("❌ 未找到 --account 指定的账号（可用 --status 查看已有账号，或省略 --account 使用默认账号）")
        exit(1)
    }
    let cmd = args[1]
    switch cmd {
    case "--configure":
        guard args.count >= 6, let port = Int(args[3]) else { printUsage(); exit(2) }
        var cfg = FnOSConfig(host: args[2], port: port, username: args[4], password: args[5])
        cfg.settings = loadConfigForAccount(accountID)?.settings
        do {
            try SharedConfig.save(cfg, accountID: accountID)
            let existing = AccountStore.loadAccounts().first(where: { $0.id == accountID })
            if existing == nil {
                let isDefault = accountID == AccountStore.defaultAccountID
                let did = isDefault ? legacyDomainID(for: cfg) : "com.guobin.fnnas.acct.\(accountID)"
                let dname = isDefault ? "飞牛NAS (\(cfg.host))" : "飞牛NAS - \(cfg.host)"
                upsertAccountRecord(AccountInfo(id: accountID, label: cfg.host, domainID: did,
                                                displayName: dname, enabled: false))
            }
            print("✅ 配置已保存到账号 \(accountID): \(cfg.host):\(cfg.port) user=\(cfg.username)")
        } catch {
            print("❌ 保存失败: \(error.localizedDescription)"); exit(1)
        }

    case "--configure-fnid":
        guard args.count >= 5 else { printUsage(); exit(2) }
        let fnId = args[2].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fnId.isEmpty else { print("❌ FN ID 不能为空"); exit(2) }
        var cfg = FnOSConfig(host: "", port: 5667, username: args[3], password: args[4], fnId: fnId)
        cfg.settings = loadConfigForAccount(accountID)?.settings
        do {
            try SharedConfig.save(cfg, accountID: accountID)
            let existing = AccountStore.loadAccounts().first(where: { $0.id == accountID })
            if existing == nil {
                let isDefault = accountID == AccountStore.defaultAccountID
                let did = isDefault ? legacyDomainID(for: cfg) : "com.guobin.fnnas.acct.\(accountID)"
                let dname = isDefault ? "飞牛NAS (\(fnId))" : "飞牛NAS - \(fnId)"
                upsertAccountRecord(AccountInfo(id: accountID, label: fnId, domainID: did,
                                                displayName: dname, enabled: false))
            }
            print("✅ FN ID 配置已保存到账号 \(accountID): \(fnId) user=\(cfg.username)（未启用挂载，可用 --enable 启用）")
        } catch {
            print("❌ 保存失败: \(error.localizedDescription)"); exit(1)
        }

    case "--enable":
        guard let cfg = loadConfigForAccount(accountID) else {
            print("❌ 账号 \(accountID) 未配置，先运行 --configure"); exit(1)
        }
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                let c = FnOSClient(config: cfg)
                try await c.login()
                let entries = try await c.list(nil)
                print("✅ 登录成功 uid=\(c.uid)，用户目录 \(entries.count) 项")
                let group = DispatchGroup()
                group.enter()
                enableAccountDomain(accountID: accountID) { error in
                    if let error { print("❌ 注册 domain 失败: \(error)") }
                    else { print("✅ 已启用账号 \(accountID) 的 Finder 集成") }
                    group.leave()
                }
                _ = group.wait(timeout: .now() + 30)
            } catch {
                print("❌ \(error.localizedDescription)")
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 45)

    case "--disable":
        let sem = DispatchSemaphore(value: 0)
        disableAccountDomain(accountID: accountID) { error in
            if let error { print("（移除提示: \(error.localizedDescription)）已将该账号标记为停用") }
            else { print("✅ 已移除账号 \(accountID) 的 Finder 集成（保留账号配置）") }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 30)

    case "--status":
        AccountStore.refreshMountMap()
        let mounts = AccountStore.loadMountMap()
        let accounts = AccountStore.loadAccounts()
        for acc in accounts {
            let cfg = loadConfigForAccount(acc.id)
            let mp = mounts.first { $0.accountID == acc.id }?.mountPath ?? AccountStore.mountPath(forAccountID: acc.id) ?? "-"
            let addr = cfg.map { c -> String in
                c.effectiveFnId.map { "FN ID: \($0) user=\(c.username)" } ?? "\(c.host):\(c.port) user=\(c.username)"
            } ?? "（未配置）"
            print("账号 \(acc.id) [\(acc.label)]: \(addr)")
            if let st = SharedConfig.loadChannelStatus(accountID: acc.id) {
                print("  当前通道=\(st.channel) (\(st.endpoint))")
            }
            print("  domainID=\(acc.domainID) displayName=\(acc.displayName) enabled=\(acc.enabled)")
            print("  mountPath=\(mp)")
        }
        let sem = DispatchSemaphore(value: 0)
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
            let mine = (domains ?? []).filter { $0.identifier.rawValue.hasPrefix(domainIDPrefix) }
            for d in mine { print("live domain: \(d.identifier.rawValue) «\(d.displayName)»") }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5)

    case "--test-list":
        guard let cfg = loadConfigForAccount(accountID) else { print("❌ 未配置"); exit(1) }
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                let c = FnOSClient(config: cfg)
                try await c.login()
                let path = args.count > 2 ? args[2] : nil
                let entries = try await c.list(path)
                for e in entries {
                    print("\(e.isDirectory ? "d" : "-") \(String(format: "%10lld", e.size))  \(e.name)  [\(e.path)]")
                }
                print("共 \(entries.count) 项")
            } catch {
                print("❌ \(error.localizedDescription)")
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 60)

    case "--probe-fnconnect":
        guard args.count > 2 else { print("用法: FnNAS --probe-fnconnect <fnId> [--account <id>]"); exit(2) }
        guard let cred = loadConfigForAccount(accountID) else { print("❌ 目标账号未配置凭据"); exit(1) }
        let fnId = args[2].trimmingCharacters(in: .whitespacesAndNewlines)
        let probeCfg = FnOSConfig(host: "", port: 5667, username: cred.username, password: cred.password, fnId: fnId)
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        Task {
            do {
                let c = FnOSClient(config: probeCfg)
                try await c.login()
                let ep = c.activeEndpoint
                print("✅ FN ID 登录成功：通道=\(ep?.channelSummary ?? "-") uid=\(c.uid)")
                let entries = try await c.list(nil)
                print("✅ file.ls 根目录 \(entries.count) 项")
                if let file = entries.first(where: { !$0.isDirectory && $0.size > 0 }) {
                    let n = min(Int64(1024), file.size)
                    let data = try await c.downloadRange(remotePath: file.path, start: 0, maxLength: n)
                    print("✅ Range 0-\(n - 1) 下载 \(data.count) 字节（通道仍为 \(c.activeEndpoint?.channelSummary ?? "-")）")
                } else {
                    print("ℹ️ 根目录无可测试普通文件，跳过 Range 验证")
                }
                ok = true
            } catch {
                print("❌ FN ID 探测失败: \(error.localizedDescription)")
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 90)
        exit(ok ? 0 : 1)

    case "--reset":
        // 仅移除目标账号域（不自动重建），用于手动修复脏状态
        guard let acc = accountRecord(for: accountID) else { print("❌ 无账号"); exit(1) }
        let domain = domainFor(account: acc)
        let sem = DispatchSemaphore(value: 0)
        NSFileProviderManager.remove(domain) { err in
            if let err { print("移除 domain: \(err.localizedDescription)") } else { print("domain 已移除") }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 20)
        print("请重新打开 FnNAS.app 点击「连接并启用该账号」重建 domain")

    case "--test-thumb":
        guard let cfg = loadConfigForAccount(accountID) else { print("❌ 未配置"); exit(1) }
        guard args.count > 2 else { print("用法: FnNAS --test-thumb <远端图片路径> [list|medium|big]"); exit(2) }
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                let c = FnOSClient(config: cfg)
                try await c.login()
                let quality = args.count > 3 ? args[3] : "list"
                let data = try await c.thumbnail(for: args[2], quality: quality)
                let magic = data.prefix(4).map { String(format: "%02x", $0) }.joined()
                print("✅ \(data.count) bytes, magic=\(magic), png=\(data.starts(with: [0x89, 0x50]))")
            } catch {
                print("❌ \(error.localizedDescription)")
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 60)

    case "--audit-tree":
        let root = args.count > 2 ? args[2] : "vol3/1000"
        let threshold = args.count > 3 ? (TimeInterval(args[3]) ?? 0) : 0
        let sem = DispatchSemaphore(value: 0)
        Task {
            var lines: [String] = []
            func num(_ v: Any?) -> Double {
                if let n = v as? Double { return n }
                if let n = v as? Int { return Double(n) }
                return 0
            }
            func walk(_ c: FnOSClient, _ path: String, _ depth: Int) async -> (dirs: Int, files: Int, bytes: Int64) {
                guard let resp = try? await c.rpc("file.ls", ["path": path]), let files = resp["files"] as? [[String: Any]] else { return (0, 0, 0) }
                var totD = 0, totF = 0, totB: Int64 = 0
                for e in files {
                    let name = e["name"] as? String ?? ""
                    if name == "." || name == ".." { continue }
                    let isDir = (e["dir"] as? Int) == 1 || (e["dir"] as? Bool) == true
                    let subPath = path + "/" + name
                    let mt = num(e["mtim"])
                    let ct = num(e["crtim"] ?? e["ctim"] ?? e["btim"] ?? e["ctime"])
                    if isDir {
                        let sub = depth < 5 ? await walk(c, subPath, depth + 1) : (dirs: 0, files: 0, bytes: 0)
                        totD += 1 + sub.dirs; totF += sub.files; totB += sub.bytes
                        if ct >= threshold || (ct == 0 && mt >= threshold) {
                            lines.append("DIR mt=\(Int(mt)) ct=\(Int(ct)) subtreeFiles=\(sub.files) bytes=\(sub.bytes) path=\(subPath)")
                        }
                    } else {
                        totF += 1
                        let sz = Int64(num(e["size"]))
                        totB += sz
                        if ct >= threshold || mt >= threshold {
                            lines.append("FILE mt=\(Int(mt)) ct=\(Int(ct)) size=\(sz) path=\(subPath)")
                        }
                    }
                }
                return (totD, totF, totB)
            }
            do {
                guard let cfg = loadConfigForAccount(accountID) else { throw FnOSError.notLoggedIn }
                let c = FnOSClient(config: cfg)
                try await c.login()
                let summary = await walk(c, root, 0)
                lines.append("SUMMARY \(root) totalDirs=\(summary.dirs) totalFiles=\(summary.files) totalBytes=\(summary.bytes)")
            } catch { lines.append("ERR \(error.localizedDescription)") }
            try? lines.joined(separator: "\n").write(toFile: "/tmp/fn_audit_tree.txt", atomically: true, encoding: .utf8)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 300)

    case "--audit-mtime":
        let threshold = args.count > 2 ? (TimeInterval(args[2]) ?? 0) : 0
        let sem = DispatchSemaphore(value: 0)
        Task {
            var lines: [String] = []
            do {
                guard let cfg = loadConfigForAccount(accountID) else { throw FnOSError.notLoggedIn }
                let c = FnOSClient(config: cfg)
                try await c.login()
                let entries = try await c.list(nil)
                let df = DateFormatter(); df.dateFormat = "HH:mm:ss"
                for e in entries.sorted(by: { $0.path < $1.path }) {
                    let matchesPattern = e.name.range(of: #"\(vol\d+\)"#, options: .regularExpression) != nil
                    let afterTime = e.mtime.timeIntervalSince1970 >= threshold
                    if matchesPattern || afterTime {
                        let kids = (try? await c.list(e.path)) ?? []
                        lines.append("\(e.isDirectory ? "d" : "-") mt=\(df.string(from: e.mtime)) kids=\(kids.count) name=\(e.name) path=\(e.path)")
                    }
                }
                lines.append("done")
            } catch { lines.append("error: \(error.localizedDescription)") }
            try? lines.joined(separator: "\n").write(toFile: "/tmp/fn_audit.txt", atomically: true, encoding: .utf8)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 120)

    case "--trash-remote":
        let paths = Array(args.dropFirst(2))
        let outURL = URL(fileURLWithPath: "/tmp/fn_trash_result.txt")
        try? "running".write(to: outURL, atomically: true, encoding: .utf8)
        let sem = DispatchSemaphore(value: 0)
        Task {
            var msg = ""
            do {
                guard let cfg = loadConfigForAccount(accountID) else { throw FnOSError.notLoggedIn }
                let c = FnOSClient(config: cfg)
                try await c.login()
                try await c.remove(paths, moveToTrashbin: true)
                msg = "ok: moved \(paths.count) items to NAS trashbin"
            } catch {
                msg = "error: \(error.localizedDescription)"
            }
            try? msg.write(to: outURL, atomically: true, encoding: .utf8)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 60)

    case "--signal":
        guard let acc = accountRecord(for: accountID) else { print("❌ 无账号"); exit(1) }
        let raw = args.count > 2 ? args[2] : NSFileProviderItemIdentifier.rootContainer.rawValue
        let cid = NSFileProviderItemIdentifier(rawValue: raw)
        let domain = domainFor(account: acc)
        let sem = DispatchSemaphore(value: 0)
        NSFileProviderManager(for: domain)?.signalEnumerator(for: cid) { e in
            print("signal \(raw.prefix(16)): \(e.map { $0.localizedDescription } ?? "ok")")
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 15)

    case "--reimport":
        guard let acc = accountRecord(for: accountID) else { print("❌ 无账号"); exit(1) }
        let belowRaw = args.count > 2 ? args[2] : NSFileProviderItemIdentifier.rootContainer.rawValue
        let below = NSFileProviderItemIdentifier(rawValue: belowRaw)
        let domain = domainFor(account: acc)
        let sem = DispatchSemaphore(value: 0)
        NSFileProviderManager(for: domain)?.reimportItems(below: below) { e in
            print("reimport below \(belowRaw.prefix(16)): \(e.map { $0.localizedDescription } ?? "ok")")
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 30)

    case "--evict":
        guard let acc = accountRecord(for: accountID) else { print("❌ 无账号"); exit(1) }
        let ids = Array(args.dropFirst(2))
        let domain = domainFor(account: acc)
        let sem = DispatchSemaphore(value: 0)
        let mgr = NSFileProviderManager(for: domain)
        let group = DispatchGroup()
        for raw in ids {
            group.enter()
            mgr?.evictItem(identifier: NSFileProviderItemIdentifier(rawValue: raw)) { e in
                let detail = e.map { "\(($0 as NSError).domain) \((($0 as NSError).code)) \($0.localizedDescription)" } ?? "ok"
                print("evict \(raw.prefix(14)): \(detail)")
                group.leave()
            }
        }
        DispatchQueue.global().async {
            _ = group.wait(timeout: .now() + 30)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 35)

    case "--refresh":
        let target = args.count > 2 ? args[2] : nil
        guard let resp = performRemoteRefresh(target: target, accountID: accountID) else {
            print("❌ 刷新请求超时（请确认已在系统中启用飞牛 Finder 集成）")
            exit(1)
        }
        print("\(resp.ok ? "✅" : "❌") \(resp.summary)")
        exit(resp.ok ? 0 : 1)

    default:
        printUsage(); exit(2)
    }
    exit(0)
}

// MARK: - 服务（右键 → 服务 → FnNAS：取消下载）

final class ServiceProvider: NSObject {
    @objc func cancelDownload(_ pboard: NSPasteboard, userData: String, error: NSErrorPointer) {
        let urls = (pboard.readObjects(forClasses: [NSURL.self],
                                      options: [.urlReadingFileURLsOnly: true]) as? [URL])
            ?? (pboard.string(forType: .fileURL) ?? pboard.string(forType: .init("NSFilenamesPboardType")))
                .map { $0.split(separator: "\n").map { URL(fileURLWithPath: String($0)) } } ?? []
        guard !urls.isEmpty else { return }

        let mounts = AccountStore.loadMountMap()
        // 按挂载路径最长前缀匹配归属账号
        var grouped: [String: [String]] = [:]
        for url in urls {
            let matched = mounts.filter { entry in
                url.path == entry.mountPath || url.path.hasPrefix(entry.mountPath + "/")
            }.sorted { $0.mountPath.count > $1.mountPath.count }.first
            if let matched {
                let rel = String(url.path.dropFirst(matched.mountPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !rel.isEmpty { grouped[matched.accountID, default: []].append(rel) }
            } else if let display = CancelIPC.displayPath(of: url) {
                grouped[defaultTargetAccountID(), default: []].append(display)
            }
        }

        var totalCancelled = 0
        for (accountID, displays) in grouped {
            let ipc = CancelIPC(dir: AccountStore.downloadControlDir(for: accountID))
            let inflight = ipc.readInflight()
            let targets = displays.filter { d in inflight.contains { $0.display == d } }
            if !targets.isEmpty {
                ipc.appendCancelRequests(targets)
                totalCancelled += targets.count
            }
        }
        guard totalCancelled > 0 else { return }
        if !(AppDelegate.shared?.windowCreated ?? false) {
            AppDelegate.serviceHandled = true
            AppDelegate.shared?.resetIdleExitTimer()
            return
        }
        AppDelegate.shared?.setStatus("已请求取消下载 \(totalCancelled) 项", .systemOrange)
    }
}

// MARK: - GUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: AppDelegate?
    static var serviceHandled = false
    var window: NSWindow!
    var windowCreated = false
    private var idleTimer: Timer?
    var hostField: NSTextField!
    var portField: NSTextField!
    var userField: NSTextField!
    var passField: NSSecureTextField!
    var statusLabel: NSTextField!
    var settingsWC: SettingsWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        NSApp.servicesProvider = ServiceProvider()
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-settings"), CommandLine.arguments.count > idx + 1 {
            AccountStore.ensureLegacyMigration()
            createWindow(offscreen: true)
            settingsWC?.snapshotAllTabs(to: CommandLine.arguments[idx + 1])
            exit(0)
        }
        // 仅做 copy-only 平滑迁移与只读 mountmap 刷新，绝不自动增删任何域
        AccountStore.ensureLegacyMigration()
        DispatchQueue.global(qos: .utility).async { AccountStore.refreshMountMap() }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            if AppDelegate.serviceHandled {
                NSApp.setActivationPolicy(.accessory)
                self.resetIdleExitTimer()
            } else {
                self.createWindow()
                if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-settings"), CommandLine.arguments.count > idx + 1 {
                    self.settingsWC?.snapshotAllTabs(to: CommandLine.arguments[idx + 1])
                    exit(0)
                }
            }
        }
    }

    /// 后台常驻模式下空闲自动退出，避免进程永久滞留
    func resetIdleExitTimer() {
        idleTimer?.invalidate()
        let mins = GlobalSettingsStore.current.idleExitMinutes
        guard mins > 0 else { idleTimer = nil; return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(mins * 60), repeats: false) { _ in
            NSApp.terminate(nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !windowCreated {
            NSApp.setActivationPolicy(.regular)
            idleTimer?.invalidate()
            createWindow()
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    private func createWindow(offscreen: Bool = false) {
        if let wc = settingsWC {
            windowCreated = true
            if !offscreen { wc.show() }
            return
        }
        let wc = SettingsWindowController(app: self)
        settingsWC = wc
        window = wc.window
        windowCreated = true
        if !offscreen { wc.show() }
    }

    /// UI 保存/连接入口：只更新目标账号配置与目标域，绝不增删其他账号域。
    /// reconnect=false 时仅保存凭证；若 displayName 在已注册域上变更，同 domainID 原地 add 更新属性，不 remove 重建域。
    func saveOrConnectAccount(accountID: String, host: String, port: Int, username: String, password: String,
                              fnId: String? = nil,
                              label: String, displayName: String, reconnect: Bool,
                              completion: @escaping (Bool, String) -> Void) {
        let cleanLabel = label.trimmingCharacters(in: .whitespaces)
        let cleanDisplay = displayName.trimmingCharacters(in: .whitespaces)
        if let err = AccountStore.validateDisplayName(cleanDisplay, excludingAccountID: accountID) {
            completion(false, err)
            return
        }
        let cleanFnId = fnId?.trimmingCharacters(in: .whitespaces) ?? ""
        let useFnId = !cleanFnId.isEmpty
        if (useFnId ? false : host.trimmingCharacters(in: .whitespaces).isEmpty) || username.trimmingCharacters(in: .whitespaces).isEmpty {
            completion(false, useFnId ? "FN ID 与用户名不能为空" : "主机与用户名不能为空")
            return
        }
        let existing = loadConfigForAccount(accountID)
        let effectivePassword = password.isEmpty ? (existing?.password ?? "") : password
        guard !effectivePassword.isEmpty else {
            completion(false, "密码不能为空")
            return
        }
        var cfg = FnOSConfig(host: useFnId ? "" : host.trimmingCharacters(in: .whitespaces),
                             port: useFnId ? 5667 : port,
                             username: username.trimmingCharacters(in: .whitespaces),
                             password: effectivePassword,
                             fnId: useFnId ? cleanFnId : nil)
        cfg.settings = existing?.settings
        do {
            try SharedConfig.save(cfg, accountID: accountID)
        } catch {
            completion(false, "保存配置失败: \(error.localizedDescription)")
            return
        }

        var record = accountRecord(for: accountID) ?? AccountInfo(
            id: accountID, label: cleanLabel.isEmpty ? cfg.displayAddressLabel : cleanLabel,
            domainID: accountID == "default" ? legacyDomainID(for: cfg) : "com.guobin.fnnas.acct.\(accountID)",
            displayName: cleanDisplay.isEmpty ? "飞牛NAS (\(cfg.displayAddressLabel))" : cleanDisplay, enabled: false)
        let oldDisplayName = record.displayName
        if !cleanLabel.isEmpty { record.label = cleanLabel }
        if !cleanDisplay.isEmpty { record.displayName = cleanDisplay }
        let displayChanged = oldDisplayName != record.displayName
        upsertAccountRecord(record)

        guard reconnect else {
            if displayChanged {
                let sem = DispatchSemaphore(value: 0)
                var oldLive: NSFileProviderDomain?
                registeredDomains { domains in
                    oldLive = domains.first { $0.identifier.rawValue == record.domainID }
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 3)
                if oldLive != nil {
                    NSFileProviderManager.add(domainFor(account: record)) { err in
                        DispatchQueue.main.async {
                            if err == nil { AccountStore.mutateAccounts { l in if let i = l.firstIndex(where: { $0.id == accountID }) { l[i].enabled = true } } }
                            DispatchQueue.global().async { AccountStore.refreshMountMap() }
                            completion(err == nil, err == nil ? "✅ 已保存并原地更新域显示名（未重建挂载）" : "更新域显示名失败: \(err!.localizedDescription)")
                        }
                    }
                    return
                }
            }
            completion(true, "✅ 本账号凭证与参数已保存（≤2 秒热生效）")
            return
        }

        Task {
            do {
                let c = FnOSClient(config: cfg, accountID: accountID)
                try await c.login()
                NSFileProviderManager.add(domainFor(account: record)) { error in
                    DispatchQueue.main.async {
                        if let error {
                            completion(false, "注册失败: \(error.localizedDescription)")
                        } else {
                            record.enabled = true
                            upsertAccountRecord(record)
                            DispatchQueue.global().async { AccountStore.refreshMountMap() }
                            completion(true, displayChanged ? "✅ 已原地更新域显示名并启用挂载（「\(record.displayName)」）" : "✅ 已启用该账号挂载（「\(record.displayName)」）")
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    completion(false, "连接失败（配置已保存）: \(error.localizedDescription)")
                }
            }
        }
    }

    @objc func connect(_ sender: Any?) {
        settingsWC?.connectSelectedAccount()
    }

    @objc func disconnect(_ sender: Any?) {
        let target = settingsWC?.selectedAccountID ?? defaultTargetAccountID()
        disableAccountDomain(accountID: target) { [weak self] error in
            DispatchQueue.main.async {
                self?.setStatus(error == nil ? "已卸载本账号挂载（保留账号）" : "卸载提示: \(error!.localizedDescription)", .secondaryLabelColor)
                self?.settingsWC?.reloadAccountsAndRender()
            }
        }
    }

    func setStatus(_ text: String, _ color: NSColor) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.setStatus(text, color) }
            return
        }
        statusLabel?.stringValue = text
        statusLabel?.textColor = color
    }
}

// MARK: - 入口

UserDefaults.standard.set(true, forKey: "ApplePersistenceIgnoreState")

if CommandLine.arguments.count > 1, !CommandLine.arguments.contains("--snapshot-settings") {
    runCLI(CommandLine.arguments)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
