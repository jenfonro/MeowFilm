# Windows 脚本启动与 HTTP 会话

`apps/windows/runtime/` 仅保留受信 `bootstrap.mjs` 与薄 `entries/aggregate.mjs`，使用原生宿主已初始化的共享 SQLite。薄 entry 使用公共 `apps/runtime/entry.mjs` 按序装配 music／cat／source／pan／tmdb／douban／film／netease／music-platform 九模块，并指定 source 平台为 Windows。各 provider 在构造时通过窄端口注入 film，音乐平台接收 netease 的 tokenProvider；不复制脚本执行、协议或业务实现。运行器由正式 entry 显式构造九模块。

## 私密启动与存活句柄

启动参数恰好为 `--meow-pipe meowfilm-<UUID>`；UUID 使用规范小写格式，不接受远程管道或任意地址。原生 launcher 创建单实例 `CurrentUserOnly` Named Pipe 服务器，启动独占子进程并通过 Job 管理，在握手时核对管道客户端 PID。握手交换 `sessionId` 与 `sessionToken`，前者标识运行代次，后者认证会话。

App 通过已验证管道发送单行 UTF-8 JSON `{sessionId,sessionToken,dataRoot,debug?}`，Node 回复 `{protocol:"runtime.http.v1",baseUrl:"http://127.0.0.1:<port>"}`；行尾之后任何额外字节均拒绝。`dataRoot` 由原生 `AppDataPaths.ScriptRuntime` 决定，是本机绝对目录。HTTP 不使用启动访问密钥；子进程清空非必要继承环境。

连接及握手有期限，就绪行最多 64 KiB；管道不是设置传输或通用 RPC 通道。坏帧、EOF、error 或 close 都关闭实际公共运行器。普通 HTTP keepalive 连接结束不代表会话退出。

## 完整 HTTP 请求

`RuntimeHttpClient` 接受合法 HTTP(S) 根端点，包括域名、非回环和默认端口；App 默认使用启动握手返回的本机 URL。ready 接收边界验证端点后在内部复用同一 `Uri`；公开 string 入口仍验证外部输入。不走系统代理、不跟随重定向、不自动重放业务。每次请求携带独立 UUID `X-Meow-Request-Id`，核对响应 ID、内容类型、状态及严格信封；公开契约见 [Runtime bridge](../runtime/runtime-bridge.md)。

- `GET /v1/describe` 核对唯一 protocol／product，以及 `RuntimeHttpProtocol.Modules` 所需模块的存在性、唯一性和 id／version／contract；缺少必需身份或契约不匹配使本次运行器连接失败。模块顺序、未用扩展、额外模块及未消费的 methods 元数据不阻断启动，不预检全局业务方法。
- Windows 按契约 prefix 选择 owner 并验证 operation 语法，不维护业务操作批准表。公共注册将同 owner 的合法可调用 handler 登记到真实 methods Map，拒绝重复 owner、冲突、非法名称及不可用资源能力；描述不会凭空生成 handler。合法但未登记的方法发到实际路由后返回 `METHOD_NOT_FOUND`，不会改派其他 owner。
- 普通调用为 `POST /v1/{module}/{operation}`，参数直接是 JSON，成功信封为 `{ok:true,contract,value}`，失败为 `{ok:false,contract,code}`；结果不再是 JSON 字符串。
- 源码经 `UploadSourceAsync` 完整 raw PUT，由 installationId 与明确 sourceRevision 绑定。异步上传借用调用方字节直到实际发送任务结束，包括取消；业务层不管理 begin/chunk/read/release。
- `ReadImageAsync` 只接受运行器相对图片引用，经同一客户端携带请求 ID；成功读二进制、错误解包 `502` 所属模块信封，取消等待物理响应释放。元数据与小说消费者统一使用 `ReadImageAsync(reference, cancellationToken)` 完整读取，不传入图片字节配额；编码缓存的单项准入和原生解码像素预算由图片消费者分别管理；图片契约见[元数据运行器](../runtime/metadata-data.md)与[书源仓库](../runtime/source-library.md)。
- 单请求取消终止其 HTTP 交换，不撤销其他请求或共同启动；`RuntimeHttpEvents` 的 SSE 事件流仅在等待 `200 text/event-stream` 响应头建立阶段设连接准入时限，流建立后不设帧间空闲超时。App 以当前活动连接对象的归属拒绝旧会话迟到结果；恢复不会重放业务。
- 小说纯规则只走 `source.runtime.rules.process`／`POST /v1/source/rules.process`。一次 transform 发送完整 rules 与 conversion，Node 按规则逐条计时；该路由不使用短固定 HTTP 批次总时限，由调用 owner 或连接取消并等待实际交换结束。其他 source 方法仍保持默认 30 秒；`MusicPlatformClient` 对 `wy` 的 `sync.prepare` 显式传入 60 秒超时，`RuntimeHttpClient` 不内置网易专属时限。

