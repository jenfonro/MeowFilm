# Runtime HTTP v1

`@meowfilm/runtime-bridge@0.2.0` 提供标准 Node HTTP server、JSON 保真编解码、HTTP 请求生命周期、共享上游 HTTP 传输、SSE 快照流、纯 JS NFKC、网盘分享解析与媒体清单纯函数；业务路由由 `apps/runtime` 装配。iOS 与 Windows 均使用相同公开契约及原生 HTTP 客户端；Windows 的私密启动和 HTTP 消费者见[Windows 接入](../windows/app-runtime.md)。

## 会话与公共入口

`apps/runtime/entry.mjs` 导出 `assembleAppModules(config)` 与 `createAppRuntime(config)`。App 启动方提供生命周期 `sessionId`（UUID）及应用专用 `dataRoot`；各持久化业务 owner 分别管理自己的私有目录。`createAppRuntime` 返回 `{start(),rebind(),close(),baseUrl}`。生命周期 session 由启动方持有，作为运行代次和处理器上下文，不作为 HTTP 访问凭据。调用方持有会话存活句柄并负责终止时调用 `close()`；一次 HTTP keep-alive 断开不代表整个会话结束。关闭时先排空 HTTP 请求，再按三段逆序关闭模块：Stage 1 为 `film`／`music-platform`，Stage 2 为 `music`／`cat`／`source`／`sync`（确保 `film` 在 Stage 1 退播刷盘后再排空关闭 `sync`），Stage 3 为 `pan`／`tmdb`／`douban`／`netease`。

监听系统分配的回环端口，返回的 `baseUrl` 使用本机 `http://127.0.0.1:<port>`。普通调用不携带启动密钥或 session 凭据。服务端严格校验 `Host` 与实际 loopback 监听端口；不以 Host/Origin 作为跨域授权机制。Windows 控制面可选要求 `X-Meow-Session-Token`，仅保护运行器控制请求，不改变业务模块认证。共享传输登记本实例监听端口并以 `registerProtectedPort`／`unregisterProtectedPort` 生命周期维护；`isProtectedSelfUrl` 阻止上游请求回连自身控制端口，其他 LAN、私网与自托管来源仍可访问。

调用方可传 `X-Meow-Request-Id: <UUID>`，缺失时由服务端生成，响应通过同名头回传。内部单调序号用于请求归属，HTTP ID 不是授权凭据。

## 路由与 JSON

| HTTP 路由 | 输入 | 结果 |
| --- | --- | --- |
| `GET /v1/describe` | 无 body | `{protocol:"runtime.http.v1",product:"aggregate",modules:[{id,version,contract,methods}]}` |
| `POST /v1/{module}/{operation}` | `application/json`，body 即业务参数 | 业务值；`sources.list`、`library.invoke` 等是字面 operation 段 |
| `POST /v1/settings/changed` | `{block, ...details}`（字段见下文），仅显式注入 `settingsChanged` 的装配提供 | `{notified:true}`；重读已保存配置，不提交设置值 |
| `POST /v1/close` | `{}` | 停止全部模块、取消其他交换并等待实际排空，成功值为 `{closed:true,cleanupComplete:true}` |

设置通知由原生客户端通过 HTTP 发送，不传设置值或凭据；对应运行器 owner 直接读取共享 SQLite，具体格式与生效边界见下文。

成功统一 `{ok:true,contract,value}`，失败统一 `{ok:false,contract,code}`。只读取信封实际所需成员，不因额外字段拒绝响应。value 是直接对象、数组、标量或 null，不是另一份序列化 JSON。iOS／Windows 正式 App 按 `music@0.8.0/music.script.v3`、`cat@0.2.0/cat.script.v2`、`source@0.3.0/source.runtime.v2`、`pan@0.1.0/pan.runtime.v1`、`tmdb@0.1.0/tmdb.data.v1`、`douban@0.1.0/douban.data.v1`、`film@0.1.0/film.playback.v1`、`netease@0.1.0/netease.token.v1`、`music-platform@0.1.0/music.platform.v1`、`sync@0.1.0/sync.runtime.v1` 的顺序精确装配十模块；元数据见[元数据契约](metadata-data.md)，影视会话与媒体见[影视播放契约](film-playback.md)，实时 token 见[网易订阅 token](netease-token.md)，共同音乐配方见[音乐平台](music-platform.md)，多端同步与多用户共享见[同步契约](../common/sync-multiuser.md)。

