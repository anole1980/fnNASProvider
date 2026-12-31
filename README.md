# FnNASProvider — 飞牛NAS Finder 集成

通过 macOS File Provider 扩展，把飞牛 fnOS 的文件直接挂载到 Finder，像本地文件夹一样浏览、上传、下载。

## 使用

```bash
./build.sh                 # 构建 → build/FnNAS.app（swiftc 直编 + ad-hoc 签名）
cp -R build/FnNAS.app /Applications/
open -gj /Applications/FnNAS.app   # 启动宿主一次（ad-hoc 签名请勿用 lsregister 强注册）
pluginkit -a /Applications/FnNAS.app/Contents/PlugIns/FnNASFileProvider.appex   # 注册扩展
# 重装替换扩展后：先 pluginkit -r <appex路径> 再 pluginkit -a <appex路径>

/Applications/FnNAS.app/Contents/MacOS/FnNAS --configure <host> <port> <user> <password>
/Applications/FnNAS.app/Contents/MacOS/FnNAS --enable       # 注册 Finder 集成
/Applications/FnNAS.app/Contents/MacOS/FnNAS --status
/Applications/FnNAS.app/Contents/MacOS/FnNAS --disable      # 移除集成
/Applications/FnNAS.app/Contents/MacOS/FnNAS --test-list [path]   # 诊断：直连列目录
/Applications/FnNAS.app/Contents/MacOS/FnNAS                # 打开 GUI 配置窗口
```

挂载点：`~/Library/CloudStorage/FnNAS-飞牛NAS(<host>)`（域显示名默认为「飞牛NAS (<host>)」）。
支持多账号：CLI 追加 `--account <id或备注>` 可为不同飞牛服务器/账号分别注册独立 Finder 域，也可用 GUI 的账号管理界面添加。

## 实现结构

```
sources/
  Shared/FnOSClient.swift      # 协议客户端（WS RPC 登录/签名 + HTTP 下载/上传）
  Shared/SharedConfig.swift    # 宿主与扩展共享的配置（密码存于扩展容器，权限 0600）
  Host/main.swift              # 宿主 App（AppKit GUI + CLI，负责注册 domain）
  Extension/FnOSItem.swift     # NSFileProviderItem（identifier = base64url(远端路径)）
  Extension/FnOSEnumerator.swift
  Extension/FileProviderExtension.swift  # NSFileProviderReplicatedExtension
docs/PROTOCOL.md               # fnOS Web 协议逆向文档
build.sh                       # swiftc 直编 + 手工组装 .app/.appex + ad-hoc 签名
```

## 已验证功能

- 目录枚举（含多存储卷 vol1/vol3/vol4）
- 按需下载（打开文件时拉取，系统缓存管理）
- 上传（Finder 拷贝进挂载点 → checkUpload + 分块上传）
- **分块上传 + 断点续传**：10MB 分块，第一块走临时路径、后续块带 `Trim-From`
  偏移走最终路径；块失败时按远端实际大小自动续传（最多重试 5 次），
  完成后自动清理服务端 `~#N` 分片残留。25MB 文件经挂载点上传 md5 校验一致。
- **下载 Range**：服务端完整支持 HTTP Range（206 + Content-Range，含后缀范围），
  客户端 `download(resumeFrom:)` 支持从断点追加续传
- **缩略图**：Finder 图标视图显示图片缩略图（fnOS `/thumb/getIcon` 端点，
  list/medium/big 三档质量按请求尺寸自动选择，服务端校验 PNG/JPEG/GIF/WebP 魔数）
- **Spotlight 索引**：实现工作集（workingSet）枚举 + 同步锚点增量推送，
  扩展启动时对用户目录做两级浅遍历预热（上限 3000 项）；NAS 文件可直接用
  Spotlight / mdfind 按名搜索（全文索引仅覆盖已打开过的文件）
- **废纸篓**：Finder 的「移到废纸篓」→ NAS 回收站（`volX/uid/.@#local/trash`），
  Finder 废纸篓里能看到 NAS 回收站内容，从中删除则彻底删除，支持「放回原处」
- 新建文件夹、重命名、删除、移动
- 自签名 HTTPS 放行、会话失效自动重登

## 关键实现点（踩坑记录）

1. **appex 入口**：macOS 的 FileProvider 扩展必须以 `_NSExtensionMain` 为入口
   （`swiftc -parse-as-library ... -Xlinker -e -Xlinker _NSExtensionMain -lextension`），
   自带 `main.swift` + `dispatchMain()` 会启动但无法响应枚举。
2. **Principal class**：Info.plist 的 `NSExtensionPrincipalClass` 需要 `@objc(类名)` 显式暴露。
3. **NSFileProviderItem 必填字段**：缺 `contentType`（UTType 非可选）或 `itemVersion`
   （Data 类型的 contentVersion/metadataVersion）会让 fileproviderd 直接 assert 崩溃。
4. **pluginkit 发现**：装到 /Applications 后需要 `pluginkit -a <appex>` 显式注册一次。
5. **协议**：见 docs/PROTOCOL.md（RSA+AES 混合登录、HMAC-SHA256 签名、
   Trim-* 上传头、fnos-token Cookie 下载）。

## 已知限制

- 增量同步锚点是静态的（修改 NAS 文件后需重新打开目录刷新；工作集变更通过 signalEnumerator 推送）
- Spotlight 全文索引仅覆盖已打开（materialized）的文件；元数据索引覆盖工作集
  （浏览过的目录 + 启动时两级预热，上限 3000 项）
- 密码明文存于本机配置目录（账号级 `accounts/<id>/config.json` 及兼容镜像的根级 `config.json`，权限 0600，仅适合可信个人 Mac）

## 环境与依赖

- macOS（`Info.plist` 最低版本 12.0；建议在近期 macOS 版本上使用）+ Xcode Command Line Tools（`swiftc`）
- 不依赖 Xcode 工程或第三方 Swift 包；Bundle ID 为 `com.guobin.fnnas*`，若与他人冲突可自行全局替换后重签
- 签名默认使用 ad-hoc（`codesign --sign -`），不需要 Apple Developer 付费证书；若改用开发者证书签名，请同步配置 `entitlements/` 与 App Group

## 免责声明与许可证

本项目为非官方第三方实现，使用逆向分析的 fnOS Web 私有协议，与飞牛官方无关。协议变更可能导致部分功能失效，请自行承担使用风险，重要数据请保留独立备份。图标候选目录中部分方案包含飞牛品牌元素，仅作个人本地标识参考，商标归原权利人所有。

基于 [MIT License](LICENSE) 开源。
