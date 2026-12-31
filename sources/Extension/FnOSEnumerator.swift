import Foundation
import FileProvider

final class FnOSEnumerator: NSObject, NSFileProviderEnumerator {
    private let containerID: NSFileProviderItemIdentifier
    private let provider: FileProviderExtension

    init(containerItemIdentifier: NSFileProviderItemIdentifier, provider: FileProviderExtension) {
        self.containerID = containerItemIdentifier
        self.provider = provider
        super.init()
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        if containerID == .workingSet {
            let current = provider.workingSetItems()
            if !current.isEmpty {
                observer.didEnumerate(current)
                observer.finishEnumerating(upTo: nil)
            } else {
                // 新扩展进程首轮工作集枚举先拉一次根目录填充，避免向系统上报空工作集引发重置
                Task {
                    _ = try? await provider.enumerate(containerID: .rootContainer)
                    observer.didEnumerate(provider.workingSetItems())
                    observer.finishEnumerating(upTo: nil)
                }
            }
            return
        }
        Task {
            do {
                let items = try await provider.enumerate(containerID: containerID)
                observer.didEnumerate(items)
                observer.finishEnumerating(upTo: nil)
            } catch {
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        if containerID == .workingSet {
            switch provider.workingSetChanges(from: anchor) {
            case .success(let (updates, deletions, newAnchor)):
                observer.didUpdate(updates)
                if !deletions.isEmpty {
                    observer.didDeleteItems(withIdentifiers: deletions)
                }
                observer.finishEnumeratingChanges(upTo: newAnchor, moreComing: false)
            case .failure(let error):
                observer.finishEnumeratingWithError(error)
            }
            return
        }
        // 目录锚点匹配则报告无变化；后台轮询推进锚点（或旧静态锚点）后主动过期，
        // 让系统回退全量 enumerateItems 重对账目录，清理外部删除/改名产生的脏条目。
        Task {
            await provider.reconcileChangesRemotely(containerID: containerID)
            if provider.isDirectoryAnchorCurrent(containerID, anchor: anchor) {
                observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
            } else {
                observer.finishEnumeratingWithError(NSError(domain: NSFileProviderErrorDomain,
                                                            code: NSFileProviderError.syncAnchorExpired.rawValue))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        if containerID == .workingSet {
            completionHandler(provider.workingSetAnchor())
        } else {
            completionHandler(provider.directorySyncAnchor(for: containerID))
        }
    }

    func item(for identifier: NSFileProviderItemIdentifier,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) {
        // 走 resolveItem：冷缓存时查父目录真值，绝不回传 size=0 + epoch 的 placeholder
        // （placeholder 一旦回传会被 fileproviderd 钉死 documentSize）
        Task {
            do {
                completionHandler(try await provider.resolveItemPublic(identifier), nil)
            } catch {
                completionHandler(nil, error)
            }
        }
    }
}

enum FnOSErrors {
    static let invalidState = NSError(domain: NSFileProviderErrorDomain,
                                      code: NSFileProviderError.noSuchItem.rawValue,
                                      userInfo: [NSLocalizedDescriptionKey: "Provider 状态异常"])
    static func noSuchItem(_ msg: String? = nil) -> NSError {
        NSError(domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.noSuchItem.rawValue,
                userInfo: [NSLocalizedDescriptionKey: msg ?? "条目不存在"])
    }
    static func notAuthenticated() -> NSError {
        NSError(domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.notAuthenticated.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "未登录，请在 FnNAS 应用中重新配置"])
    }
    static func serverUnreachable(_ msg: String) -> NSError {
        NSError(domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.serverUnreachable.rawValue,
                userInfo: [NSLocalizedDescriptionKey: msg])
    }

    /// fileproviderd 只接受 NSFileProviderErrorDomain / NSCocoaErrorDomain 等标准域；
    /// 原样回传 FnOSError 会被判为 unsupported error（Cocoa 4101），掩盖真实错误并卡死同步队列
    static func map(_ error: Error) -> Error {
        let ns = error as NSError
        if error is CancellationError || ns.code == NSURLErrorCancelled {
            return NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError,
                           userInfo: [NSLocalizedDescriptionKey: "操作已取消"])
        }
        if let f = error as? FnOSError {
            switch f {
            case .remoteError(let code, _) where code == 4100:
                return noSuchItem(f.errorDescription)
            case .remoteError(let code, _) where code == 4101:
                return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteInvalidFileNameError,
                               userInfo: [NSLocalizedDescriptionKey: f.errorDescription ?? "文件名无效"])
            case .remoteError(let code, _) where code == 4102:
                return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteFileExistsError,
                               userInfo: [NSLocalizedDescriptionKey: f.errorDescription ?? "同名文件已存在"])
            case .remoteError(let code, _) where code == 4352:
                return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError,
                               userInfo: [NSLocalizedDescriptionKey: f.errorDescription ?? "权限不足"])
            default:
                if f.isAuthError { return notAuthenticated() }
                return serverUnreachable(f.errorDescription ?? "远端操作失败")
            }
        }
        if ns.domain == NSFileProviderErrorDomain || ns.domain == NSCocoaErrorDomain {
            return error
        }
        if ns.domain == NSURLErrorDomain {
            return serverUnreachable("网络请求失败: \(ns.localizedDescription)")
        }
        return serverUnreachable(error.localizedDescription)
    }
}