受信 Node 装配经公共 `apps/runtime/entry.mjs` 与 `@meowfilm/pan-runtime` 显式加入 [pan.runtime.v1](pan-runtime.md)，使用 `POST /v1/pan/{operation}`，并经 `@meowfilm/sync-runtime` 显式加入 `sync.runtime.v1`（`POST /v1/sync/{operation}`）；pan 与 sync 均不支持源码上传。双端平台握手确认应用实际依赖的十模块及其版本、契约和必要方法存在，缺项或同一所需模块的歧义身份仍失败；未使用的额外模块、方法与描述字段不阻断启动。

合法请求正文与成功业务值各自按现有 64 层 JSON 契约校验；调用器的位置参数列表和内部结果信封不占业务值深度。普通业务对象即使包含 `ok/value` 字段也不豁免计深，65 层仍拒绝。此格式边界不同于脚本执行的真实栈限制。

普通 JSON 没有总字节上限或大小分流；不增加正文摘要、压缩、加解密或预解析加工。请求与响应严格 UTF-8，业务 JSON 深度最多 64，支持不同码点序列的 Unicode 键并原样保留；重复键采用末值覆盖，不按未消费成员、Unicode 内容或数值范围拒绝整个业务值。纯 `@meowfilm/runtime-bridge/json` 入口提供 `parseJSONText/stringifyJSONValue/cloneJSONValue`，以同一 codec 和不透明数字载体保留会失真的整数、小数及指数值；Node 18、Node 24 与 QuickJS 不依赖新版 JSON API，原生端同样保留数字原材料和扩展成员。内存中的非有限 Number、循环、BigInt、getter 等不能无损序列化的非 JSON 值仍拒绝，实际数字运算在其消费者处解释。信封本身不挤占业务值的 64 层深度。源码保持非空、严格 UTF-8 及各协议 BOM 行为，不设字节配额；config/metadata 保留类型和 JSON 深度校验，不设独立字节上限。

解析不含潜在失真数字（≥16 位有效数字、负零、指数）的文本时，先按同一 66 层解析边界计深，再调用 `JSON.parse`；其余文本逐 token 解析并保留会失真的数字原文。

影视 `session.release` 只释放业务会话；`play.resolve` 返回标准 `play` 数据，非标 HLS／ClearKey CENC 清洗资源由 Node owner 内部管理并随失效／关闭排空，见[影视播放契约](film-playback.md)。底层 HTTP 分段读写属于标准流传输。媒体代理沿独立入口流式转发，不经控制 JSON 聚合。

## 启动控制通道

App 与 Node 的受信通道交换单行 UTF-8 JSON 配置 `{sessionId,dataRoot,debug?}` 与单行就绪结果 `{protocol:"runtime.http.v1",baseUrl}`，各行均以 `\n` 结束；通道不承载设置读取或凭据写回。Windows 每轮宿主生命周期启动独立 `node.exe` 与经过 PID 核对的 Named Pipe，单行配置入、单行就绪出，之后额外字节视为协议违规，EOF 排空退出。iOS 因进程内 `node_start` 仅单次初始化，在唯一持久 AF_UNIX 监督通道上按序承载单活跃会话；支持 `{op:"rebind",sessionId}` 原地端口 rebind，单会话失效时重建会话，单行配置入、单行就绪出，同进程重置或退出时经显式 `{op:"close",sessionId}` 帧等待该会话与 `storageHost` 物理排空确认 `{protocol:"runtime.http.v1",closed:true,sessionId}` 后再擦除或重建；iOS 启动描述符自 `node_start` 起由 Node 独占关闭，会话关闭期间监督通道保持存活。

