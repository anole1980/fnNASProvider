# fnOS (飞牛NAS) Web 协议分析

> 在 `https://<nas-ip>:5667` (fnOS) 上实测验证，2026-12。
> 所有报错码见文末对照表。

## 1. 通道

| 通道 | 地址 | 说明 |
|---|---|---|
| WebSocket RPC | `wss://host:5667/websocket?type=main` | 文件管理主要操作（JSON 文本帧） |
| HTTP 下载 | `https://host:5667/download/<path>?t=…&sign=…` | 需 `Cookie: fnos-token=<token>` |
| HTTP 上传 | `POST https://host:5667/upload` | 需 `Trim-*` 请求头 |

nginx 侧路由：`/websocket`、`/upload`（trim_upload_srv）、`/download`（download_auth on）、`/v/api/v1/*`（intl 登录 REST）、`/cgi`。

## 2. 登录（WS，RSA + AES 混合加密）

1. 获取公钥：
   `{"req":"util.crypto.getRSAPub","reqid":"<24位hex>"}` → `{"pub":"-----BEGIN PUBLIC KEY…","si":"<si>"}`
2. 生成：
   - `key_str`：32 个 ASCII 随机字符 `[0-9a-zA-Z]`（直接作为 **AES-256 key 的 32 字节**）
   - `iv`：16 字节随机
3. 组装登录 payload（紧凑 JSON，字段顺序如下）：

```json
{"req":"user.login","reqid":"<reqid>","user":"<user>","password":"<pwd>",
 "deviceType":"Browser","deviceName":"macOS-xxx","stay":true,"si":"<si>"}
```

4. AES-256-CBC + PKCS7 加密 payload；RSA **PKCS1v15** 加密 `key_str`（注意：加密的是字符串本身，非原始字节）。
5. 发送：

```json
{"req":"encrypted","iv":"<b64(iv)>","rsa":"<b64(rsa_key)>","aes":"<b64(cipher)>"}
```

6. 成功响应：

```json
{"uid":1000,"admin":true,"token":"…","longToken":"…","machineId":"…",
 "secret":"<b64>","result":"succ","reqid":"<reqid>"}
```

7. `secret` 用同一组 AES key/iv 解密（PKCS7 去填充）→ 得到 `secret_raw`（原始字节，**HMAC key**）。
   `base64(secret_raw)` 即浏览器存 localStorage 的 `fnos-Secret`。

失败：`131072` 用户名或密码错误；开启了 2FA 的账号走 `user.2fa.loginVerify`（未实测）。

## 3. 签名 RPC（登录后所有 `file.*` 调用）

```
payload = 紧凑 JSON：{"req":"file.ls","reqid":"<reqid>", ...参数}
sign    = base64(HMAC-SHA256(payload_utf8, secret_raw))
发送    = sign + payload   （签名直接拼在 JSON 前面，无分隔符）
```

响应按 `reqid` 匹配：`{"result":"succ",...}` 或 `{"errno":N,"result":"fail"}`。

心跳：60s 发 `{"req":"ping"}` → `{"res":"pong"}`。

## 4. 文件 RPC

路径格式：`vol{存储id}/{uid}/<相对路径>`。用户根目录 `path=null`，
根下条目带 `v` 字段（存储 id），据此拼出完整前缀（实测 uid=1000 → `vol3/1000/...`）。

| 命令 | 参数 | 响应 |
|---|---|---|
| `file.ls` | `{path: null\|"vol3/1000/x"}` | `{files:[{name,size,mtim,btim,dir:1,v}], uver}` |
| `file.mkdir` | `{path}` | 已存在 → 4102 |
| `file.rm` | `{files:[...], moveToTrashbin:bool}` | |
| `file.rename` | `{path, newName}`（`newName` 仅名称不含路径；文件和文件夹均实测支持，同步生效） | `{result:"succ"}`；源路径不存在 → 4100 |
| `file.mv` | `{files:[...], pathTo:目标目录, overwrite, details:{name,dir,count}}` | 异步任务；`pathTo` 是目标**父目录**，移动后路径为 `pathTo/<原名>`。同卷目录移动实测约 70ms 落盘，连续“移动→改名”建议先轮询 `pathTo/<原名>` 出现再 rename |
| `file.cp` | 同 mv | 异步任务 |
| `file.prop` | `{files:[...]}` | `{prop:[{...}]}` |
| `file.download` | `{files:[...]}` | `{download:[{uri:"/download/vol3/1000/x?t=…&sign=…"}]}` |
| `file.checkUpload` | `{size, path:完整目标路径, overwrite}` | `{uploadName:"x.~#0", from?:断点}` |