业务 JSON 保留 64 层、严格 UTF-8 与 JSON 语法，不加总大小配额。`System.Text.Json` 保留原始数字与扩展，不将全树数字转成 double，不拒绝普通重复未知键，也不提前解码全树字符串或未知 Unicode 键；字符串在实际取用时由 `System.Text.Json` 解码。所消费的 ok／contract／value 或 code、描述身份及关闭回执要求唯一成员；SSE sessionId／sequence、上传 sourceRevision、请求关联标识等实际身份和关联数字在消费处精确取整并核对范围，避免浮点舍入冒充关联成功。外层扩展不参与成员数门禁，错误呈现仍只使用有限 code，不呈现附带私密正文。源码上传不另设字节配额。没有通用反向文档 RPC；受信 Node owner 直接读取共享 SQLite 中所属设置及凭据，不向用户脚本提供原生存储入口。

## 所有权与关闭

`AppRuntimeClient` 统一持有连接、恢复、SSE 转发、设置通知与 Debug 访问生命周期，并在连接发布／退役时更新 Debug 端点与 PID。原生设置仓储直接写共享 SQLite，通过 `IRuntimeSettingsNotifications` 的具体变更通知更新当前活动运行器；七块 owner 身份与写入范围以[共同存储契约](../common/settings-storage.md#共享设置直读与变更通知)为准。

App 装配后等待 `AppRuntimeClient.StartAsync()` 的首次连接尝试结算；九模块 `/v1/describe` 校验成功置 `Ready`，失败置 `Failed`。SQLite 基线正常时均进入主界面，失败通过非阻塞顶部提示报告，本地歌单、已缓存歌曲、本地历史与离线设置仍可使用；意外断连由 App 静默恢复，拉起失败后业务页可显式重试。只有数据库初始化失败或用户数据擦除栅栏阻断启动；`FilmCapability` 随后恢复已启用猫源。宿主启动不执行音乐音源脚本，停用猫源不执行，不批量检测。原生音乐页面、曲库、共享缓存和播放器不依赖单个音源脚本；官方联网配方、账号认证和平台歌词通过共同 `music-platform` owner 执行，需要该运行器可用，不保留原生 HTTP 回退。影视智能会话、业务数据缓存和新增本地播放资料则由同一 Node 的 film owner 持有，原生媒体依据 `occurrenceId` 消费其取址结果，边界见[影视播放契约](../runtime/film-playback.md)。

Windows 正常进程退出采用两阶段有序收尾：第一阶段立即隐藏窗口、释放窗口附着、止声并释放音视频内核（`StopImmediateForProcessExit()` + `NativeAudioPlayback.DisposeAsync()` 与 `FilmPlayback.StopForProcessExitAsync()`），再并行执行各业务模块 `IDesktopModule.PrepareShutdownAsync()`（刷盘队列／历史等持久状态并取消排空音乐临时文件与在途写事务）；第二阶段直接撤销 HTTP／管道并关闭 `NodeRuntime` 所属 Job 终止其 Node 进程树，排空已入队受理的 SQLite 写事务后关闭双库，不请求 `/v1/close`，不设额外 grace timer。同进程用户数据重置／启动失败回滚则经 `AppShutdown` 按拓扑逆序完整排空全部业务模块、共享参与者、运行器与双库（无秒数盲等超时），以子进程实际退出及 I/O 结束为释放事实后再清除 `<dataRoot>`；旧业务或协议错误不重复作为成功释放后的错误。异常或启动失败同样释放已取得的资源。CLI 只输出固定 `WINDOWS_RUNTIME_START_FAILED`，不输出来源、凭据或底层异常；不自动重启。

`AppRuntimeClient` 通过只读 `IRuntimeLifetime.ShutdownCompletion` 暴露最终关闭的同一物理排空任务：未开始时为 `null`，开始后无论成功或失败均保留原任务，不授予消费者关闭运行器的权限。进程内释放同时停止共享运行器和原生所有者；音乐平台客户端的最终会话重置、小说图片引用释放此时等待该任务，不再向已关闭的宿主发送 RPC。正常运行时仍要求各自 RPC 回执；关闭竞态中收到 `CLOSED` 也必须取得并等待最终关闭任务，单纯 `Closed` 状态、连接撤权或未确认的传输失败不能充当资源释放成功。

factory 在交出 session 前负责排空已取得的资源；普通启动失败且清理成功不阻止最终关闭。该清理本身失败时，Node 启动或连接捕获通过脱敏 `RuntimeStartupCleanupException` 明确告知连接所有者，最终关闭保留失败，不吞作普通启动错误，也不重复 Dispose 同一 session。

LX/source 使用逐实例原生线程及 QuickJS Runtime，CatNode 使用逐实例 Node Worker；具体边界由[共用核心](../runtime/script-runtime.md)定义。[影视规则](film-settings.md)与搜索由 Node film owner 持有，小说纯规则由 Node source owner 执行；客户端不保留独立规则引擎或嵌入程序。source 的 CatVod 是独立 Spider 输入，不替代 CatNode；原生[小说页面与阅读器](novel.md)消费同一 source 书源仓库，继续持有书架、历史、偏好及净化配置。关闭小说 owner 只取消并排空本 owner 接纳的调用，不关闭共享运行器。整进程退出不以这些 owner 的内存排空为门禁；同进程重置／重新装配则须等待实际释放。管道 PID/Job 及执行隔离不等于恶意脚本安全沙箱。

恢复见[连接恢复](runtime-recovery.md)，最终载荷见[打包](runtime-packaging.md)，source 能力见[来源 capability ABI](../runtime/source-capability-abi.md)。

## 运行器会话与数据根接缝

`NodeRuntime` 为每次启动生成 256 位 `sessionToken`，并在受信握手中同时传递 `sessionId`、`sessionToken`、`dataRoot`；调试启动另带 `controlPort`。`RuntimeHttpClient` 将该 token 作为会话身份绑定到后续请求，token 不作为用户设置或可导入数据。

启动前严格核验永久库与可重建缓存库；任一库初始化失败均释放另一侧句柄，不装配业务或 Node、不写入 `database.ready`，并进入隔离维护外壳。缓存库故障不降级使用永久库；修复流程对缓存库按健康保留、可读时在暂存区按现行 Schema 重建并保留可识别缓存表与有效资源、不可读时重建空库并精准清理失索引资源目录处理，同时扫描清理已知布局白名单外的未知目录与文件；扫描结果为 0 条无法识别项时免二次确认直接完成提交修复并重新启动进入主界面。用户请求重置时先排空所有 owner、关闭双库和 Node，再清除数据根并以全新状态重新装配；主壳重置排空失败会阻断清除并保留失败反馈，维护态内的操作失败则通过统一弹窗提示并继续留在维护外壳。

设置传输由本地 typed 设置 owner 直接读写；导入入口同时接受本地文件和网络 URL，网络内容经 `AppSettingsTransfer` 下载后按同一严格文档契约校验，保存仍由本地 owner 提交，运行器只接收变更通知。

单实例唤醒管道名称按每个 data root 使用 `Local\` 命名空间；已运行实例收到唤醒请求时仅激活对应窗口并将请求转交当前 Shell，不跨数据根共享或复用管道。
