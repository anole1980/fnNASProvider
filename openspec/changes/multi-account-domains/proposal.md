# Change: multi-account-domains（飞牛 FileProvider 多账号多域支持）

## 背景与目标
原飞牛 FileProvider 仅支持单个 NAS 账号：宿主固定一个 domain，扩展进程内大量 `static` 缓存、目录锚点、`ItemPathMap`、`rootmap` 与取消/刷新 IPC 队列混在扩展容器根目录。本提案将架构升级为「一账号一 `NSFileProviderDomain`」，并允许多个域实例共存在同一个扩展进程内而互不污染，同时对既有默认域平滑迁移、零远端破坏。

## 范围与边界
1. 账号模型与迁移：新增 `sources/Shared/AccountStore.swift`（宿主与扩展共同编译），定义 `AccountInfo`（`id`/`label`/`domainID`/`displayName`/`enabled`）与 `MountMapEntry`，`accounts.json` 持久化于扩展容器 `Application Support/FnNASProvider/`。`ensureLegacyMigration()` 使用 `flock` 跨进程互斥、copy-only 幂等迁移：旧 `config.json`、`itemmap.json`、`tracked-dirs.json`、`DownloadControl/rootmap.json` 复制到 `accounts/default/`（队列 jsonl 新建空文件），绝不移动或删除旧文件。
2. 配置与设置隔离：`SharedConfig` 增加 `appSupportDir`、`accountDir(_:)`、`configPath(accountID:)`、`load(accountID:)`、`save(_:accountID:)`（原子写 + 0600；default 账号同步镜像根 `config.json` 兼容外部旧工具）。全局参数 `playerOrder`/`spotlightNoMat`/`idleExitMinutes` 收归 `global-settings.json`（`GlobalSettingsStore`），账号有效设置经 `ProviderSettings.effective` 合并；`ProviderSettingsStore` 改为按账号 2 秒缓存。
3. 扩展实例级隔离与热重载：`FileProviderExtension` 在 `init(domain:)` 中解析并固定 `accountID`，把元数据 `cache`/`userHomePaths`、目录同步 `dirStates`/`dirAnchorSeq`/`dirRefreshTask`、工作集 `wsStore`/`wsVersion`/`wsDeltas`/`warmUpDone`、缩略图档位偏好、尺寸自愈节流与 `refreshSeenIDs` 全部改为实例属性；`ItemPathMap` 改为实例级（`accounts/<id>/itemmap.json`）；`CancelIPC` 改为绑定目录的结构体（`accounts/<id>/DownloadControl/`），所有 signal 仅作用于 `self.domain`。`ensureClient` 按账号加载配置并检测 `config.json` mtime（≤2 秒节流）自动热重登新客户端，凭证修改无需 pkill 共享扩展进程；`invalidate()` 取消本实例轮询与 watcher 并释放 client。取消 watcher 初次从文件末尾起读，刷新 watcher 从头读取并按 ≤60s 年龄与实例内去重过滤。
4. 宿主域生命周期与 CLI：`connect`/`enable`/`disable`/`remove` 全部收敛到单个目标账号域（`NSFileProviderManager.add/remove` 绝不批量遍历删除前缀域）。`disconnect`/`--disable` 仅卸载挂载保留账号；UI `移除账号…` 二次确认后仅移除该账号域并把本地目录移入 `RemovedAccounts/<id>-<timestamp>` 备份。`--account <id或备注>` 支持 `--configure`/`--enable`/`--disable`/`--status`/`--test-list`/`--refresh`/`--evict`/`--test-thumb`/`--signal` 等；`--status` 输出全部账号与实时注册域。宿主维护 `mountmap.json` 供服务右键「取消下载」按最长挂载路径前缀路由到对应账号的 `inflight.json` 与 `cancel-requests.jsonl`；右键刷新也只入队并 signal 目标账号域。
5. 设置中心 UI：`SettingsWindowController` 升级为 1040x700 多账号侧边栏（账号列表 + 当前账号 5 个设置页签 + 账号管理 + 通用设置 + 底部「＋ 添加账号」）。添加账号采用模态窗口（自动建议挂载显示名、可勾选沿用传输/缩略图参数、先只读测试登录再建域）。所有挂载显示名做非空、无 `/`/`:`、跨账号唯一校验。移除旧「重新导入全部条目」与「重启扩展进程 pkill」入口，替换为按域 `signalEnumerator` 与配置热重载。通用设置页支持全局参数、跨账号分片/缩略图参数同步与密码脱敏诊断导出。`--snapshot-settings` 额外输出 `accounts-manage.png`、`global.png`、`add-account-sheet.png`。

## 风险与降级
- 旧版外部测试工具读取根 `config.json` 与根 `DownloadControl/rootmap.json`：default 账号保存配置和扩展写 rootmap 时会同步镜像一份到旧路径（新逻辑只读账号目录）。
- 迁移只复制不删除，账号目录不跨账号串读；legacy `domainID` 与 `displayName` 保持系统现有值不变。若新账号挂载显示名修改且已注册，仅移除并重建该账号自己的域（保持其 `domainID` 不变），不动其他域。
- 快照模式只运行 copy-only 迁移与只读域查询（`getDomains`/`getUserVisibleURL`），绝不调用 add/remove/signal/reimport/pkill/连接远端。