文件条目字段：`name`、`size`、`mtim`（mtime epoch s）、`btim`、`dir:1`（目录）、`v`（仅用户根）。

## 5. 下载

1. RPC `file.download` 拿 `uri`（服务端已签名，有效期短）。
2. `GET https://host:5667<uri>` + `Cookie: fnos-token=<token>`。
   不带 cookie → 403。uri 的 query 原样透传即可（服务端返回时已含 %2B 等编码时不要二次编码）。

多文件打包下载：`POST /multiple-download` `{token, paths, downloadLimit, noZipWhenSingleFile, zipFileName}` → `{token}` → `GET /multiple-download?token=…`（zip 流）。

## 6. 上传

流程（与网页版一致）：

1. RPC `file.checkUpload {size, path:"vol3/1000/xxx", overwrite:true}`
   → `{uploadName:"xxx.~#0"}`（临时名）；大文件 (>20MB) 返回 `from` 断点偏移。
2. 分块 POST（实测确认的语义）：

   - **第一块**：`Trim-Path = <目录>/<uploadName>`（临时路径），`Trim-From: 0`。
     服务端把内容直接写入最终文件，并留下 `X.~#0`（0 字节标记）。
   - **后续块**：`Trim-Path = <最终目标路径>`，`Trim-From = <字节偏移>`，
     body 只含该偏移起的剩余字节。服务端在最终文件上按偏移写入（实测任意偏移有效，
     内容校验通过）。
   - 注意：后续块若继续用临时路径会 404；`from>0` 时必须用最终路径。
   - 完成后残留 `X.~#0` 标记（0 字节），需用 `file.rm` 清理（`X.~#1` 为旧会话分片残留，一并清理）。

请求头：

```
Content-Type: multipart/form-data; boundary=trim-upload-file
Trim-Path:    <percent编码后的目标路径（第一块用临时路径，后续用最终路径）>
Trim-From:    <字节偏移>
Trim-Overwrite: true|false
Trim-Mtim:    <文件 mtime 秒>
Trim-Token:   <登录 token>      （与 cookie fnos-token 同值）
Trim-Sign:    <base64(HMAC-SHA256(Trim-Path 原文, secret_raw))>
```

multipart body：boundary 必须是 `trim-upload-file`，字段名 `trim-upload-file`。

错误码：403 无权限/token 错、404 续传目标不存在（临时路径状态失效）、
497 路径非法、498 同名目录冲突、499 路径过长、
500 内部错误、596 配额超限、597 空间不足、598 IO 错、599 token 服务错误。

> 注意：`Trim-Path`/`Trim-Sign` 中使用的编码必须与签名时一致（网页用 `encodeURI`；
> 需自行保证两者对同一字符串计算）。实测：空格→%20、#→%23 后再签名即可通过。

## 6.1 下载断点（Range）

`GET /download/...`（带 `Cookie: fnos-token`）完整支持 HTTP Range：

- `Range: bytes=0-99` → `206` + `Content-Range: bytes 0-99/<total>`
- `Range: bytes=-100`（后缀范围）→ `206`

客户端断点续传：按已收字节数发 `Range: bytes=<offset>-`，追加写入本地文件即可。

## 6.2 缩略图与媒体元数据

（从主 SPA bundle `fnnas_index.js` 的 `NY` 枚举逆向；/v/ 前端的 `sys/rimg`
在本机固件返回 501，不可用）

```
GET /thumb/getIcon?path=<volX/uid/...>&size=list|medium|big&token=<fnos-token>
GET /thumb/getImageMeta?path=...&token=...     → {"code":0,"data":{EXIF...}}
GET /thumb/getVideoMeta?path=...&token=...     → {"code":1,"msg":"file type is not support"}（非视频）
```

- 无需 authx 签名，token 作查询参数即可
- `small` 档本机固件常返回 404；`list`≈15KB / `medium`≈100KB / `big`≈1MB（原图级别）
- 各档位是否生成因文件而异：实测部分 4K 视频 `list`/`small` 404 但 `big`/`medium` 200，也有文件四档全 404（NAS 尚未生成）。因此客户端必须按偏好顺序遍历**全部候选档位**回退（记住的成功档位只能提到队首，绝不能只试单档），且 `fetchThumbnails` 返回 nil 会被系统按 `contentVersion` 负缓存，修复后需递增 `thumbGen`（当前 `g3`）刷新缓存。
- 返回 PNG；非图片类型返回错误状态码

