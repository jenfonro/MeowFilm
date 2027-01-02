# 共用脚本运行时

## 职责与目录

```text
apps/windows/runtime/{entries/aggregate,bootstrap}.mjs
  Windows 私密启动入口：校验 `--meow-pipe meowfilm-<UUID>`，通过 Named Pipe 握手交换 `sessionId`／`sessionToken` 并注入桌面存储驱动
apps/ios/runtime/{entries/aggregate,bootstrap}.mjs
  iOS 私密启动入口：校验 --meow-bootstrap-fd、接管 socketpair 描述符并注入原生存储驱动
apps/runtime/channel-bootstrap.mjs、debug.mjs
  双端共用的私密通道握手（单行配置、Debug 握手、双库宿主接入、回写单行 baseUrl 与断开排空）
apps/runtime/entry.mjs
  九模块公共装配（assembleAppModules）与 createAppRuntime 入口
apps/runtime/bootstrap.mjs、contracts.mjs
  标准本地 HTTP 路由分发、模块版本/契约校验与三阶段有序关闭（film/music-platform -> music/cat/source -> pan/tmdb/douban/netease）
apps/runtime/modules/{music-script,cat-script,source-runtime}.mjs
  LX、CatNode、Reader/CatVod 的明确业务 owner
apps/runtime/modules/{pan-runtime,metadata-data,film-playback}.mjs
  内置网盘、TMDB/豆瓣数据与影视智能会话的薄装配
apps/runtime/modules/source-candidates.mjs
  完整源码候选归属、同 installation 管理顺序
packages/script-host/
  脚本管理、LX/source 原生 QuickJS 线程、Cat Node Worker 与资源回收
packages/source-runtime/
  Node-independent Reader 规则、CatVod Spider adapter 与 capability ABI 2
packages/runtime-bridge/
  标准 Node HTTP、严格 JSON、取消和交换生命周期；共享上游 HTTP 传输、SSE 快照流、NFKC、网盘分享解析与媒体清单纯函数
packages/pan-runtime/、apps/runtime/modules/pan-runtime.mjs
  经 apps/runtime/entry.mjs 显式装配的内置网盘能力，不加载脚本引擎或额外 Worker
packages/film-playback/
  影视会话、唯一业务数据缓存、新增本地播放资料及受控媒体流
packages/netease-token/、apps/runtime/modules/netease-token.mjs
  原生订阅按需借用的独立 token 模块、官方 SDK Worker 与锁定 jsdom
```

