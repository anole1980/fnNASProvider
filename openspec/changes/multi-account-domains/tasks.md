# Tasks: multi-account-domains

- [x] 1. 新增 `sources/Shared/AccountStore.swift`：`AccountInfo`/`MountMapEntry`、`accounts.json` 原子读写与 flock 保护、唯一显示名校验、`ensureLegacyMigration()` copy-only 迁移与 `mountmap.json` 刷新，加入 `build.sh` 宿主与扩展编译列表
- [x] 2. `SharedConfig` 支持 `appSupportDir` 与按账号路径读写（0600），default 账号保存时镜像 legacy 根 `config.json`
- [x] 3. `ProviderSettings` 增加 `GlobalSettings`/`GlobalSettingsStore` 与 `effective(_:global:)`，`ProviderSettingsStore` 改为按账号 2 秒缓存
- [x] 4. `FnOSClient` 支持 `settingsProvider` 注入并使用 `effectiveSettings`（分片超时、上传分块、请求超时与 session 默认超时）
- [x] 5. `CancelIPC` 重构为目录绑定的结构体并更新扩展与宿主全部调用点；扩展取消 watcher 跳过历史、刷新 watcher 过滤 60 秒内新请求
- [x] 6. `ItemPathMap` 开放 `init(fileURL:)`，扩展改用实例 `itemPathMap`（`accounts/<id>/itemmap.json`），default 写 rootmap 时镜像 legacy 根文件
- [x] 7. `FileProviderExtension` 所有可变共享状态改为域实例属性，`dirRefreshTask`/watcher/client 在 `invalidate()` 释放，`ensureClient` 实现 mtime ≤2s 节流热重载与 per-account settings 注入，本地 CloudStorage 刷新路径校验本域挂载
- [x] 8. 宿主 `main.swift` 实现按账号域 add/remove/备份式移除、`--account` CLI 参数、`--status` 多账号展示、按目标域唤醒刷新、按 `mountmap.json` 路由右键取消下载、全局 `idleExitMinutes` 空闲退出与启动迁移/挂载表刷新
- [x] 9. `SettingsUI.swift` 多账号侧边栏、账号 5 页签（凭证/显示名独立绑定、无 reimport/pkill）、账号管理卡片与添加账号模态登录测试流程、通用设置与脱敏诊断导出，并扩展快照输出 `tab0..4.png`/`accounts-manage.png`/`global.png`/`add-account-sheet.png`
- [x] 10. 运行 `bash build.sh`（含 codesign 验证）、`--snapshot-settings` 离屏快照与静态 grep 隔离检查确认全部通过
