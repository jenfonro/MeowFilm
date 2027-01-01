# 共用 Cat 脚本契约

## 身份与工厂

实现位于 `apps/runtime/modules/cat-script.mjs` 与 `packages/script-host/src/cat-*.js`：

```text
id: cat
version: 0.2.0
contract: cat.script.v2
```

`createCatScriptModule({dataRoot,openDatabase,configurationOwner})` 接收受信调用方选定的稳定绝对数据目录。公共独立入口见 [Runtime HTTP](runtime-bridge.md)；模块负责完整源码候选、安装、Node Worker、私有卷、服务端口、Cat 调用和关闭。`configurationOwner: 'runtime'` 时也拥有来源设置；native 所有权边界见[原生来源意图](#原生来源意图直读)。iOS 接入见[影视设置](../ios/film-settings.md#猫源与公共宿主)，Windows 接入见[平台接入](../windows/app-runtime.md)；不提供旧 wire 兼容。

以下导入与管理事务描述 `configurationOwner: 'runtime'` 的默认装配，来源设置和安装事实保存于同一 SQLite 库的声明关系表。iOS／Windows 正式 App 使用 `configurationOwner: 'native'` 时，`install/import/edit/enable/uninstall` 返回 `PERMISSION_DENIED`；新增、编辑、启停与删除由原生唯一提交，`update` 只接受 installationId，从当前来源读取输入，不消费 sourceRevision。`start/status/refresh/restart/invoke` 仍消费公共 Cat owner；refresh 可按最新来源意图下载、加载和替换。native 所有权模式下运行器只保存安装事实，列表结果另带 `inputRevision`；共同边界见[原生来源意图直读](#原生来源意图直读)，Windows 接线见[原生设置](../common/settings-storage.md#共享设置直读与变更通知)，不把默认导入回滚承诺套用到已提交的原生来源变更。

## 架构定位与隔离边界

Cat 运行器提供完整的 Node 猫源执行环境与协议面，涵盖标准 Node 内置模块、受控 `node_modules` CommonJS 依赖闭包、`CryptoJS`／`crypto` 复合投影、HTTP(S) 服务与 direct spider 双形态入口、最小启动入参注入与监听就绪后默认配置命名空间补齐、站点首次单飞自动 `/init`、开放动态动作路由、`website-v1`／`website-api-v1` 凭据管理同步以及五盘分享协议占位。

模块在客户端内保持三项职责边界：

1. **轻隔离执行**：每个已启用 installation 独占独立 Node Worker、`vm` CommonJS 上下文、私有卷 `<dataRoot>/volumes/<installationId>` 与实例内虚拟端口映射，仅隔离 `child_process`、guest `worker_threads`、原生扩展加载、宿主任意路径访问与客户端原生主账号数据，不设三方 npm 包名、业务动作名、公私网地址或域名白名单（见[共用运行时轻隔离拓扑](script-runtime.md#三类执行所有者与轻隔离拓扑)）。
2. **局部容错与主入口归因**：普通业务调用取消或超时只关闭当前请求作用域；运行期 `unhandledRejection`、`uncaughtException`、后台回调与局部连接错误以及服务开始监听后的后续预热异常仅采集结构化诊断，不探活强杀、连坐停用或自动重启已就绪 Worker（仅管理写入在完成状态未知时排空结束旧 Worker，避免与继任代次并发写卷）。初始化阶段未建立有效配置服务时，直接返回首个主候选入口的真实错误。
3. **唯一托管网盘接管与解耦边界**：仅对已启用接管的托管网盘（百度、夸克、UC、天翼、移动）执行显式协议接管，在脚本调用期内由本地协议占位层应答分享请求并将结果规整为标准分享入口，不在脚本宿主层列盘、转存或取址；未启用托管网盘及所有非网盘能力完整遵循公开 CatVod 协议，真实目录展开与播放取址统一归属下游 `film` 会话与 `pan` owner。

## HTTP 与完整导入

本节的上传及来源写入方法描述runtime 所有权的独立模式；native 所有权模式的拒写与更新行为见[下文](#原生来源意图直读)。状态、调用、管理同步和资源生命周期仍共用同一模块。

逻辑方法均以 `cat.script.` 为前缀，由公共客户端映射为 `POST /v1/cat/{operation}`：

| operation | 作用 |
| --- | --- |
| `start/status` | 启动运行器并读取当前设置，或返回当前状态；`start` 不等待各脚本实例就绪 |
| `refresh` | 重新读取当前 owner 的设置关系，校验结构后按目标实例应用 |
| `install` | 使用完整上传的 sourceRevision 导入或明确重新导入一个 installation |
| `update` | 本地源读取完整上传的 sourceRevision，网络源读取已保存 URL，更新同一 installation |
| `restart` | 停止并重新启动一个已启用 installation |
| `enable/uninstall` | 持久保存启用意图，或卸载一个 installation |
| `invoke` | 定向调用 installation/generation/site/action |
| `probe` | 规范探测站点 `home/category/detail/play/search` 可用性（`apps/runtime/modules/cat-probe.mjs`）；返回分步探测状态与地址解析是否成功 |

源码一次 `PUT /v1/cat/sources/{installationId}/{sourceRevision}`，body 为 `application/octet-stream`，不需要 basename；仅完整、有效的上传成为候选。`install` 指定 installationId/sourceRevision，config 直接为 object，version 缺省为 0.0.0，新安装 enabled 缺省 true，不增加 Cat revision CAS。`invoke.payload` 直接为 object，不接受 JSON 字符串替代；invoke 的 generation 可选，payload 缺省空 object。连接 pan owner 的 App 不通过公共 HTTP RPC 传递凭据；CatRuntime 在 `onAccountSaved`／`settingsChanged` 后向内部 Worker 发送 `management.sync`，由当前账号 owner 提供同步内容。

普通请求一次 JSON POST，成功 `{ok:true,contract:"cat.script.v2",value}`；value 是原业务对象、数组、标量或 null，不设普通 JSON 大小分流、总字节配额、正文压缩或自动加工。HTTP 取消和实际排空见 [公共传输](runtime-bridge.md#取消与清理)。

源码严格无 BOM UTF-8、非空，不设人为字节上限。同 installation/sourceRevision 的仍持有内容幂等，内容冲突报 INVALID_ARGUMENT，不存在版本报 NOT_FOUND，编码错误报 SCRIPT_PROTOCOL_ERROR。新完整上传只替换尚未采用候选，部分上传不能覆盖；字段前置拒绝不消费，安装取入后失败释放，重试须显式上传。当前执行版本、已取入操作及未采用候选各由实际所有者持有，不缓存全版本历史；卸载/关闭释放候选。

`install` 将实际给定源码原子写入普通文件 `sources/<importhash>.js`，设置的 `sourceHash` 只作为导入时的文件引用和内容标识；上传生成的可信内容 hash 在安装内复用，不接受用户提交 contentHash。不加密源码，不保护其字节不可变，读取时不比较历史 hash 或导入长度。显式重新导入会原子替换该文件，即使设置和导入内容标识未变也重新应用目标实例。不迁移旧 settings 记录，不提供内联源码回退。

### 安装管理参数与结果

以下为 `cat.script.v2` / `cat@0.2.0` 的管理方法。普通参数只取本操作需要的字段，额外字段不参与安装、网络、凭据或执行；成功结果通过完整 JSON value 返回。必要身份、执行材料及取消条件仍在实际操作处处理。

| 方法 | 请求字段 | 成功时解码后的结果 |
| --- | --- | --- |
| `install` | 必填 `installationId,sourceRevision`；可选 `config,version,enabled,name,sourceType,sourceUrl` | 一个 instance |
| `update` | 必填 `installationId`；本地源必填 `sourceRevision`，网络源不接受 sourceRevision | 一个 instance |
| `restart` | `installationId` | 一个 instance |
| `uninstall` | `installationId` | `{applied,failures:[{installationId,code}]}` |
| `probe` | 必填 `installationId,siteId,actions`；可选 `generation,siteApi,siteName` | `{result,checkedAt,playbackResolved,steps:[{operation,status,reason?}]}` |
| `start/status` | 空对象 | `{aggregate:{origin},routing:{providers,mappings},instances:[...]}` |

`cat.script.probe`（`apps/runtime/modules/cat-probe.mjs`）由客户端以 180 秒超时调用，在选定站点依次抽样探测 `home/category/detail/play/search`（含受控目录导航）；`result` 为 `valid`/`search_error`/`category_error`/`invalid`/`skipped`，`playbackResolved` 表示是否解析到实际的播放地址，而非网盘分享占位地址，`steps` 记录每步的 `{operation,status,reason?}`。执行期间遇到 `CANCELLED`、`STALE_SESSION`、`HOST_CLOSED`、`CLOSED`、`DISABLED`、`STARTING` 六个致命错误码立即中断并向上抛出失败；单个动作返回 HTTP 404 时记录为 `unsupported`，其他单步业务/网络错误记录至 `steps` 而继续剩余探测。

配置中心站点可返回 `skipped`，不将管理入口视为播放站点。支持内置接管的网盘分享可直接来自详情／导航，或由 `play` 回执返回；解析沿当前接管配置列举分享文件并取得播放地址，分开记录分享失效、提取码、账号鉴权与其他上游失败。地址解析成功不等于媒体播放验收。


启动入口收到 `{ sites: { list: [] }, pans: { list: [] }, color: [] }`、可选远端 `.config.js`（含 `exports.default`）中的 `server` 及显式 `config`，避免覆盖脚本内置默认站点配置。网络脚本没有显式 `server.url` 时，运行器按原 `sourceUrl` 推导同路径 `.config.js`，尊重 URL userinfo 的 Basic 认证后移除 URL 凭据，并接受 JSON 对象或 CJS 配置中的 `server.url`／`server.authorization`；探测失败或未提供有效 `server.url` 时仍使用原始配置。服务监听成立后，再为入口配置对象与 Fastify `srv.config` 补齐缺失默认命名空间：`baidu/quark/uc/y115/pan123ziyuan/bili/wuming/ali/tgsou/tgchannel/muou/leijing/wogg/livetovod` 对象、`baidu.cookie`、`sites.list/pans.list/color` 与 `server.url/server.authorization`，并安装 UC DB 非空 Cookie 保护。Fastify 实例识别时即在 `preValidation` 挂载 Cat `data` 请求体形状归一化。默认对象每次启动独立创建，不复制 pan owner 的账号或 Cookie。

失败包装为 `{ok:false,contract:"cat.script.v2",code}`，不附带 instance 或失败快照；成功或失败后均可用 `status` 获取权威状态。



`update` 内容相同返回 instance 的 `updateState:"unchanged"`、`updateError:null`，不刷新 updatedAt；已 ready 的实例不换代，停用项不执行脚本。若同内容更新抢占了尚未完成的候选，原先启用的脚本必须重新就绪后才能成功返回，generation、endpoint 和内存变量允许变化。内容成功变更返回 `updateState:"updated"`；失败返回错误包装，并在原安装上保存 `updateState:"failed"` 与错误码 `updateError`，保留旧源码、描述及时间。候选运行失败会先停止候选并等待真实退出，再恢复原先启用的旧源码；恢复的 generation、endpoint 和内存变量允许变化，因此失败后 state 可为 ready，而 updateState 仍为 failed；若恢复也失败，运行 state/error 独立报告。普通 `install/import` 的失败返回错误包装并保留原记录，不把它当作一次普通 update 来改写更新状态。

失败恢复的事务范围是源码和安装管理记录；私有卷继续属于同一个 installation，不复制或回滚脚本已经完成的私有数据写入。

停用／卸载可以取消正在初始化的更新，但尚未提交的后续命令不能改变旧安装的持久启用意图。因此失败更新先完整恢复原启用源码，随后在同一安装队列中执行停用／卸载；后续命令取消或保存失败时，旧源仍可调用。正常停用可能在更新回滚完成后再停止恢复的旧 Worker，两者不会重叠访问私有卷。关闭运行器不恢复实例。启停和 refresh 同时核对宿主实际启用状态，启用项还须 ready，不能仅因持久配置未变就跳过实际状态协调。

`import/update` 的下载由 Node 执行，保留用户提供的完整 URL，使用源码专用下载路径，最多5次重定向，完整保留实际传输及解压后源码，并沿用请求超时；取消等待连接与解压流真实关闭，不增加域名或安装数量白名单。非 2xx 返回 `HTTP_ERROR`，连接或响应中断为 `NETWORK_ERROR`，超时为 `TIMEOUT`，非法 UTF-8/BOM 为 `SCRIPT_PROTOCOL_ERROR`；语法或执行失败为 `SCRIPT_EXCEPTION`。这些错误均通过上述失败包装返回。

设置原子替换后若持久同步报告失败，返回 `COMMIT_UNKNOWN`，并按实际文件协调内存状态；已经提交的候选不回滚为旧源码，updateState 也不伪装为 failed。提交后的旧源码清理失败也可能返回错误而候选已经生效。遇到这些错误应读取 status，不能仅凭 RPC 的 ok=false 推断没有提交。

非法 raw 上传在受理阶段立即拒绝，不改变安装或消耗已有候选；runtime Buffer/network 的已受理更新发生编码错误，仍持久记录 failed/updateError。首次安装失败或取消不留下源码、卷或安装记录；在途 starting 可观察但不发布候选 sourceHash/sites。停用抢占首次安装后若目标不存在，返回 NOT_FOUND；卸载可清空返回。显式管理取消为 CANCELLED，实际替换为 STALE_SESSION。

## 持久设置

Cat 的网关配置、provider 映射和安装事实由运行器 owner 保存在 App 数据根的共享 SQLite typed tables/relations 中；native 所有权模式下可编辑来源意图由原生 owner 持有，运行器只保存实际安装事实，Node runtime 与原生 UI 通过共享 SQLite 与具体变更通知协作。

`port=0` 由系统选择聚合端口。独立运行器只有 provider 显式为 `true` 才接管；iOS／Windows App 的原生配置缺省开启五盘接管，显式 `false` 保持关闭。缺省值在读取时生效，不回写配置或迁移原生数据。

runtime 所有权的独立运行器也由 Cat owner 将网关设置、provider 开关、映射、安装管理事实及节点化配置写入 SQLite typed tables/relations。它与 native 所有权模式使用不同 owner rows；native 所有权模式的来源意图由原生 owner 持有，运行器只保留实际安装状态。没有 JSON 文档文件或整文档 JSON 数据库字段作为内部设置存储。

native 所有权模式下原生数据库提交后可通知运行器重读当前快照；刷新先校验设置结构，设置损坏时不发布部分状态、不覆盖有效快照。有效设置只对配置变更、新增、移除或失败的目标实例应用。五盘 provider 的有效接管方式改变时，先撤销旧执行代次，再通过既有安装生命周期排空并启动新代次，避免脚本复用另一方式下缓存的占位 token 或详情；不清除脚本私有卷。单纯映射或聚合端口变化有序发布到现有 Worker，不重读源码、不重启；其余未变实例同样保持。冷启动数据库真实 I/O／schema 错误明确返回存储错误；逐安装 config nodes 不在 ready 中全解码，只在所选实例实际装载时解码，坏配置只使该实例失败。禁用实例不消费 config，无关编辑／刷新沿用未消费配置的原节点，不能把坏值写成空配置。typed 设置根／script 根仅保存声明字段，不承诺任意扩展永久保留；config 内实际 JSON 值保留精确数值。

安装管理元数据、启用状态及最后成功的 sites 由运行器 owner 持久化；原生客户端不保存第二份安装权威。客户端视频源开关、排序、检测结果和删除标记由对应原生 owner 负责。普通管理应调用上表方法；`refresh` 只应用当前数据库状态，不下载网络源，也不提供 `update` 的候选失败恢复事务。

importedAt 和 updatedAt 均为 epoch 毫秒或 null。新安装成功时记录 importedAt，updatedAt 初始为 null；显示修改时间取 `updatedAt ?? importedAt`。内容成功改变才记录 updatedAt；编辑、无变化、失败、启停和重启不刷新。updateState 只允许 idle/updated/unchanged/failed，updateError 在 failed 时为错误码字符串，其余为 null。首次成功导入为 idle，成功重新导入按内容是否改变为 updated/unchanged。

`start` 完成数据根、设置读取和聚合 server 监听后返回与 `status` 相同的快照，各已启用脚本随后在各自 Worker 启动；慢实例不阻止另一实例或 status，不增加并发数量配置。每个目标实例启动时读取一次当前源码，验证完整输入并解码，不做全量源码预检；禁用实例不读取源码，也无需创建 host revision。源码缺失、非法编码或引擎语法/执行错误只使对应实例失败并列入 `failures`，不阻止聚合入口或其他实例就绪。runtime 所有权模式允许合法手工编辑后重新启用或冷启动运行；运行中不监视文件变化。native 所有权模式还校验来源文件摘要，不能用改写旧文件代替保存新意图。

每个 enabled installation 使用独立 worker thread 直接运行 CatSession、Node 脚本、私有卷访问和 listener；主线程保留 ScriptHost 记录、CatRuntime 网关、SQLite 设置 owner 与平台适配器。每个安装维护运行期内单调递增的实例 `generation`（取不小于来源／输入 revision 且严格大于本安装上一运行代次的正整数），卸载或运行器关闭时清理该代次状态；每次重启或网关重绑均推进新 `generation`，使下游能够准确识别代际变化。实例就绪即可调用；尚未启动、正在替换或存在活跃已启用候选应用／恢复任务的实例在状态判定中享有最高 `starting` 优先级（优先于历史失败态与旧实例停用态），确保重启与失败恢复窗口全程对外报告 `starting`，不短暂误报 `disabled` 或 `failed`。对 `starting` 实例的 `invoke`、管理和会话访问立即返回 `STARTING`，不隐藏等待；聚合 HTTP 入口对 `STARTING` 返回 503。禁用实例的调用和管理访问返回 `DISABLED`。

`start` 除完成冷启动初始化外，还对当前已启用但处于 `failed` 态且无活跃管理／替换事务的实例触发确定性后台恢复。已启用候选进入应用流程时立即清除旧失败标记并广播状态变化，失败记录错误码后同样广播状态变化；单实例启动后的站点投影回写仅提交当前目标安装记录，避免多实例并发启动或重启时互相引发存储冲突。同 installation 的安装、启用、刷新目标和卸载有序，设置提交按发布顺序处理；不以全局初始化队列阻塞其他 installation。与目标一致的实例不重复启动。每次切换先等旧 Worker 和资源真实退出，再在同卷启动候选；update 失败恢复旧源码，refresh 失败则报告真实 failed。正常运行变量自然保留，不保存/恢复执行内存，不新增闲置回收。

## 原生来源意图直读

App 以 `configurationOwner: 'native'` 装配 `CatStorage`，经 `openDatabase` 直接读取 `cat_settings`、`cat_providers`、`cat_mappings`、`cat_mapping_aliases` 与 `cat_scripts`，并按安装身份与 `cat_installations` 的运行器事实合并；磁盘意图 `disk` 与已经发布的 `value` 分别表达持久事实和生效配置，不向脚本授予数据库访问。`settingsChanged(change)` 按 sections、scripts 和 providers 读取目标并更新，未变 Worker 不重启。共同保存与通知语义见[原生设置契约](../common/settings-storage.md)，iOS 文件保护见[存储](../ios/storage.md#数据模型与-owner)。

原生关系行投影为端口、五盘接管、别名映射与脚本意图，缺省五盘接管均为 true。每条 script 的当前输入为 `installationId,name,sourceType,sourceUrl,localPath,localHash,enabled,inputRevision`；`inputRevision` 为正安全整数。网络源使用 HTTP(S) `sourceUrl`，不读取无关 `localPath/localHash`；本地源持 SHA-256 `localHash`、空 `sourceUrl`，可由受信平台提供绝对 `localPath`。iOS 固定 `localPath:null`，获准输入交接到同一运行器的 `sources/<localHash>.js`，不另建源码或安装仓库。

意图及安装事实按结构值比较，JSON 对象成员的编码顺序不构成来源变化；源码摘要按实际源码字节计算，原生设置提交使用数据库 revision CAS。

`data/runtime/12_cat_runtime.sql` 中的 `cat_scripts` 是来源配置事实；`cat_installations` 及其所属关系只记录运行器实际装载的源码身份、版本、私有配置、装载状态与站点投影，不重复保存来源名称、类型、地址、启用意图与输入 revision。App 由原生配置 owner 写入 `cat_scripts`，运行器直接读取；客户端不复制安装或站点目录。`loadedIdentity` 绑定实际采用的类型、输入 revision 及 URL／本地摘要，和当前意图分别保存；公开状态增加 `inputRevision`，不公开 `localPath/localHash`。这些事实保存在共享数据库，不生成内部 JSON 文件。

冷启动及 `cat.sources` 通知重读意图。已启用项尚无实际源码、输入身份改变或文件缺失时，由 Node 按当前意图读取本地输入或下载网络来源，再验证并装载；本地切网络不会拿旧本地文件冒充新网络输入。通知发起的实际应用归模块生命周期管理，不因短通知请求结束而取消；迟到结果核对最新输入身份，不能覆盖后保存意图。原生保存成功不代表安装或 ready，客户端清单仅采用匹配当前 `inputRevision` 的 ready 状态。

`cat.sources` 通知只等待设置发布屏障：唯一 owner 完成原生设置及安装事实重读，经 `configureGateway` 发布 `settings.value`、聚合端口，撤销接管方式已变化的旧执行并受理替换，其余 Worker 按序收到设置快照后，才向后续 film owner 确认。film 因而按新 routing 更新缓存与可用源；已经发出的普通短请求照常结束，不会在后台 refresh 尚未发布时误读旧配置。通知不等待后续慢来源下载、安装或 generation 启用；这些任务仍归模块 pending 生命周期。发布前的读取／发布失败使通知失败，关闭取消该屏障，均不留下未决等待。

HTTP `install/import/edit/enable/uninstall` 在native 所有权模式返回 `PERMISSION_DENIED`；`update` 只提取 installationId 并更新当前已保存输入，附加 sourceRevision 不被读取。状态、重启、调用及显式管理同步仍由运行器执行。runtime 所有权的独立入口使用 standalone schema 的运行器来源关系及 HTTP 写入，不隐式探测或迁移原生设置。

源码及私有卷仍只由运行器管理。旧源码回收同时保护安装事实的 `sourceHash` 与当前原生意图的 `localHash`，包括尚未装载或停用的输入；不扫描删除未知文件。来源意图移除后由运行器清理对应安装事实与资源，不由客户端直接改安装文件。

## Worker 中的直接 Node 执行

每个 enabled installation 使用独立 Node Worker/V8 isolate，CommonJS 命名上下文由 Node `vm` 承载；不使用 QuickJS、QuickJS handle 桥或第二层字节 JSON/Base64 编码。该拓扑承担上文所述的端侧轻隔离与资源归属，不以 `vm` 宣称恶意代码安全沙箱。LX/source 的 native QuickJS 拓扑见 [公共运行器](script-runtime.md)。

Cat 的受控 CommonJS loader 解析 Node 内置接口，以及安装在其物理 `node_modules` 内并有 CommonJS `.js`／`.cjs`／JSON 入口的包和子路径；双形态包使用其 CommonJS exports 条件。拒绝 `@meowfilm/*` 工作区包、node_modules 之外的任意宿主包、原生 `.node`／`.wasm` 入口、`child_process` 与 guest `worker_threads`。不按三方 npm 包名或包依赖边设白名单。CJS `require` 提供 `resolve`、`cache`、`main` 和标准 `MODULE_NOT_FOUND` 可选依赖探测；SDK 模块内的相对 `require.resolve` 与 `require` 使用同一包子路径解析，JSON 模块解析成功后缓存项的 `loaded` 为 `true`。portable SDK realm 只允许已登记的精确 `/sdk/<package>/<path>` identity 在同一 `packageRoot` 内复用；它不把该 identity 当宿主绝对路径，也不放开未登记或跨包路径。当前受控依赖闭包见 `packages/script-host/package.json` 与根锁文件。全局 `CryptoJS` 及 `crypto` 同时提供 CryptoJS 算法、Node `node:crypto` 与 WebCrypto；它们是同一 Worker 的值投影，不另开宿主权限。process 保持 Node 类型身份，但 env、路径和文件访问沿投影边界；不向脚本发布主进程会话密钥、平台账号或宿主文件能力。

Buffer、typed arrays、KeyObject、X509Certificate、ECDH、Web 事件、Promise 和 stream 在 Worker 内使用真实 Node 对象。公开算法和 base64url 语义遵循 Node；显式 Base64 编解码工具仍可用，但不是运行器传输通道。os/platform/arch/cpus/内存字段采用 Node 实际含义，不伪造 guest 堆余额。不存在单实例内存配额、粘性耗尽或 OOM 自动重启。

每个入站 HTTP 交换有独立取消和传输所有权；正常 finish 后的 close 不取消成功调用。不同调用可同时等待 I/O。请求回调创建的 timer、出站网络、Agent、stream、fd 和后台 Promise 归实例所有，按自然完成或实例 stop 回收；正常返回不撤销后台网络。主动取消关闭当前传输并拒绝迟到结果，不把仍运行的物理任务当作已结束。

所有资源登记在所属生命周期，一次终止后等待真实 close，再解除所有权。清理失败如实返回 SCRIPT_CLEANUP；有界清理超时仅留下不持有 session 图的迟到错误守卫，不通过重复 destroy/off 隐藏失败。finish/close 监听器在传输所有权释放前执行。实例停用、更新、卸载和关闭回收所有残余资源与 Worker。Cat Worker 的 `unhandledRejection`、`uncaughtException`、后台 callback 异常及局部 listener/连接错误只采集结构化诊断与 Debug 错误详情，不终止或自动重启 Worker；单次调用取消或超时只关闭当前请求作用域，不进行探活强杀。初始化失败或实例停用/替换/关闭仍按其所有者完成回收。

原生 Timeout 的 `refresh()` 再激活仍归原实例，对象/数字 clear、`close()` 和 `Symbol.dispose` 同步解除登记；正常完成不长期保留回调。端口探测、HTTP/2 connect、注入网络 timeout 与 diagnostics_channel 的订阅回调保留注册请求的归属；同步抛错和异步拒绝不升级为 Worker 未捕获异常。diagnostics_channel 仍使用 Node 原生频道与派发，module/channel 订阅和移除保持同一身份，实例 stop 解除其订阅。

同样的归属覆盖真实 Writable、socket、HTTP 和私有文件流的 write/end 完成回调、HTTP/2 ping/settings ACK 及 HTTP Agent 连接回调；取消和 stop 仍交付必要终结回调以完成真实资源关闭，不让它们继承 stop hook 的权限。diagnostics_channel 的 bindStore 保持同步 transform、ALS 值及替换/解绑行为，stop 解除实际 store 绑定。net/tls connect 与 HTTP(S) listen 的 callback 按原函数身份注册为一次性 listener，可通过 removeListener/off 移除；listen 的请求归属不改变 server 的实例资源所有权。

`stream.pipeline/finished` 的完成回调同样保留注册归属、原生参数和返回值，`finished` 返回的 cleanup 仍能解除监听；别名、Promise API 与 `util.promisify.custom` 沿用 Node。已发起的异步 crypto/zlib/DNS 操作在 stop 期间仍交付真实完成通知，合作 stop hook 可等待其完成后持久写入；通知不获得 stop hook 的权限，物理任务仍在实际结算后解除登记。

聚合入口请求体、listener 响应、脚本 `fetch` 响应体与普通调用结果均没有由内存配额派生的字节上限。媒体代理继续流式背压，不把媒体转成控制 JSON。注入网络适配器若解压响应，会移除失效的压缩编码/长度头，损坏压缩体报告网络失败；请求头规范化接受字符串、数字／布尔标量及字符串数组并忽略 `null`/`undefined`，仍拒绝禁用连接头与控制字符注入。脚本域 `fetch` 在重定向时仅于方法重置为 GET 时剥离请求体实体头，并在目标主机变更时移除旧默认 `Host`，完整保留脚本显式传入的跨源 `Authorization`、`Cookie`、`Origin` 与 `Referer`。不能以移除配额为由改变错误或取消归属。

Cat `fetch` 仅对已支持的 Content-Encoding 执行解压；未知编码保留原字节、状态和响应头，不采用注入普通网络适配器的 `UNSUPPORTED_OPTION` 拒绝规则。

iOS 的固定 NodeMobile 18 不通过内置 Web 值 getter 间接启动 Undici/WASM；构建只打包锁定的纯 Web 值模块，现有 managed HTTP、原生字节／流与取消资源归属不变，见 [iOS 架构](../ios/architecture.md)。其他平台继续使用其 Node 原生 Web 值。

启动不注入 `CATVOD_DISABLE_AUTOSTART`。运行器先执行脚本顶层，并在等待窗口内识别已经登记监听的服务；已监听时直接进入配置读取，不再调用入口。顶层尚未监听时先尝试显式导出／强启动信号入口及其包装器；最多尝试 12 个候选，单候选监听等待窗口为 7000 毫秒。已有明确导出／强启动信号入口或 direct spider 动作时，不再盲调无启动信号的普通内部函数；仅在尚无候选也无 direct spider 动作时，才回退弱信号入口与新增全局函数。候选耗尽且均未监听成功时抛出首个主候选的真实异常。候选入口或框架插件在服务实际开始监听后抛出的后续预热异常仅采集诊断，只要能读取到有效站点配置即继续完成启动。辅助 Fastify 实例的 `ready()` 拒绝只记录诊断；若没有任何可用监听或有效配置服务，启动仍如实失败。Fastify 实例识别时即在 `preValidation` 挂载请求体 `data` 形状归一化，服务监听成立后再补齐入口配置与 `srv.config` 默认命名空间并安装 UC DB 非空 Cookie 保护。入口发现仍不执行源码静态表达式或按脚本名／作者名白名单判断。

没有服务启动入口时，CommonJS 对象中自有的函数导出就是 direct spider 的 action 表面；不以少数核心动作白名单判断，扩展 action 同样发布，但 `start`、`stop` 和配置页面控制名不作为业务 action。direct `detail` 优先接收标准请求的 `id`；调用方只提供 `ids` 时仍原样传递该值。未导出的原型成员不能被当作 direct action 调用。

Fastify 通过标准 `fastify.initialization` 诊断频道和 `onRoute` hook 收集实际方法与完整路由，按服务端口及 site API 前缀发布 `actions`／`methods`。中文路径按 URL 段解码比较；显式声明的非空 `site.actions` 具有最高优先级，具有精确 Fastify 注册路由的方法表保持精确；其他来源（包括非 Fastify HTTP 服务、通配／opaque 路由及未发现静态路由的脚本）发布标准 Cat 动作 `init/home/homeVod/category/detail/play/search/proxy/action`，`searchable` 明确为 0 或 `false` 时省略 `search`。客户端 `actions` 是能力展示与探测提示；HTTP Cat 调用不再由静态 `actions` 白名单拦截，仅拒绝无效动作名及 `config/full-config/website` 管理路由，其他动作转发至 site API。`methods` 仅发布真实发现的 HTTP method，可为空或只包含部分动作；未知方法只在实际调用处按 `POST` 处理，不写入描述表。Fastify 启动等到框架 ready 及配置服务真实监听后才读取配置。

没有框架注册信息时，在所属 Worker 内按需使用 Acorn 解析脚本源码，只识别常量模板／拼接、明确路由调用、`METHOD path` Map 和首尾锚定且动作枚举明确的正则分派。绑定按词法作用域解析，不执行表达式、不扫描字符串内的伪路由、不按固定动作列表猜能力。`/sdk/` 三方包源码不纳入启动路由扫描。解析后的 AST、启动源码引用与临时路由记录及时释放。

每个 site 首次非 `init` 真实站点请求前单飞执行一次自动 `POST /init`；已发现 `init` HTTP 方法时使用该方法。自动 POST 返回 404 且没有已知方法时再尝试一次 GET。POST 与可选 GET 共用独立的 `min(10000, initTimeoutMs)` 毫秒预算，并发调用等待同一单飞任务的剩余期限。自动初始化自身的 HTTP 错误或超时不直接返回给业务调用方；只要会话没有关闭，此次尝试结束后即由 `CatSession.initedSites` 记录该 site 已尝试，不再重复。调用方取消只结束自身等待，不取消共享初始化；会话关闭则取消初始化。用户显式调用 `init` 时仍按普通业务请求透传；成功后也记录为已初始化。本地网盘播放直接返回及前置校验拒绝不代表初始化完成。

Worker 通过当前 RPC 的 `invokePhase` 回执通知主线程进入 `auto-init` 或 `business` 阶段，不在主线程维护第二份站点初始化状态。自动初始化阶段的主线程看门狗使用 Worker 报告的剩余期限加清理预算；实际进入业务后，Worker 内的请求作用域和主线程看门狗各自从该时刻启动完整 `timeoutMs ?? requestTimeoutMs` 预算。阶段只能向前推进，已取消、已完成或退役会话的回执不重新启动计时。

标准 Cat HTTP `category` 输入为 `{id,page,filter,filters}`，`search` 为 `{wd,quick,page}`，`detail` 为 `{id}`，`play` 为 `{flag,id,flags}`。HTTP 服务保留这些字段；direct spider 在调用边界转为其位置参数，亦接受直接调用习惯的 `tid/pg/extend`。明确路由方法优先于只有路径的比较、switch 或正则分派证据，启动期不同加载源码也统一合并；只有调用处没有明确方法时才使用 POST 缺省，不因同路径方法保护将 GET 改成 POST。同一路由实际同时声明 GET 与 POST 时仍优先 POST，否则使用其实际注册方法；GET／HEAD 将字段编码为查询参数，对象与数组使用 JSON，不丢弃输入。

启动期通过受控 `vm` 接口动态执行的源码及框架注册也参与发现，仍留在同一 Worker，不保留额外完整源码或按动作数量截断。整份源码在完整上传和 ScriptHost install/update 验证编码和身份，不设字节配额；运行期动态代码不扩大已发布能力。

HTTP 请求与 `url.format` 仅消费实际使用的字段，库自用 transport 元数据、循环对象和无关 getter 不成为额外权限。`lookup/fd/socketPath` 及替换受控连接的 `createConnection` 仍拒绝；显式受控 Agent 或 `agent:false` 按 Node 建连，其不消费的请求级 createConnection 不执行。HTTP 模块和 URL 协议错配保留 ERR_INVALID_PROTOCOL，不自动替换协议。框架 inject 在 Worker 中使用 Node HTTP/流语义，不为模拟请求额外开启端口；真实 headers/rawHeaders 的对象身份和解压器修改保留。

TLS 证书链可保留循环引用，缓存的真实 KeyObject 可跨请求使用；不再通过桥导出重建或要求私有句柄回执。公开加解密能力不扩大文件、环境和私有卷权限。脚本沙箱内的 `crypto.privateDecrypt` 优先执行原生 Node 实现；当底层运行环境默认禁用 `RSA_PKCS1_PADDING` 且脚本显式请求 `RSA_PKCS1_PADDING` 时，沙箱在受控边界内以 `RSA_NO_PADDING` 结合 RFC 8017 EME-PKCS1-v1_5 填充校验完成等价私钥解密，任意模长、密文长度或填充结构不合规时如实抛出解密异常，不在宿主进程层面全局放宽安全开关。

`onDiagnostic` 只报告固定错误类别、稳定代码和受限符号/位置。验收工具可显式启用默认关闭的 `onScriptError`，瞬时归因原始消息后丢弃正文；它不改变结果或权限，异常原文不进入产品报告。

旧服务器模式的 `/msg` Dart bridge 不存在，`catDartServerPort()` 固定返回 `0`。账号和 profile 由私有卷及明确的管理同步持久化，不能把脚本主服务端口误报为并不存在的 bridge 端口。

`fs` 和 `fs/promises` 只映射 installation 私有卷：

```text
<dataRoot>/volumes/<installationId>/
```

- guest 路径为虚拟 POSIX 路径；不接受盘符、反斜杠、设备名、链接、hardlink 或卷外 realpath。
- `/source.js` 是当前源码的只读挂载，不暴露宿主路径或 fd。
- 内容写入、可写 fd 关闭和流关闭执行实际 flush；rename、copy 和元数据修改在平台允许的文件句柄上刷新。Windows 的 FlushFileBuffers 需要可写句柄，只读文件仍遵循原生 Node 的元数据、copy 和 rename 语义，不为额外 flush 要求写权限。停止、更新、端口变化和进程重启保留私有卷。
- 私有卷身份只绑定 installationId，不绑定源码 hash、generation 或请求端口。

## 网络与监听

### 地址与连接归属

网络访问不区分公网、私网、链路本地、回环或 `.local`／`.lan`／`.internal` 等名称，也不维护域名授权或 origin 白名单。DNS 答案不过滤；有平台网络适配器时 DNS 不可用，以适配器归属为准。

- `socketPath`、fd 仍拒绝；guest 自定义 `lookup`／`createConnection` 仍拒绝。这些是文件／IPC 与连接控制边界，不是地址限制。
- 实例已登记的 listener 端口和别名仍映射到该实例的实际端点；HTTP 自调用仅附加内部 request scope，用于取消与资源归属，进入脚本前移除。普通外部请求不需要 scope，过期内部请求不能升级为实例 root。HTTP、HTTPS、net、TLS 自调用必须与 listener 协议一致，协议错配报错。
- 未登记的回环端口按真实目标直接连接，不附加内部 scope 或访问凭据。该规则同时用于 `http.request`、`outboundURL` 与 net/tls `connection`。调用输入的 Host／Origin／Authorization／Cookie 保留，URL userinfo 按 HTTP Basic 语义处理，不从其它实例取得凭据。

### Listener 与实际端点

脚本的 HTTP(S) 服务全接口监听；对外调用不按 Host、Origin、回环来源或启动密钥检查准入。首个真正调用 `listen` 的 HTTP 或 HTTPS listener 成为主服务；运行器预留 HTTP listener，并为未使用预留 listener 的主服务及其他 listener 分配实际端口。脚本请求的固定端口仅登记为该实例内别名，因此多个 installation 可同时请求同一端口。主服务配置省略端口时，按协议将默认 80 或 443 映射到该服务。脚本自调用、`server.address()` 和 Cat 输出中的已登记本地 URL 使用实际端点。HTTP、HTTPS、net 和 TLS 自调用必须与 listener 类型一致，未启动或协议错配的本地端点不做降级映射。

### 服务配置与认证

运行器读取 Cat 配置时会在该 installation 已登记的 HTTP(S) listener 上依次尝试 `/full-config` 与 `/config`，并以实际返回有效站点配置的 origin 解析相对 site API、选择主要管理端点，不把一个辅助 listener 的 401 当成其他 listener 不可用。站点配置解析允许 `site.api` 携带查询参数，自动跳过混合订阅中非 HTTP 或不可路由条目而不使整份配置失败，重复 `site.key` 按首次有效项确定性去重。

对于明确提供 `internalAuthSecret` 的 Fastify 本机服务，通过脚本自己的 `x-internal-auth` 约定调用；该值留在当前 guest，不作为运行器凭据发布，也不发送到其他实例或上游。它不是运行器网络准入机制；未提供该内部调用约定的脚本、交互式页面账号及上游账号仍遵循各自鉴权。

### 端口探测与 TLS

`net.createServer` 只兼容脚本启动时的端口可用性探测：它在 installation 私有的虚拟端口空间中提供 `listen`、事件、`address`、`close` 和 ref/unref 语义，不创建可接收入站数据的宿主 TCP listener。探测关闭后，同一虚拟端口可由受控 HTTP(S) listener 接管；运行器不因此开放任意 raw TCP 服务能力。客户端侧 `tls` 模块另提供 `createSecureContext`、`checkServerIdentity`、`rootCertificates`、`getCiphers` 及默认密码套件／版本只读属性，不开放服务端监听。

调用本 installation 已登记的本地 HTTPS/TLS listener 时运行器允许自签名证书。外网 HTTPS、TLS 和 HTTP/2 默认启用证书链校验，完整保留并透传脚本显式传入的 `rejectUnauthorized`、`checkServerIdentity` 及常用客户端 TLS 选项（`servername`、`ca`、`cert`、`key`、`pfx`、`passphrase`、`ciphers`、`minVersion`、`maxVersion`、`ALPNProtocols`、`session`、`family`、`secureOptions`、`secureProtocol`、`ecdhCurve`、`sigalgs`、`dhparam`、`secureContext`、`honorCipherOrder`）；当调用方未显式传入 `rejectUnauthorized` 且当前脚本沙箱内 `process.env.NODE_TLS_REJECT_UNAUTHORIZED === '0'` 时，按沙箱声明关闭证书校验。此选择不会向脚本开放宿主环境或进程能力。

## 聚合入口、页面与代理

运行器状态返回：

- 聚合 Cat origin，不发布或要求访问 token；
- 每个 instance 始终包含 `installationId,generation,state,version,sourceHash,error,sites`，并增加 `name,sourceType,sourceUrl,enabled,importedAt,updatedAt,updateState,updateError`。state 为 `disabled`／`starting`／`ready`／`failed`；enabled 是独立的持久启用意图，不从 state 或更新结果反推。
- sites 保留 `key/name/api/actions/methods` 及已有 discovery，并派生暴露 `isConfigSite`：依据 `api` 路径段及规范化后的 `siteKey` 识别配置站点，不依赖显示名；该标记不新增持久化 schema 列。未就绪或停用时返回最后成功保存的描述，首次尚无成功发现时为空。候选未提交时不发布其 sourceHash/sites；运行中的端口、generation 不作为持久安装或站点主键。
- 仅 ready instance 另有当前实际 endpoints；`managementUrl` 仅在实例就绪后，对通过本地 `/website` 可达性探测的实际服务端点发布，且地址直连脚本本机 `127.0.0.1` listener，不经 `/proxy/...`。未提供 `/website` 管理页的脚本不发布 `managementUrl`。

### 媒体代理

聚合入口只处理 `/cat/<installation>/<site>/<operation>` 和 `/proxy/...`，不要求 access header 或 URL 授权图许可。代理路由标识只还原真实 listener、installation 和 generation；普通 path／query、管理样式路径与正常 HTTP(S) 子资源不设访问名单。媒体方法为 GET／HEAD，OPTIONS 返回开放的 preflight，其他方法为 405。aggregate 收到 `Access-Control-Request-Private-Network: true` 时返回 `Access-Control-Allow-Private-Network: true`；该请求头缺失或为 `false` 时不发送此同意头，preflight 仍开放。代理保留状态、Range、必要响应头、取消和流式背压；转发时仅剥离 hop-by-hop 头、内部 `x-meow-request-scope` 与聚合入口默认 `Host`，完整保留媒体请求显式传入的跨源 `Authorization`、`Cookie`、`Origin` 与 `Referer`。Location、HLS URI 与 DASH 引用按真实上游基址解析，本地 listener 继续准确映射，外部清单子资源沿原媒体请求转发。

地址和内容类型未声明清单时，代理在解码后的前 64 KiB 内增量识别 HLS 标记或 DASH 的 `MPD` 根元素，压缩响应探测期间暂存的原始数据不超过 8 MiB。XML 声明、注释与根名可跨块，声明与注释本身不表示 DASH。判明非清单或预算内仍不能确定格式时，按原始字节转发，普通弹幕 XML 不作清单改写。

聚合 Cat 调用的连接作用域只传递客户端断连取消，不设置覆盖全部阶段的总定时器。请求体读取有独立的 `requestTimeoutMs` 预算，读完即释放；宿主启动、账号同步等待、自动初始化与主业务按各自所有者处理，读体和准备耗时不扣除业务预算。

### 管理页面

脚本管理页面的 `managementUrl` 只在就绪后发现可达的实际 `/website` 端点时发布，并直接指向脚本本机 `127.0.0.1` listener，不经过聚合 `/proxy/...` 路由。没有管理页的脚本不发布该字段。该 URL 没有 cookie bootstrap、管理 Cookie 或 Origin／Sec-Fetch-Site 检查；listener 与 aggregate 均提供开放 CORS。只有携带 `Access-Control-Request-Method` 的 OPTIONS 是预检，普通 OPTIONS 动作仍交给脚本已声明的路由。页面按原路径加载 HTML、JS、CSS 和 AJAX，运行器不解析或重写页面正文，也不剥离源自己的 Cookie／Set-Cookie。来源自行实现的账号认证不因此变成运行器访问门禁。

## Cat 输出与 provider 拦截

脚本 Cat 根对象及未知字段默认原样保留。有效 ClearKey `drm.key`（JWK Set JSON 或 `kid:key` 键值对）会转换为播放端使用的 `drm.clearKeys`；不合法或无法识别的值保留原字段，由播放端按 DRM 输入错误返回。宿主不在 Cat 根对象植入私有 `_meow` 包装，不会返回 `{cat:{...}, own:{...}}` 两份数据，也不在 Cat 脚本宿主层做额外 M3U8 清单预读；清单清洗与解密由下游影视播放服务按需处理。Cat 代理转发媒体清单时在解码前校验原始 UTF-8 字节，移除首 BOM 并保留内部 BOM、合法 U+FFFD 与非 ASCII 文本；非法输入不会被替换字符掩盖，Cat 清单错误继续为 `INVALID_RESPONSE`。

### 回执与会话身份

调用开始时即绑定原 session/generation。主调用的成功与失败回执在返回前均核对原 session 仍为当前有效实例；停用、更新、重启、卸载、实例失败或关闭使其失效后，调用以生命周期错误结束，不发布退役代次的结果，不把退役失败当作仍有效实例的普通阶段错误，不探测或重放调用。原调用信号取消仍为 `CANCELLED`；未关闭运行器中已退役的 session 返回 `STALE_SESSION`。仍存活实例的普通 HTTP 失败等保留原错误语义，不按错误码一概判为失效。

成功但没有正文或仅含空白的响应（例如 void `init` 或未提供搜索结果）返回 JSON `null`，不伪造列表；JSON 解析前去除首 UTF-8 BOM，非 JSON 的文本响应保留为字符串，声明 JSON 却返回非空无效 JSON 仍报错。已声明路由返回的 404 属于脚本 HTTP 响应，不冒充宿主缺少 API。常规 Cat 输出保留 `vod_play_from`／`vod_play_url` 和脚本自己的未知扩展字段。Fastify、direct spider 的错误及 HTTP JSON 的明确错误字段按所属请求输出脱敏诊断，只保留固定分类与受限错误码，不输出原异常文本；HTTP 状态、脚本错误与真实网络证据分别保留。

### 调用内网盘接管

百度、夸克、UC、天翼和移动的开关控制当前调用内的网盘请求接管。只在携带 `panShares` 的 invoke scope 内生效，不拦截管理同步或全局登录流程；非网盘域继续原网络。开关开启时，分享页、token 和目录接口本地返回协议占位，捕获分享码和提取码供输出规整；接口未知、身份不足、解密失败或多分享归属冲突时返回固定 `PAN_INTERCEPTION_UNSUPPORTED` 结构化失败，绝不静默转发真实请求。CatSession 在脚本成功和失败回执处都检查本次拦截失败；空详情、opaque 播放 ID 或同次调用的另一个成功分享不能掩盖失败，客户端收到同一错误码并提示关闭对应接管后重试。开关关闭时才执行原脚本网络。不在捕获层实现 provider SDK、真实目录读取、登录、转存或取址。

`fetch` 复用受控 HTTP(S) 入口；HTTP2、`net`／`tls` 和 HTTP(S) Agent 的直接连接没有占位协议，在相同 invoke／已启用 provider／网盘域条件下，于创建原生连接之前返回 `PAN_INTERCEPTION_UNSUPPORTED`。先前全局建立的 HTTP2 session 发起 request／ping／settings、其 stream 写入，以及 `net`／`tls`／Agent socket 的 `write/end` 也按资源原目标重新检查本次 scope；关闭开关、全局管理和非盘域保留既有行为。`dgram` 未作为脚本能力导出。

### 分享身份与输出规整

开启接管的分享按 `provider + shareId` 归并为 Cat 标准分享 URL episode；`vod_play_from` 使用“平台名-分享码”，不在名称中显示提取码；同一分享的原画／极速线路不重复呈现。`vod_play_from` 与 `vod_play_url` 按两者分段数的较大值对齐遍历，并允许 `vod_play_from` 缺失但 `vod_play_url` 包含有效分享链接，不因尾部多余分隔符或省略线路名跳过网盘规整。分享身份以直接分享 URL 或本次调用已捕获的绑定为准。输出规整与拦截器共用同一绑定，可识别文件名标记、token、数值文件／分享 ID，以及播放值中 URL 查询参数、JSON、URI 和 Base64 载体的准确引用；天翼数值 ID 拼成 URL 也替换为标准分享入口，不同时保留旧脚本播放路径。相互冲突或未知的占位标记、以及无法回填的已启用托管网盘占位符返回 `PAN_INTERCEPTION_UNSUPPORTED`，不能为任意不透明标识猜测分享归属。

本次捕获但尚未归属的分享可为无播放条目且非目录项的单条详情提供按需入口。已准确交接的分享可与目录项（`vod_tag: "folder"` 或含 `vod_navigation`）及真正的非网盘直连／采集线路并存；`PAN_INTERCEPTION_UNSUPPORTED` 仅在已启用接管的网盘占位符自身无法回填，或明确指向已启用托管网盘域名的不透明播放值无法与本次捕获或已交接的同平台分享完成交接时触发，不因混合源中的目录节点、非网盘不透明线路或详情阶段仅预探分享而未输出占位符拦截整次输出。批量详情只绑定各条目能证明归属的分享，不广播历史捕获。身份解析不消费 URL／JSON 的无关 metadata 字段，不因其中的数值或标记拒绝准确引用。显式空提取码以本次捕获为准，同分享多个直接 URL 优先保留非空提取码；资源坐标对应规整后的线路。未接管线路保持原 Cat 协议。拦截和规整都不列盘、转存或取址；真实目录、文件和取址仅由客户端展开／选播或智能播放需求触发 pan owner，线路标签不作为站点或网盘身份。

### Provider 占位协议

占位协议覆盖夸克／UC `share/sharepage/token` 与 `detail` 及 `clouddrive/file/sort`、`clouddrive/member` 登录探针，UC 分享页 Cookie，百度分享页的 `yunData`、`share/verify` 的 `BDCLND`、`share/list`、脚本调用内 `api/loginStatus`、`/s/<id>` 与 `/s/?surl=<id>` 路径，天翼 `getShareInfoByCode.action`／`getShareInfoByCodeV2.action` 与 `listShareDir.action`，以及移动 `IOutLink/getOutLinkInfoV6` 及旧版 outlink 接口。天翼 API 按 `Accept-Encoding: br` 返回 Brotli 压缩占位。移动支持嵌套 `getOutLinkInfoReq`，明文 JSON（`plain-json`）、JSON 字符串包装的 AES-128-CBC（`aes-json-string`）及原始 AES-128-CBC（`aes-raw`，IV 前缀）请求；响应保持对应明文／密文格式，并支持 `139.com` 与 `/p/i/` 路径。

夸克／UC 列表同时提供顶层 `metadata._total` 和 `data.metadata._total`，均为占位文件数 `1`。占位文件名携带仅供脚本调用闭包内解析的 share 标记；百度和天翼另返回稳定且安全整数范围内的数值 share/file ID。准确绑定由 CatSession 在本次 invoke 内持有；单次 invoke 的 `panShares` 只记录本次实际使用的分享，不把其他调用的全部捕获混入详情；不能跨站点借用绑定，也不用“最后一个”或唯一历史分享推测无身份列表。显式分享码可直接捕获；其他列表须带该站点已发出的绑定身份，冲突则失败。公开 Cat 项目输出为可往返解析的标准分享 URL；下游 film 对五盘模式仅在宿主接管已启用时按 `provider`／分享身份走 `pan.list` 与 `pan.play`，否则仍调用该脚本的 Cat `play`。

### 绑定生命周期

绑定不持久化，不读取或清理脚本私有卷中的缓存。新 generation 不恢复旧执行快照；无法归属的显式占位 share 标记报错，脚本仅将纯数值占位 ID 单独落盘后跨代复用不在绑定契约内，不凭数字范围猜测真实文件身份。占位名称、大小和时间只用于让脚本完成详情流程，不代表真实媒体质量或目录内容；真实目录和播放直到 film 会话按需展开或智能选择触发时才由 pan owner 请求。

## 管理同步与生命周期

管理协议按实际路由探测：

- `website-v1`：`/website/pans/list` 与对应 `/website/<provider>/...`；
- `website-api-v1`：`/website/api/credentials` 与对应 `/website/api/...`。

website-v1 探测只读取成功响应的列表根，不预检未消费 provider 条目；所选 provider 的 GET 字段和管理 HTTP 成功回执仍按实际协议检查。

### 管理写入与凭据借用

显式 `management.sync` 面向指定 installation、generation 和 provider，与主动同步共用该实例的管理写队列。连接 pan owner 的 App 在任务实际执行时读取其当前凭据，调用者附带的凭据不作为账号事实；未连接 pan 的独立运行器才消费显式凭据。主线程向该实例 Worker 发送管理 RPC，探测、凭据发送与管理 HTTP 回执判定全部在该 Worker 内完成；凭据不写入日志或事件。写入完成以脚本管理端点的 HTTP 成功回执为准，不耦合私有卷文件落盘事件。`unsupported` 表示未识别管理协议、字段或实际端点，不按作者、文件名或源码 hash 猜协议。脚本返回失败、跳过或等待登录确认不报告 `saved`。`website-api-v1` 下清除账号优先调用 `DELETE`，仅 HTTP 404／405 时回退空值 `PUT`；其余协议写入空字段并等待管理成功回执。缺少某个非空账号所需的字段不会被解释为清除。例如天翼只持 Cookie 而脚本仅支持用户名／密码时返回 `unsupported`，不清掉脚本已有账号。

iOS、Windows 与显式装配 pan 的 aggregate entry 通过 `connectPanAccounts` 连接唯一 pan 账号 owner。账号保存、扫码确认、凭据轮换、刷新成功、清除及原生 `pan.accounts` 重读主动安排同步；各已就绪实例接收当前五盘账号，启用、更新、重启及冷启动的新 generation 也主动安排当前账号同步，与五盘接管开关独立。未配置过的本端账号（revision 为 0）不触碰脚本原有账号；显式退出保留的 revision 使空配置成为清除事实。该连接只在内存中借用即时读取和变更订阅能力，不建立第二份 App 账号存储，也不新增读取凭据的 HTTP 接口。

### 串行提交与失败状态

每个实例按顺序执行管理写入；App 排队时只记录 provider、执行时读取当前 owner，迟到回执不能覆盖新排队状态。`invoke` 等待已经安排的显式及主动同步，不以调用时懒同步代替启动与账号变更通知。排队或 GET 探测阶段取消不再发出写入；写请求已受理后，调用者可结束等待，但写入队列仍等管理 HTTP 成功回执，后继写不能越过它。此时取消不承诺回滚，状态和保存事件仍反映实际完成；多路保存的下一写请求受理前再次检查取消。超时或传输错误导致写入完成情况无法确认时，结束并排空旧 Worker，实例明确失败，由显式重启或刷新恢复，不让继任保存与旧执行并发写卷。

普通同步失败保留本地已提交账号，也不阻断仍有效脚本的其他盘或非网盘调用。实例状态新增非敏感 `accountSync:[{provider,revision?,rowRevision?,status,errorCode?}]`，status 为 `pending/saved/unsupported/failed`；失败的固定 code 同时进入现有实例 `error`，执行状态仍可为 `ready`。后续账号变更或新 generation 再安排同步，不后台定时重试。两种入口成功后发布同一 installation／generation／provider 保存事件，film 按实际脚本凭据依赖撤销结果；内置 pan 自有的目录、文件和媒体不因脚本保存而失效。物理排空由独立受控任务等待，避免与等待同步的 invoke 互相等待；关闭同时取消管理请求并排空这些任务。

Cat status 还提供非敏感 `routing:{providers,mappings}`。五盘有效开关变化会替换脚本 generation；别名映射变化保持 generation，但仍按实际配置变化撤销 film 的 Cat 源缓存与在途结果。相同设置或对象键排列变化不触发失效。

### 实例替换与私有卷清理

更新先停止该 installation 的旧 generation，再装载并启动新 generation，避免两个 generation 并发写同一私有卷。若脚本 stop 返回 Promise，运行器在有界清理时限内等待其完成，以便关闭服务并落盘；超时或失败后仍强制回收实例自有资源。停用、卸载和关闭回收 listener、socket、timer、流、fd、代理身份和 Worker 内存。

卸载或刷新时脚本从配置移除，实例停止、资源回收后在同一次调用内递归删除 `volumes/<installationId>`，并删除不再被任何 installation 引用的 `sources/<importhash>.js`；更新成功后也清理不再引用的旧源码文件，返回时删除已完成。删除依据设置中的原始文件引用，不使用 host 的实际执行内容摘要；冷启动后未执行过的 disabled 记录同样保留该引用，外部删除设置项后的 refresh 也会完成上述清理。状态中的 `sourceHash` 在已有 host revision 时报告该实际摘要，手工编辑后可与设置引用不同。共享引用仍保留，未知文件不扫描删除。App 提供的 `dataRoot` 以及运行器自有 `sources` 接受系统／App 管理的目录或文件链接，保留格式、资源大小、I/O 及原子提交语义，不做祖先目录或文件身份审查。脚本私有卷仍保留目录身份、卷内路径、符号链接和硬链接隔离检查。卸载后同一 installationId 再次安装从空卷开始；尚未卸载的同 ID 明确重新导入保留私有卷。若上次删除失败留有残卷，新的安装先删除，仍失败则安装失败、不启动。停止、停用、更新、端口变化、进程重启均保留私有卷；脚本通过管理页面修改的私有卷配置跨重启持久保留，不进入多端云同步，也不反向写入主程序 `pan_accounts`。主程序保存或清除网盘账号仍按既有机制覆盖脚本侧对应托管网盘配置。删除失败如实进入 `failures`，实例仍算已卸载，不影响其他实例；删除只作用于已校验的卷目录，不跟随符号链接。运行器启动和冷启动不扫描或清理 `volumes`。

### 管理回执与关闭

`refresh`／`uninstall` 在各自变更全部处理完后返回 `applied`／`failures`，其他安装管理方法在目标实例处理完后返回其状态，错误包装见上文。设置快照发布不等于实例变更已应用；refresh 在逐安装队列中取消后，下次 refresh 仍会补应用未完成的变更，元数据编辑或更新结果的持久化不会冒充该执行变更已经完成。取消管理请求会终止下载与该操作拥有的候选初始化，不终止已开始的独立旧源恢复；停用／卸载同时取消该安装尚未完成的管理操作，但未提交的命令不改变旧安装的持久启用意图。失败更新先恢复原先启用的旧版本，后续成功停用／卸载再在同一安装队列中落地；后续命令取消或保存失败时，旧源仍可调用，迟到结果不能覆盖已提交的停用／卸载。关闭不为恢复重新启动脚本，并终止已开始的恢复。关闭时取消尚未开始的启动事务，先向已有及正在初始化的实例发停止，再等待在途事务、真实线程退出和 server 回收，不先等完整初始化截止时间；后台启动失败记入 `failures`，不产生未处理 rejection。

### Worker 设置投影

主线程每次 `settings.publish` 后按发布顺序向各 worker 推送只读设置快照和实际聚合端口；worker 不持久化或读取第二份设置文件，之后发出的调用使用新快照，调用开始时读取设置快照的语义不变。脚本结果的 mapUrl 与本地代理 id 生成在所属 worker 内完成；主线程转发媒体时的 Location／HLS／MPD 改写只查已登记代理与真实 endpoints 快照，不生成新的代理 id，也不为改写发起同步 RPC。

## 构建与验证边界

Cat 使用 `common-native` 公共载荷与 `app/entry.mjs` 入口，经 Node Worker 执行，不进入 QuickJS。公共载荷边界见[运行器装配](script-runtime.md#构建发布与验证边界)，平台包装分别见[iOS 架构](../ios/architecture.md)和[Windows 打包说明](../windows/runtime-packaging.md)。