## 7. 其它 REST（`/v/api/v1/*`，intl 快速登录页使用）

- `POST /v/api/v1/login` `{user,password,stay}` → `{"msg":"Password Incorrect","code":-15}` 等
- 需要请求头 `authx: nonce=<6位>&timestamp=<ms>&sign=<md5(SECRET_path_nonce_ts_md5(body)_"">`
  其中 `SECRET = NDzZTVxnRKP8Z0jXg1VAMonaG8akvh`（前端硬编码），`path` 为不带 host 的路径。
  sign = `md5([SECRET, path, nonce, timestamp, md5(body), "api-key"].join("_"))`。

## 8. 错误码对照（部分）

| errno | 含义 |
|---|---|
| 4100 | 文件或目录不存在 |
| 4101 | 无效的文件名或路径 |
| 4102 | 文件或目录已存在 |
| 4121 | 文件系统只读 |
| 4224 | 没有登录 |
| 4352 | 权限不足 |
| 8192 | 参数错误 |
| 131072 | 用户名或密码错误 |
| 65534 | 验签失败 |
| 65535 | 未知错误 |

## 9. 实测脚本

`/tmp/fnos_probe.py`、`/tmp/fnos_lib.py`（Python 原型，WS 登录 + 签名 + ls/download/upload/rm 全链路通过）。

## 10. FN ID / FN Connect（2026-12-31 实测）

- 定位：`POST https://fnos.net/api/v1/fn/con`，紧凑 JSON `{"fnId":"..."}`。
  请求头：`authx: nonce=<6位>&timestamp=<ms>&sign=<MD5(prefix_/api/v1/fn/con_nonce_ts_md5(body)_apiKey)>`（prefix/apiKey 同第 7 节），`fn-sign` 为 ``SHA256("trim_connect`<fnId>`<ts>`anna")``（字符串内含反引号，`<fnId>` 与 `<ts>` 为占位），以及 `Origin: https://fnos.net`、`Referer: https://fnos.net/<fnId>/`。
- 返回 `data`：`fn`（中转域名数组，如 `xxx.5ddd.com`）、`ipv4`（局域网 IP）、`publicIpv4`/`publicIpv6`、`ddns`、`port.httpsPort`（NAS 直连端口，通常 5667）。
- **中转地址固定 `https://<fnHost>`（443 端口），绝不拼 `httpsPort`**；WSS 为 `wss://<fnHost>/websocket?type=main`，建议带 `Origin`/`Referer` 头。中转直连返回 HTTP 200（非 302），WS 登录/HMAC 签名 RPC/HTTP Range（`Cookie: fnos-token=<token>`）与直连完全一致。`https://fnos.net/<fnId>/api/...` **不是** API 代理。
- 轻量存活探测：`GET https://<候选>/trimcon` → HTTP 200 且空 body（直连与中转一致）。
- 客户端策略（`FNConnectResolver` + `FnOSClient`）：配置 `fnId` 非空即 FN ID 模式；按 **局域网直连 > 公网/DDNS 直连 > 中转** 并发 `/trimcon` 探测后依序尝试登录（直连探测绕过系统代理），用登录返回的 `machineId` 与 `fnconnect-cache.json` 首次记录比对防止串到同网段别的 NAS；处于中转时每 45s 空闲（无传输且无 pending RPC）复查局域网并自动回切；状态写 `accounts/<id>/channel-status.json` sidecar，不改 `config.json` mtime。
- 调试环境变量：`FNCONNECT_FORCE_RELAY=1` 强制只走中转。宿主 CLI 只读验证：`FnNAS --probe-fnconnect <fnId>`（复用 `--account` 凭据，不改配置）。

## 11. 缩略图与 createItem 磁盘导入契约（2026-12-27 实测）

