# Change: rich-provider-settings（Provider 设置中心 v1）

## 背景与目标
飞牛/夸克两个宿主设置窗口仅有 4 个输入框或 1 个 Cookie 框，大量影响流式播放、缩略图与维护体验的参数硬编码在扩展与客户端内。本提案将经过验证的参数开放为原生 macOS 分组设置界面，并保证「所开放即生效」，不做无实现空壳开关。

## 范围与边界（v1）
1. 共享模型：`sources/Shared/ProviderSettings.swift` 编译进宿主与扩展；`FnOSConfig` / `QuarkConfig` 增加 `settings: ProviderSettings?`（可选字段，老 config.json 向后兼容；成员构造默认 nil 由解码器补默认值）。
2. 生效通道：宿主只更新 `config.settings`（保留磁盘最新凭证），原子写 `config.json`（0600）；扩展侧 `ProviderSettings.current` 采用 2 秒内存缓存读 `SharedConfig.load()?.settings`，无需改单例 client 引用即可热生效。
3. 宿主级参数：后台空闲退出（`resetIdleExitTimer`）、Spotlight 免物化名单（写扩展 bundle 的 `NSFileProviderExtensionNonMaterializingProcessNames` defaults）；夸克原地播放开关、播放器顺序、整文件下载并发/分块接宿主既有逻辑。
4. 本期不做：多账号域拆分与单例隔离（`ItemPathMap`/`QuarkPartialFetcher`/`tvstate.json` 按域隔离）、跨账号挂载，留待后续独立 openspec 提案。TV 扫码授权复用宿主 `QuarkTVClient`（其 saveState 已同步至 QL 与 FP 扩展容器），提供「重启扩展进程」按钮供凭证类改动立即生效。
5. 维护操作：reimportItems 重导入、释放本地缓存（evict 遍历）、打开挂载目录、导出诊断信息。

## 风险与降级
- 默认值与当前硬编码值完全一致（分片 2MB/64MB、上传 10MB、超时 60/30s、并发 4、缩略图上限 64MB、空闲退出 5 分钟），未修改配置的老用户行为零变化。
- `connect` 重建 Config 时必须携带既有 `settings`，防止重连抹掉参数。
- 降级路径：删除 `config.json` 中的 `settings` 键即回全部默认；设置窗口保留原 `connect`/`disconnect`/`hostField`/`cookieField` 绑定，不改动域标识与挂载名。