通用运行器不依赖平台目录。音乐官方账号、目录、曲库、歌词、播放等原生业务由调用方管理；脚本安装、源码和私有数据由运行器持久管理。来源地址默认随运行器安装保存；`configurationOwner: 'native'` 时，可编辑来源意图独立由原生保存，运行器只保留真实安装事实，见[Cat 契约](cat-script-runtime.md#原生来源意图直读)。客户端可保存来源列表、检测结果等供原生界面直接读取的快照，不形成第二套安装管理或脚本存储。通用运行器由 `entry.mjs` 显式构造九模块，并由 `bootstrap.mjs` 按三阶段逆序关闭。

| 模块 | 响应契约 | 输入职责 |
| --- | --- | --- |
| `music@0.8.0` | `music.script.v3` | 原始 LX 音源 |
| `cat@0.2.0` | `cat.script.v2` | CatNode、HTTP 服务、direct Spider、私有卷和管理同步 |
| `source@0.3.0` | `source.runtime.v2` | 当前 Legado、轻悦时光、独立 CatVod Spider |

受信调用方可显式启用 `pan@0.1.0/pan.runtime.v1` 的[网盘账号、分享与取址能力](pan-runtime.md)、`tmdb@0.1.0/tmdb.data.v1` 与 `douban@0.1.0/douban.data.v1` 的[元数据能力](metadata-data.md)，以及 `film@0.1.0/film.playback.v1` 的[影视播放业务](film-playback.md)。这些是 Node 内置业务，不是新的脚本执行所有者；模块由正式 entry 显式装配。

iOS 与 Windows 的正式 App entry 在同一 HTTP 会话中按 `music,cat,source,pan,tmdb,douban,film,netease,music-platform` 顺序装配九模块。film 在构造时接收 cat／source／pan／tmdb／douban 窄端口；随后追加[网易实时 token 模块](netease-token.md)与借用其能力的[音乐平台模块](music-platform.md)。film 持有智能播放会话、业务缓存及新增本地播放资料；原生收藏、客户端规则与图片缓存仍由原 owner 管理。Windows launcher、HTTP 消费者和原生引擎包装见[平台接入](../windows/app-runtime.md)与[打包](../windows/runtime-packaging.md)。搜索交接规则见[共同契约](../common/film/search.md)。

普通设置由 `configurationOwner: 'native' | 'runtime'` 明确写入所有权，模块经显式注入的 `openDatabase` 直接读取 SQLite，设置保存与执行分别结算；共同边界见[共享 SQLite](../common/settings-storage.md)，变更通知见 [Runtime HTTP](runtime-bridge.md#设置变更通知)。独立入口使用 runtime 所有权和 standalone schema。双端书源配置统一由原生 owner 写入共享 SQLite `novel_sources`／`novel_source_definition_nodes`，运行器直读并按源懒解码。

## 三类执行所有者与轻隔离拓扑

跨端职责与三层异步模型见[架构与工程设计理念](../common/design-philosophy.md)；以下定义脚本执行 owner 的具体隔离和退出语义。

客户端在同一应用内承载音乐、影视、小说以及多平台原生主账号与本地存储。脚本运行器采用**端侧轻隔离拓扑**：隔离边界限定于宿主文件系统、子进程／任意原生扩展加载以及客户端原生主账号与跨模块存储，不拆分独立外部脚本进程，也不构建多租户安全沙箱或网络域名白名单。边界内完整提供各协议所需的引擎执行与网络能力；实例按调用生命周期持有状态；source 调用归零后立即受控休眠并释放 QuickJS，music script 调用归零后立即 retire，模块级 HTTP Agent 与私有持久记录保留。不存在闲置定时休眠、后台巡检、单实例总内存配额或固定活跃实例数上限，各协议的调用截止、解析预算与异常／清理回收边界按各自契约执行。

Node 主控负责客户端 HTTP、安装与代次、调度、共享异步 I/O 和能力 owner。LX、source 与 CatNode 保留各自业务协议，不按文件名、作者、内容 hash 或网络域名猜业务类型。

LX 每个启用实例拥有一个原生线程、一个原生 QuickJS Runtime 和一个 Context。source guest 按配置使用 256 KiB JS 栈／512 KiB 线程栈，音乐 LX 使用 512 KiB／768 KiB，每个 NativeJsonProgram 实例使用 1 MiB／1.5 MiB；初始化、请求与清理截止按模块 owner 分别执行。source 每个启用实例拥有一个原生线程、一个 Runtime 和单一 Context；规则与用户脚本在同一 Context 按调用边界执行，不额外嵌套 V8 Worker。CatNode 每个启用实例使用独立 Node Worker/V8 直接执行。

脚本正常运行中的变量由引擎自然持有，不做内存快照持久化。Cat 同一私有卷只允许一个 Worker：更新前先退出旧 Worker，失败恢复的是旧源码而不是旧内存状态；其他实例不因此重建。明确管理重启与闲置回收是不同操作。影视业务缓存由 film 统一持有，不是脚本内存快照或 pan provider 的第二份缓存。

慢实例的同步 JavaScript、显式算法或网络等待不通过全局执行队列阻塞其他实例或控制 HTTP；同安装管理修改有序，各协议原有动作调度语义保留。实际 CPU/内存竞争仍存在，原生进程崩溃不承诺仅影响单实例。

Node-independent 只描述 `@meowfilm/source-runtime` 的纯规则与 ABI 包；它不导入 `node:*` 或平台全局。CatNode 的 Node 能力不能据此宣称无 Node 可运行。source 的 `protocol: cat` 是 CatVod Spider，不能代替 CatNode 的服务、私有卷和管理能力。

## QuickJS 执行边界

引擎采用 QuickJS-NG 原生 Node-API 绑定，来源、ABI、架构及精确输入以 `scripts/script-host-native.json` 为准；不加载旧 WASM/asmjs，不在失败时切换后端。原生 Runtime 的建立、Context、求值、pending jobs、值引用和释放均由所属线程拥有，主线程不调用跨线程 JSValue。宿主回调传递明确身份、结构和 typed bytes，必要的所有权边界复制保留，不声称零拷贝。

LX/source 用户脚本不能直接获得 Node 对象、任意宿主 callable、文件、进程或模块加载器。原生绑定线程与 Cat Worker 承担端侧轻隔离与资源生命周期归属，不宣称对恶意代码或引擎漏洞提供重型沙箱保证；私有卷、grant、scope 和网络资源归属按实例与请求作用域维护。

Promise reaction、原生 await、异步迭代和清理回调保留登记任务身份。旧 A 延续由 B 唤醒时仍属于 A，不能借 B 的能力。私有任务入口在 SDK 初始化捕获后、用户代码执行前移除；不包装公开 Promise.then、不增添微任务或改变标准排队顺序。LX 特权存储始终使用显式请求 context，不由 ambient task identity 授权。

异步生成器排队请求独立保存执行 owner，切换请求时同步切换截止控制，不以权限身份替代执行控制；调用方取消只停止等待，调用在引擎内继续完成。跨环境数组复制定义自身数据元素，不触发继承 setter；业务 JSON 和内部 typed bytes 契约不变。

Node↔原生、原生↔QuickJS core、core↔guest、Node↔Worker 各保留一次跨界复制；JS 层不再对 payload/result/settings 整树复制，`SourceSession.invoke` 接管入参所有权。LX 数字投影仅复制含 RawJSON 变化的容器以保留请求原文；DOM 编码与水合的语义转换保留。

源码不设人为字节上限；QuickJS 栈边界和 Reader 解析预算保持独立的执行契约。运行器不设单实例内存配额、宿主 body／算法／state 字节配额或内存超限自动重启；普通网络体、ABI bytes、JSON 和变量不受 Reader 解析预算限制。可报告分配失败、取消、超时和资源释放按协议边界处理，不承诺系统级 OOM 仅影响单实例。

保留真实内存观测：原生 QuickJS 使用实际引擎统计，Cat 使用 Node/V8 的含义，RSS 是进程级值；重叠统计不可相加。不将旧配额减 heap 伪装为 `os.freemem()`，也不把取消额度当作性能优化证据。

初始化和调用等待的现有截止保留：LX 初始化 5 秒、请求 60 秒，source 初始化/请求 60 秒、清理 3 秒，LX 清理预算保持 100 ms。主控能在调用方声明的截止、停用与关闭时中断卡死执行；QuickJS interrupt 由所属原生执行线程观察。Cat 单次调用取消或超时只关闭该请求作用域，不触发探活强杀；仅初始化失败/取消、实例停用、替换或关闭时终止并等待真实 Worker exit。后台执行不设时间切片，没有新增单段同步计算时限、后台心跳、探活强杀或配额重启。停用/卸载/更新/关闭先触达实际初始化所有者，再等有序修改和真实退出。`stats()` 返回事实快照，不阻塞执行线程。

调用方的取消只让调用方停止等待，引擎内的调用照常执行完毕，不撤销权限、不中断；仅停用、重启、外部关闭、退出（`Engine::Stop`）与调用方声明的截止才中断。截止命中后的原生收尾沿用该协议的清理预算，原生失败仍终止并重建实例。旧 reaction 后来由 B 唤醒仍保留旧身份，不能借 B 的能力。

## HTTP 与源码管理

公共 wire 为 `runtime.http.v1`，细节见 [HTTP 契约](runtime-bridge.md)。源码用一次 raw PUT 登记完整候选，普通业务参数用一次 JSON POST，响应直接 value；合法大 body 采用同一路径，不增加自动摘要、压缩、正文加解密或预处理。

完整候选按 installation/sourceRevision 拥有，无续传、TTL、token 或全版本缓存。字段/身份/CAS 前置拒绝不消费候选，试运行失败释放，精确版本不存在明确失败；不偷偷执行最新候选。安装内容 hash 只计算一次复用，source 原始上传与规范化执行内容身份分别保留。Cat 的实际文件来源和 settings 仍按其安装事务落盘。

HTTP 取消以 abort 或未完成响应 close 传播；正常 finish 不误取消。协议截止、实例退休和物理排空分别核对。忽略 signal 的 I/O 保持归属，无法确认清理时返回安全清理错误。明确媒体代理保持流式、Range、必要头、背压、取消与已有地址映射；普通脚本上游仍按 SDK 自身语义处理，不被自动改为媒体流。

## v2 特权存储

LX SDK 请求处理器第二参数的显式能力保留；这里的 SDK v2 与外部 HTTP 响应 `music.script.v3` 是不同版本维度：

```js
lx.on(lx.EVENT_NAMES.request, async (payload, context) => {
  return await context.storage.get('key');
});
```

`context.storage.get/set/delete` 绑定调用 ID、site、installation、generation 及 read/write 权限，跨 await 保持同一身份。引擎内的调用结束或实例退休后旧引用失效（调用方取消不撤销）。全局 `meow` 只提供 config；startup/background 不获得隐式存储授权，即使另一请求活跃也不能借用。Node AsyncLocalStorage 不能推断 guest Promise 的特权。

私有 KV 由音乐模块在 `<dataRoot>/music` 中持久保存，不再通过客户端 grant 或反向存储 RPC；运行器在处理器有效请求内提供读写权限，旧 context 在引擎内的调用结束或实例退休后失效（调用方取消不撤销）。KV 不设文档大小和键数配额，仍逐值校验 JSON 并原子保存。详见 [音乐脚本契约](music-script-runtime.md)。

## 网络与 Cat 持久资源

LX 网络适配器形状保持 `network({url,options,signal,scope,validateURL})`。validateURL 检查 HTTP(S) 和重定向语法，接受调用输入的 URL userinfo，不按域名、origin 或私网限制访问。脚本域 HTTP（涵盖 LX 网络适配器、Cat `fetch` 与 Cat 媒体代理）在重定向或转发时仅于方法重置为 GET 时剥离请求体实体头（`content-length`、`content-type`、`content-encoding`、`content-language`、`content-location`、`transfer-encoding`），并在目标主机变化时移除旧默认 `Host`，完整保留脚本显式传入的跨源 `Authorization`、`Cookie`、`Origin` 与 `Referer`。`followRedirect:false` 禁止自动跳转，true 仍服从既有次数边界；`retry` 兼容字段不触发宿主自动重试或重放 POST。脚本显式 crypto/zlib、既有字符集/JSON/HTTP 解压语义保留，没有附加正文加工层。

该完整响应适配器按 `Content-Encoding` 流式解码 gzip／deflate／br（含叠加编码），
只收集最终解码字节，不另行缓存完整压缩响应。它仍返回完整 Buffer，不是媒体流接口；
不截断合法 JSON 或套用图片大小限制。取消及失败等待 request／response／socket、
decoder 与收集器实际关闭；HEAD／无正文状态不对缺失正文解压。实际解码后移除失效的
编码／长度头，未知编码与损坏压缩体分别返回 `UNSUPPORTED_OPTION`、`NETWORK_ERROR`。

管理入口的网络源码通过专用 `createSourceDownload` 下载，沿用各模块的 URL、状态、重定向和期限规则；传输与解压后的源码均不设人为字节上限，取消等待连接与解压流真实关闭。普通 guest 网络适配器不恢复响应字节配额，不截断完整业务内容。

Cat 的 HTTP(S)、DNS、net/TLS 不按公网、私网或链路本地地址过滤；已登记 listener 别名映射本实例实际端点，HTTP 自调用的内部 scope 只用于取消与归属，不是访问凭据，未登记回环目标直接访问。出站 HTTPS、TLS 与 HTTP/2 透传脚本显式传入的客户端 TLS 选项（包括 `rejectUnauthorized`、`checkServerIdentity`、`servername`、`ca`/`cert`/`key`/`pfx`/`passphrase`、`ciphers`、`minVersion`/`maxVersion`、`ALPNProtocols`、`session`、`family`、`secureOptions`、`secureProtocol`、`ecdhCurve`、`sigalgs`、`dhparam`、`secureContext`、`honorCipherOrder`），并在未显式指定 `rejectUnauthorized` 时尊重当前脚本沙箱的 `NODE_TLS_REJECT_UNAUTHORIZED=0`；已登记本地 HTTPS/TLS listener 允许自签名证书，客户端侧 `tls` 能力不开放服务端监听。listener 和 aggregate 全接口监听，无 access token、管理 Cookie 或 Host／Origin 来源门禁；调用输入的显式头不按 origin 删除，普通请求体与响应体不设内存配额派生的字节上限。socketPath/fd 与私有卷规则继续属于文件/IPC 边界。完整服务、页面、provider 拦截和目录规则见 [CatNode 契约](cat-script-runtime.md)。

Cat 真实 Buffer/流/密钥对象按 Node 语义工作，资源按请求或实例生命周期跟踪。停用、更新、端口变化及进程重启保留私有卷；卸载或设置移除在真实停止后删除该卷与无引用源码，删除失败明确记录，不扫描未知目录或残卷。

## 构建、发布与验证边界

公共构建输入见 `scripts/script-host-native.json`，桌面构建入口为 `scripts/quickjs/build-native.mjs`；公共打包 `scripts/shared/package-runtime.mjs` 仅支持 `common-native`，manifest 的 entry 为 `app/entry.mjs`、status 为 complete 时表示打包完成。闭包含公共装配、实际导入的 workspace 包、规则 SDK、Cat 依赖和精确受信原生载体。Windows wrapper 在公共产物上增加私密启动包装；iOS wrapper 增加受信启动及签名 framework 装配，目标明确区分 device／simulator。旧 profile 不提供兼容后端。平台构建和完整性边界分别见[Windows 打包说明](../windows/runtime-packaging.md)及[iOS 发布说明](../ios/release.md)。

平台包装从实际入口收集静态可解析的 helper 依赖，按源路径映射到产物路径；公开 workspace 导入按 exports 和根锁解析，Node 内建模块由 Node 自身识别，不维护逐文件导入批准表或固定文件数量。未引用的普通说明／数据文件不阻断构建，也不会自动成为载荷；实际引用缺失、私有／跨端越界、符号链接和非受信 native 输入仍拒绝。交付清单继续记录全部文件 bytes/hash，并标出实际法律／说明材料的 `documentation` 角色；完整字节/哈希与许可交付核验留在构建与打包阶段，运行期启动仅校验实际入口与 ABI／构建身份，不在每次启动时重复全量扫描或逐文件哈希校验。

运行期诊断协议见[Debug 模式](../common/debug-mode.md)，外部来源的声明动作、报告分类与退出条件见[来源动态验收](source-acceptance.md)。