- `/thumb/getIcon` 各档位生成情况因文件而异（实测同一批文件 `list`/`small` 404 但 `big`/`medium` 200，另有文件仅 `list` 1.2KB 存在）。`fetchThumbData` 必须遍历完整候选档位回退，`thumbPreferredQuality` 只能提到队首不能截断为单元素列表；`fetchThumbnails` 回传 nil 会被系统按 `contentVersion` 负缓存，清缓存优先用 `qlmanage -r cache` 并重启 `ThumbnailsAgent`/`quicklookd`——**不要**全量递增 `thumbGen`/`metaGen`，否则数千已挂载条目 `contentVersion`/`metadataVersion` 与磁盘 VFS 快照版本不一致，触发大面积 `itemChangedDuringPropagation` 与 `disk <-> FSSnapshot` 不一致（FPCK 实测 6074/6213 报错）。
- 调 `NSFileProviderManager` 前若系统域能力缓存异常（只走本地分片不调 `fetchThumbnails`），重启 `fileproviderd` 可恢复域级会话协商。
- `file.ls` 非根列表项 JSON **不含 `v` 字段**，只有根列表项含 `v`（卷号）与 `uid`；非根路径必须沿用父路径前缀，绝不能用 `vol\(v)` 重拼。NAS 对不存在的目录路径 `file.ls` 返回空列表而不报错，空结果不等于网络失败。
- 飞牛回收站**按卷隔离**：`file.rm(moveToTrashbin=true)` 把 `volX/1000/.../foo` 移入**该卷**的 `volX/1000/.@#local/trash/foo`（平铺，同名冲突加 `.~#N` 后缀，子目录名为原被删目录名、内部结构保留），不会跨卷汇总。`trashContainer` 枚举必须聚合所有卷的 `volX/{uid}/.@#local/trash`，落点校验必须列源文件所在卷的 trash 目录找新出现的条目，不能写死某一卷或假定无 `.~#N` 后缀。若同一文件在多个卷的回收站里同名，`trash` 聚合视图会出现同名项（Finder 会自动显示为 `xxx 2` 消歧，属正常现象）。
- macOS 废纸篓显示（2026-12-30 实测）：复制式扩展（`syncTrash`）里 fileproviderd 不会响应 `signalEnumerator(for: .trashContainer)` 去全量枚举 `.trashContainer`，而是**从工作集事件流（`.workingSet` 的 `fetch-event-stream`）中 `parentItemIdentifier == .trashContainer` 的条目**同步废纸篓内容。因此必须让轮询/手动刷新枚举各卷 NAS 回收站并把结果喂进 `wsStore`。同时 `applyWorkingSetChanges` 去重不能只比 `itemVersion`（移入回收站后 mtime/size/name 不变会导致版本号相同），还必须比较 `parentItemIdentifier` 和 `remotePath`，否则 `wsStore` 残留旧路径/旧父目录，会被旧目录快照对账当作 `didDeleteItems` 上报，把刚进废纸篓 4 秒的文件从系统废纸篓抹掉。另：从外部终端进程调 `signalEnumerator(for: .trashContainer)` 会触发 TCC 完全磁盘访问（`kTCCServiceSystemPolicyAllFiles`）检查，无 FDA 权限的终端会被拒（Cocoa 257）。
- NAS 上不同卷可能存在同名目录（如 `vol1/1000/nextcloud` 与 `vol3/1000/nextcloud`），聚合根视图下 `ItemPathMap` 的父映射可能落到同名但不同卷的目录。`createItem` 必须区分 `mayAlreadyExist`（`NSFileProviderCreateItemMayAlreadyExist = 1 << 0`）或 `itemIdentifier` 以 `__fp/fs/` 开头的**系统磁盘导入/重放请求**：此类请求**严禁在 NAS 上执行任何写操作（mkdir/upload/move/rename/remove，含 `url != nil` 分支）**——旧版在 `reimport` 磁盘导入时曾把本地缓存副本 upload 到错误 `vol` 目录并 `mkdir` 带消歧显示名的伪目录（如 `vol3/1000/Videos (vol1)`），与真实目录撞名产生 `Videos (vol1) 2` 等大量重复目录。重放请求只读按候选父目录 `c.list` 匹配远端条目；匹配不到按苹果官方头文件规范返回 **`(nil, [], false, nil)`（item 为 nil 且不报错）**——系统视为“拒绝导入”直接收敛，不要回 `noSuchItem` 或 `serverUnreachable` 等 error（error 会触发无限退避重试并堵死 `materialize` 队列）。`modifyItem` 收到 `mayAlreadyExist` 时同理只读返回，不做远端改名/移动/上传。另外 `file.ls` 对空目录返回 `result: succ` 且**不含 `files` 字段**（`list` 返回 `[]` 不代表目录不存在，排查须用 `file.prop` 的 `btim`/`size` 判断目录创建时间与子项数 `size-2`）。