收到就绪行后还须完成 `GET /v1/describe` 的 `runtime.http.v1` 与十个内置模块 id／version／contract 核对，才发布可用连接。双端冷启动等待首次尝试结算；数据库正常而运行器失败时仍进入主界面，以非阻塞通知报告，保留离线资源与显式恢复入口。

## 设置变更通知

设置存储与读写所有权见[共享 SQLite 契约](../common/settings-storage.md#共享设置直读与变更通知)。App 装配提供 `POST /v1/settings/changed`，使用 `runtime.http.v1` 信封，成功值为 `{notified:true}`；独立默认入口不装配该路由，不改变业务模块的 describe 方法清单。

请求为扁平 JSON 对象，必填 `block`，其余仅允许下表对应块的可选字段。未知 block、额外键、错误类型或非空标识符约束不满足均返回 `400 INVALID_REQUEST`。字段只描述变化目标，绝不携带设置值或凭据。普通 UI 保存给出具体目标；导入或手动通知省略细分字段时，在该块范围内读取并按实际差异更新。

| `block` | 可选字段 | 绑定行为 |
| --- | --- | --- |
| `cat.sources` | `sections?: ('port' \| 'providers' \| 'mappings' \| 'scripts')[]`；`scripts?: string[]`（非空 installationId）；`providers?: ('baidu' \| 'quark' \| 'uc' \| 'tianyi' \| 'yidong')[]` | 读取对应意图表／脚本，更新 `CatStorage.disk`；发布网关和路由屏障后调用 film 的 `settingsChanged(change)` 更新 `catEnabled` 与网盘接管；未变 Worker 不重启 |
| `pan.accounts` | `providers?: ('baidu' \| 'quark' \| 'uc' \| 'tianyi' \| 'yidong')[]`；`action?: 'replace' \| 'clear'` | 仅读取目标 provider，替换不可变账号快照；真实账号变更排空旧身份并以 `accountChanged` 联动 cat／film |
| `tmdb` | `fields?: ('apiBase' \| 'imageBase' \| 'apiKey' \| 'accessToken' \| 'language' \| 'region' \| 'includeAdult')[]` | 重读该设置行，发布配置 revision 变更供 film 使用 |
| `douban` | `fields?: ('apiBase' \| 'searchBase' \| 'imageBase' \| 'apiProxy' \| 'imageProxy' \| 'cookie')[]` | 重读该设置行，发布配置 revision 变更供 film 使用 |
| `film.rules` | `groups?: ('episodeCleanRegexRules' \| 'episodeRules' \| 'movieRules' \| 'aggregateRegexRules' \| 'seasonRules')[]` | 重读并编译目标规则组，更新会话 |
| `film.preferences` | `fields?: ('ruleOrder' \| 'panOrder' \| 'keywords' \| 'siteCleanKeywords' \| 'metadataViewProvider')[]` | 重读偏好策略后更新选源逻辑；仅 `iosAutoPrepare` 改变不发通知 |
| `film.video-sources` | `action?: 'upsert' \| 'remove' \| 'reorder' \| 'sync'`；`keys?: {installationId:string,siteKey:string}[]`（两者均非空） | 重读视频源配置与 owner revision，更新可用源快照；纯 `detection` 测速落盘不发通知 |
| `novel.sources` | `sections?: string[]`；`sources?: string[]`（各项为非空标识符，sources 表示 installationId） | 直读共享 `novel_sources`，按实际 revision／启用状态差异更新来源目录并退役变化实例；定义在实际执行所选来源时从 `novel_source_definition_nodes` 懒解码，单源坏定义不阻断健康来源 |

通知执行目标绑定更新，不让运行器全局重载，不取消已在途普通短请求。猫源通知等待配置与路由发布，不等待后续慢下载或实例装载完成，`notified:true` 不能作为脚本 ready 的证明。客户端需要读取新状态时等待同一次通知完成，再请求状态。

## 原始流响应

`createHttpServer` 的路由可显式设置 `responseType: 'stream'`。该设置改变成功响应的字节传输及受理后失败的 HTTP 状态；请求正文、`validate(input)` 与 handler 上下文仍沿用现有规则。未设置时继续使用 JSON 信封，上传也保持现行行为。公共 bridge 只处理 HTTP 与 Node 流，不识别来源、图片路径、供应方内容或代理地址，业务模块负责这些判断。

路由仍提供 `contract`、允许失败码的 `codes` 集合及 `handler(input, context)`。成功 handler 结果为下面四个字段，`body` 必须是尚未结束或销毁、使用默认 `emitClose` 的 Node `Readable`，`dispose` 必须是函数：

```js
{
  status: 200,
  headers: {
    'content-type': 'application/octet-stream',
    // 可选：'content-length'、'cache-control'、'etag'、'last-modified'
  },
  body, // Node Readable，直接输出字节
  dispose: async () => { /* 关闭并等待本次资源真正释放 */ },
}
```

成功仅支持 HTTP 200。`content-type` 必填且非空；仅允许 `content-type/content-length/cache-control/etag/last-modified`，名称不区分大小写且不得重复。值为合法 HTTP header 字符串，`content-length` 也接受非负安全整数；长度必须是 Node HTTP 能精确表示的十进制非负安全整数，发送时按声明检查实际长度。这是传输数值边界，不是额外的响应大小配额。`Location`、`set-cookie`、其他任意 header（包括 `x-meow-request-id`）均拒绝，bridge 自行回显请求 ID。缓存头仅透传标准 HTTP 元数据，不建立运行器缓存或新增缓存策略。

字节通过 Node `pipeline` 和遵守实际 HTTP 写回调的流目标发送，保留首块提前与背压，不聚合为完整响应。响应头在首块或空流结束时提交。首块前的源流错误、成功结果校验失败及未知 handler 异常返回 HTTP 502、`application/json` 的 `{ok:false,contract:"runtime.http.v1",code:"INVALID_RESPONSE"}`；公开 `BridgeError` 保留其安全码。模块主动失败仍返回经过 `contract/codes` 校验的 `{ok:false,contract,code}`，HTTP 状态为 502。正文格式、关闭状态和路由等未受理错误继续使用现有 400/403/404/413/415 规则。本节的 502 规则专用于 stream 路由。响应头已提交后发生失败只终止流，不再次发送 JSON、重定向或追加错误正文。

每份收到的原始流结果由 bridge 承接清理：成功、验证失败、源流错误、断连、取消及取消后迟到的 handler 结果，都只调用一次可用的 `dispose()` 并等待其 Promise 实际完成；同时销毁所交付 Node 流并等待其标准 `close` 事件，而不只等待 `end`；`dispose` 的其他资源仍独立排空。缺少必需 `dispose` 的成功结果拒绝，仍清理已交付的 Node 流。标准失败信封不交付流资源，无需 `dispose`。handler 抛出前尚未交付的资源由 handler 自行清理。

模块用 `context.signal` 取消尚未交付的上游工作，用 `dispose` 关闭并等待其上游 socket/response 等实际资源。bridge 在传输结束、源流失败或取消时启动清理；传输和清理均完成才移除请求所有者。客户端已收到全部字节或连接已断开时，`state.active` 仍可能为 1。`close()` 等待 handler、流与 `dispose`，不能提前报告排空；关闭后拒绝新工作。清理异常在未提交响应头时脱敏为失败，提交后终止该交换。完整响应后的清理拒绝不能改写已送达的成功响应，也不证明资源释放成功；请求所有者在清理 Promise 结束后仍须排空。

`dispose()` 的真实拒绝保留为本会话清理失败，不保存底层异常或请求历史。`close()` 负责排空 active handlers、streams 和各项 `dispose()`，并等待 `onClose` 完成。普通上游、流传输及响应格式错误不记为会话清理失败。完整图片仍保持已送达的原始成功响应，不二次发送 JSON。

## SSE 快照流

`text/event-stream` 响应在进入流管线前写出 HTTP 200 响应头，调用 `flushHeaders()` 后立即发送一次 3 字节的 SSE 注释 `:\n\n`。即使 `after` 已是最新序号，客户端也能收到响应体并完成连接准入。该注释不触发快照观察者，不计入 `eventCount`，不改变 `sequence`。非 SSE 二进制流仍保留原有延迟写头语义。连接复用时只检查已连接 socket 的远端地址，不叠加 DNS `lookup` 监听；重定向失败路径在校验下一跳前关闭当前响应流，清理失败由 bridge 会话 `close()` 暴露。

`@meowfilm/runtime-bridge/sse` 的 `createSnapshotStream({ listeners, isClosed, getSequence, getSnapshot, after, signal })` 返回 `text/event-stream`、`cache-control: no-store` 的原始流结果。每个快照帧是 `id: <sequence>\nevent: snapshot\ndata: <JSON>\n\n`，只发送 `after` 之后的最新状态，随背压合并，不发送周期心跳帧；客户端仅对响应头建立阶段设连接准入时限，流建立后不设帧间空闲超时。关闭时先摘监听再写 EOF；`dispose()` 销毁流。`GET /v1/{module}/events/{sessionId}` 路由由 `film` 会话快照与 `source` Web 交互快照提供。`GET /v1/source/events/{sessionId}` 的快照包含 `sessionId`、`sequence` 与当前 `requests`，请求字段和响应方法见[Web 交互契约](source-library.md#web-待办与购章)。原生以事件驱动呈现，离页、切源或客户端断开立即关闭流，不保留后台轮询。

## 完整源码候选

上传不启动脚本、不修改 enabled 状态，也不建立持久来源事实源。只在 body 完整且格式有效后按 `(session,module,installationId,sourceRevision)` 发布完整候选；中断上传销毁本次缓冲，不影响旧完整候选。

每个安装只保留当前执行记录和一个未采用完整候选；已取入操作及退休执行版本由实际所有者持有至结束。新完整上传原子替换未采用候选，不建立全版本缓存。尚持有的同键同内容幂等，不同内容报模块完整性错误；同一份源码身份 hash 只计算一次并复用。source 的规范化执行源码与原始上传内容身份分别保留。

音乐文件 `sources.add/update` 与 Cat 文件 `install/update` 必须指定 sourceRevision；source 已不再提供源码 upload/load 路由；不存在的版本明确失败，不采用最新候选。音乐首次文件导入由调用方预分配 UUID，网络导入由运行器分配。sourceRevision 是正安全整数，可跳号，不是安装目录 revision 或执行 generation。字段、身份及各模块前置拒绝不消费候选；真正取入操作后失败释放候选，重试须显式重新上传。未采用候选在下一次完整上传、删除或会话关闭释放，无超时或数量额度。发布后只保留候选身份与摘要，再次取用从业务安装目录读取，不保留第二份内存源码。

## 共享上游传输

`@meowfilm/runtime-bridge/transport` 提供 `createTransport({ error, timeoutMs = 0, keepAlive = true, strictEncoding = true, debug, debugCat, debugSub })`，返回冻结的 `{ request, diagnostics, close }`。调用方提供领域错误工厂 `error(code, { cause })`。`request({ url, method = 'GET', headers = {}, body, follow = 0, responseMode = 'body', jar, timeoutMs, expiresAt, expiredCode, signal, validateURL, dispatched, debugCat, debugSub, debugMeta })` 支持 string／Uint8Array 请求体；未显式指定长度或分块传输时自动补 `content-length`。默认 `body` 模式返回 `{ status, statusMessage, headers, cookies, body, url }`（body 为解压后的 Buffer）；`headers` 模式返回相同元数据与空 Buffer，并在最终响应头后销毁响应体及底层连接；`stream` 模式返回 `{ status, statusMessage, headers, cookies, url, stream, close }`，不缓冲完整响应体，流结束或显式关闭前仍计入活动操作。cookies 是原始 `set-cookie` 数组，url 为末跳地址。诊断返回冻结的 `{ closed, activeOperations, activeRequests, activeSockets }`。

`follow` 为 0 时返回原始 3xx；正数为最多跟随的跳数。PRG 跳转按 303（非 HEAD）及 POST 的 301／302 转为 GET 并清除请求体相关头；跨跳清除 referer／origin／lt／reqid，跨源另清除 authorization。跳转检测环路、每跳调用可选 `validateURL`，并拒绝含用户名或密码的 URL。jar 每跳读取 Cookie 并写入 Set-Cookie。请求级 timeoutMs 或 expiresAt 到期以 expiredCode 失败；signal 中止并排空交换。支持按响应头解压 gzip、x-gzip、deflate、br；strictEncoding 默认拒绝未知编码为 `UPSTREAM_FORMAT`，关闭时保留原始编码；解压后删去编码和原始长度头。HEAD 及 204／205／304 不解压。`close()` 拒绝新请求、销毁在途连接和池中 socket 并等待物理关闭。

`Content-Encoding: deflate` 按前两个字节识别 zlib 封装（RFC 1950），无该封装则按原始 DEFLATE（RFC 1951）解码。两种格式均流式处理，不重发请求；解压失败仍返回 `UPSTREAM_FORMAT`，不把压缩数据当作明文。

调用方可用 keepAlive 控制连接池；timeoutMs 默认为 0（不设时限）。每跳独立记录 HTTP 请求、响应与错误，单次请求可覆盖分类、子类及 debugMeta。

`@meowfilm/runtime-bridge/cookies` 导出 RFC 6265 原语 `parseCookieHeader`、`formatCookieHeader`、`parseSetCookie`、`mergeCookie`、`domainMatches`、`pathMatches` 与 `defaultCookiePath`。`CookieJar` 提供 `set`、`seed`、`header`、`entries`、`restore` 与 `clear`，保存域、路径、安全属性、过期时间及稳定顺序；默认域策略规范化 ASCII 域名并拒绝公共后缀及 IP 跨域，可通过 `allowDomain` 定制域授权。

## 纯函数导出

根导出的 `normalizeNFKC` 使用 Unicode Character Database 17.0.0 的 UAX #15 数据，不依赖 Node ICU；孤立代理项原样保留，ASCII 直接返回。数据与生成输入身份由 `scripts/shared/nfkc-data.json` 锁定。

`@meowfilm/runtime-bridge/pan-resource` 提供 `parseShare`、`formatShareUrl`、`providerForHost` 与 `shareIdentity`，不再封装 `meow.pan.v1.` 私有播放资源 ID。`@meowfilm/runtime-bridge/media-manifest` 提供 HLS／DASH／XML 的解析与改写纯函数；调用方拥有资源注册、凭据与生命周期。

## 取消与清理

资源归属遵循[三层异步生命周期](../common/design-philosophy.md)，本节定义传输层收到取消或关闭后的实际行为。页面是否取消某次交换由业务 owner 决定。

客户端复用连接并允许并行连接，没有固定并发配额或全局请求队列。未发请求取消仅在本地结束；已发请求通过 HTTP abort 关闭未完成交换的连接。服务端在读取 body 前登记请求所有者，监听 body `aborted` 和未完成 response 的 `close`；正常 `finish` 后的 close 不取消成功调用。body 已发完但结果尚未返回、响应背压阶段均继续受取消控制。不提供 DELETE 取消、取消墓碑或 ACK 协议。

结果 fence 与物理排空分别处理。非合作 handler、网络或存储工作在实际 owner 保留至真实完成，关闭等待这些所有者；不能用本地 await 取消证明远端 I/O 已结束。同 installation 的管理修改有序，其他安装和 status 独立推进。

音乐私有 KV 由运行器管理，不再通过客户端反向存储 RPC；公共装配不要求反向 listener、callback key 或 grant。脚本仍只在有效处理器请求内使用 `context.storage`，校验 installation/site/generation、请求当前性与取消；旧 context 不获得后续请求的权限。客户端可以保存来源列表、检测结果等界面快照，但运行器安装与私有数据仍是唯一事实来源。

共享 `@meowfilm/runtime-bridge` 的 `createHttpServer` 是通用 HTTP 服务端能力，可由各自调用方组合；其中没有音乐存储分派或客户端缓存策略。

## 错误

普通 JSON 业务已受理后的成功和失败均为 HTTP 200；上传保留路由声明的状态（如源码超限 413）。原始流路由例外：成功为 HTTP 200，受理后且未提交响应头的失败为 HTTP 502，提交后失败只断流，详见上文。未进入业务的坏格式 400、已关闭 403、未知路由 404、不支持 Content-Type 415、请求正文读取超限 413（`PAYLOAD_TOO_LARGE`）。公共错误 contract 为 `runtime.http.v1`，code 限 `INVALID_REQUEST/METHOD_NOT_FOUND/PERMISSION_DENIED/CLOSED/CANCELLED/TIMEOUT/INVALID_RESPONSE/PAYLOAD_TOO_LARGE`；业务安全码见各模块契约。未知业务错误映射为模块未分类失败，不输出底层异常、源码、凭据或供应方正文。

模块路由与流路由的异常统一经同一映射：安全码原样保留，否则使用模块未分类失败码；`retryAfterSeconds` 为正安全整数时透传。`/v1/settings/changed` 无模块，仅保留公共安全码，其余为 `INVALID_RESPONSE`。

通用 handler 抛出的未知值（包括 `null`／`undefined`）返回 `INVALID_RESPONSE`；错误响应本身写入失败则关闭该交换，不等待未发送的响应。正常响应背压仍由原请求持有至完成或连接关闭。

客户端严格检查响应 contract、请求 ID、信封和允许的 code；显式 close 或服务端返回 CLOSED 映射为 `.closed`；传输层断连／连接失败映射为 `.connectionFailed(code)`；启动器失败映射为 `RuntimeLaunchError`，坏响应为 INVALID_RESPONSE，不重试或降级。公共载荷边界见[运行器装配](script-runtime.md#构建发布与验证边界)。

## 请求边界

JSON 业务值深度上限为 64；HTTP request body 上限为 4 MiB，上游 manifest 与解压后响应分别受 8 MiB 与 16 MiB 预算约束，普通聚合上游响应上限为 64 MiB。Cookie header 解析只保留合法 cookie-pair，过滤非法名称、控制字符和分号值；Set-Cookie 同样拒绝不合法值，CookieJar 仍按既有域、路径与安全属性选取。

桥接关闭会话时保留清理失败状态，并在 `close()` 以 `INVALID_RESPONSE` 暴露；请求结束不清除此会话级失败。

关闭运行器与模块时保留首个真实关闭错误并继续完成资源排空。iOS supervisor 的 `close` 操作在失败时返回 `closed: false` 与错误码；Windows 关闭失败输出 `WINDOWS_RUNTIME_CLOSE_FAILED`、序列化调试错误并设置非零退出码。

## 前台连接与业务恢复

返回前台先对连接执行单飞探活；健康则沿用现有会话，端口原地重绑时保留 Node 会话，只有会话确已重建才由业务恢复身份。普通 RPC、扩展超时规则请求、图片读取与 SSE 对 `-1005` 共用该探活，不因单条连接错误级联重建。探活超时本身不是物理退出或断连证据，不能据此终止在途业务。可恢复的断连按宿主协议静默重绑；仅非关闭期间的幂等读可在瞬断后等待重绑并透明重试一次。显式关闭、物理退出或启动失败不走瞬断重试；真实启动失败与运行器终止须向用户报告。

非幂等请求（包括会话命令、反馈、同步写、风格保存及签到）不自动重放；由业务所有者核对结果、结算未知状态或按明确协议重建会话。`SESSION_NOT_FOUND` 是业务会话丢失，不是传输断开；影视的恢复、资源缺失及过期 occurrence 按[影视错误边界](film-playback.md#读取恢复)处理。
