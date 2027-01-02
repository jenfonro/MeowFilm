# 网盘能力 `pan.runtime.v1`

`@meowfilm/pan-runtime@0.1.0` 是通用运行器的内置 Node 能力，不运行外部脚本，不创建 Worker 或额外进程。它负责网盘凭据使用、分享枚举、必要单文件转存、登录及取播放地址；不拥有影视搜索、播放选路、媒体代理、账号页面或客户端缓存。凭据持久化默认归 Node，受信装配可注入唯一原生 store。

本模块仅提供 provider 能力。iOS／Windows 正式 App entry 已在九模块中装配 pan，film 与设置页复用同一份账号事实，不建立两份可写凭据。影视业务与选源边界见[影视播放契约](film-playback.md)。

## 受信装配

```js
import { createAppRuntime } from './apps/runtime/entry.mjs';
import { createPanRuntimeModule } from './apps/runtime/modules/pan-runtime.mjs';
const runtime = createAppRuntime({
  sessionId,
  modules: [createPanRuntimeModule({ dataRoot })],
});
await runtime.start();
// 结束时必须等待所有请求与上游连接排空。
await runtime.close();
```

`sessionId` 是 [runtime.http.v1](runtime-bridge.md) 的生命周期代次；普通 HTTP 调用无需 session 或启动密钥。`dataRoot` 是由 App 指定的绝对目录，运行器管理其下的 pan 自有数据。通过公共 `apps/runtime/entry.mjs` 单独装配 `createPanRuntimeModule`（`@meowfilm/pan-runtime`）时不加载原生脚本引擎；模块由正式 entry 显式装配。

新模块没有源码上传接口。`describe` 中为 `pan@0.1.0/pan.runtime.v1`；所有业务请求是 `POST /v1/pan/{operation}`，完整 JSON body，不增加摘要、加密、分片或大小分类。Node 调用端用 `client.call('pan.' + operation, params)`。成功与错误信封复用现有 HTTP 契约。

## Provider 与账号

| provider | 配置字段 | 分享 list | 登录／刷新 |
| --- | --- | --- | --- |
| `baidu` | `cookie` | 是 | 二维码／Cookie 检测 |
| `quark` | `cookie` | 是 | 二维码／Cookie 检测 |
| `uc` | `cookie` | 是 | 二维码／Cookie 检测 |
| `tianyi` | `cookie`, `username`, `password` | 是 | Cookie 检测／普通密码刷新 |
| `yidong` | `authorization`, `refreshedAt` | 是 | Authorization 刷新 |

`refreshedAt` 为毫秒时间戳（非负安全整数），其余字段为字符串。天翼可只配置 Cookie；保存 username/password 才能在凭据失效后自动普通登录，不绕过验证码。移动 list 与取址的匿名／认证差异按各实际 provider 操作处理。

| operation | 请求 | 成功 value |
| --- | --- | --- |
| `refresh` | `{provider}` | `{refreshed:true,account:账号状态或单项错误}` |
| `settings.get` | `{}` | `{accounts:[账号状态]}`，按 provider 顺序返回全部账号的投影状态（含正常投影、单项错误及 `CORRUPT_STORAGE` 分支均附带 `sharedConfigured` 布尔字段） |



账号按 SQLite provider 关系读取，不预检其他账号或当前动作未使用的凭据。provider 只能取得自己声明的字段，并在实际读取该字段时检查类型及头值约束；例如天翼使用健康 Cookie 列分享时，不预检未用的密码。持久凭据中的未知字段不参与 configured/fields，也不会成为 HTTP 头或取得认证权限。选定账号的 revision 必须有效，不能给坏记录补造身份。


可投影账号状态中的 `status` 为 `signedIn/expired/signedOut`，且每项账号投影（含单项错误与 `CORRUPT_STORAGE` 分支）均附带 `sharedConfigured` 布尔字段，表达多用户共享网盘是否已配置该平台兜底账号。无凭据为 `signedOut`；已有凭据且本进程未收到明确账号认证失败时为 `signedIn`，不是永久有效性保证。`refresh` 成功后为 `signedIn`，仅针对已选账号的明确账号级认证失败（`AUTH_REQUIRED`／`AUTH_FAILED`）才将该账号标为 `expired` 并广播 `status-expired` 状态变更事件。`list`／`play` 使用自有账号命中 `AUTH_REQUIRED`／`AUTH_FAILED` 且同代次账号尚未标记为 `expired` 时：若并发刷新已推进 `rowRevision` 则直接用最新凭据重试一次；若支持 `refresh` 则按同代次单飞触发一次 `refresh` 核实或轮换凭据（轮换成功后自动重试一次当前请求，确认账号认证失效由 `refresh` 标记 `expired` 并广播 `status-expired`，遇网络或超时等瞬时故障不标记 `expired`，遇 `CANCELLED`／`CLOSED`／`STALE_ACCOUNT` 立即终止且不回退共享账号）；仅当 provider 不支持 `refresh` 时直接标记 `expired`。分享级错误（如分享过期、不存在、缺少提取码或提取码错误）、权限不足、安全验证、频控、网络、超时与上游格式／未知错误绝不改变账号健康状态，也不删除凭据。刷新只证明实际使用的凭据路径；未用字段仍损坏时，刷新可以成功，但 account 仍返回上述显式单项错误，不把坏材料投影成健康配置。此观察状态不另建持久库，配置读取本身不执行在线验证；原生离线配置投影与显式验证见[设置页](#设置页)。

五个 provider 均支持 `refresh`。Cookie-only 账号使用只读账号接口检测，不列分享、不转存；支持密码或 token 的账号按其协议刷新。天翼只有 Cookie 时也可检测；用户名与密码仍用于普通登录，不绕过验证码。本地保存凭据不等于验证成功；保存凭据或登录完成后，由账号所有者在退出写锁或登录流程后立即发起一次在线验证，不阻塞本地提交。只有真实在线回执才报告已验证；认证失败标记失效，离线或瞬时错误保留凭据，后续实际使用时再复核。

### 凭据轮换与在线校验细节

- 百度：`/api/loginStatus` 返回 `errno:0` 但 `login_info.bdstoken` 为空或 `loginstate` 为 `0` 时按 `AUTH_REQUIRED` 处理；响应 `Set-Cookie` 合并写回，`BDCLND` 分享校验 Cookie 不入持久凭据。
- 夸克／UC：扫码登录合并多域 Cookie（夸克 `pan.quark.cn`＋`drive.quark.cn`＋`drive-pc.quark.cn` 并轮询官方 account 端点；UC `drive.uc.cn`＋`api.open.uc.cn`＋`pc-api.uc.cn`），并以 `clouddrive/file/sort` 校验真实网盘访问权限；`refresh` 在账号信息校验后补发轻量 `file/sort`（`_size=1`）并合并写回轮换的 `Set-Cookie`（含 `__puus`）。
- 天翼：`api()` 合并写回 `Set-Cookie`；同时存在 Cookie 与账密时 `refresh` 优先 `confirmCookie()`（`/web/main` 允许尾斜杠），仅在 Cookie 缺失或返回 `AUTH_REQUIRED` 时才执行 RSA 账密重登；分享提取码缺失／错误分别返回 `SHARE_PASSWORD_REQUIRED`／`SHARE_PASSWORD_INVALID`，绝不误判账号失效。
- 移动：刷新接口 XML 的 `<return>`／`<desc>` 认证失效归类为 `AUTH_FAILED`；`play()` 的 12 小时例行刷新遇到非认证类网络错误时沿用现存 `authorization` 继续取址，不中断取址；分享提取码缺失／错误分别归类为 `SHARE_PASSWORD_REQUIRED`／`SHARE_PASSWORD_INVALID`，绝不映射为 `AUTH_FAILED` 或污染账号健康态。

运行器 standalone owner 和 App 模式均通过共享 SQLite `pan_accounts` 保存账号，provider 行与 owner revision 的事务、明文凭据和 CAS 边界遵循[共享存储契约](../common/settings-storage.md#owner-与并发写入)。App 原生 UI 提交账号配置，Node 仅按受信能力执行扫码、刷新及当前账号的凭据回写。

手动换号／clear 撤销旧代次的进行中网络、登录和文件引用，旧结果不得覆盖新配置。自动刷新只 patch 当前代次，轮换凭据持久化成功后才报告成功。

aggregate 装配还将该 owner 的账号变更连接到 Cat 管理同步：保存、扫码确认、刷新／轮换及清除后主动安排；原生 owner 重读及脚本新 generation 同样同步当前事实。此同步与五盘接管开关独立，脚本管理保存失败不回滚本端账号提交。只有脚本实际支持的管理协议、字段和端点才会接收凭据，并以脚本管理 HTTP 成功回执为准判定写入完成；不支持与失败分别报告，未配置过的空账号不擦除脚本自行管理的账号。同账号代次的凭据轮换不会因脚本同步而取消内置 pan 的请求或媒体；真实换号／退出仍按账号 revision 撤销旧权限。同步完成状态及缓存／关闭边界见 [Cat 管理同步](cat-script-runtime.md#管理同步与生命周期)。

### 共享账号读取与变更

`createPanService`／`createPanRuntimeModule` 通过 `PanStore` 直接访问 `pan_accounts`。清除或替换手动凭据由原生 SQLite 与 `/v1/settings/changed` 所有；扫码及刷新仍由运行器执行，并以单行 CAS 和 owner revision 同事务写回，详见[共享存储](../common/settings-storage.md#owner-与并发写入)。


## 分享与播放

| operation | 请求 | 成功 value |
| --- | --- | --- |
| `list` | `{provider,share:{url,password?}}` | `{share:{id,url,password},files:[{name,rawName,path,playId,size?,quality?,resolution?,fps?,codec?}]}` |
| `play` | `{provider,flag,id}` | `{parse:0,url,header,headers}`，可为单地址或带线路标签的多地址数组 |

`list` 只返回 provider 所支持的视频后缀，不增加字幕匹配、剧集规则或逐文件 M3U8 预请求。按上游分页语义完整消费列表与目录；无固定总数、深度或页数截断。重复目录防环；声明还有下一页却重复／空页时报格式错误，不把失败或部分列表包装成完整空成功。夸克／UC 的总数统计只用于提示继续读取，不等同于明确的续页信号；当前页为空且未明确声明续页时正常结束，`has_more: false` 同样结束，不因统计总数多于实际可见条目而丢弃已读取的目录。

分享请求仅将 `share.url/password` 交给 `list` provider；嵌套扩展和顶层额外参数不透传为网络选项、HTTP 头或账号凭据。`list` 返回的视频项以自包含的 `playId` 供标准 Cat 线路和后续 provider 取址，不返回旧的内部 `file` 对象或账号代次绑定记录。

`name/rawName/path` 保留原始名称与目录路径；`playId` 自包含 provider 后续取址所需的分享身份；size 若超过安全整数则为十进制字符串。列表不返回账号绑定的内部文件对象，影视 UI 的集身份由 Node 会话维护。

五家网盘的真实分辨率画质徽标统一复用 `@meowfilm/film-rules/quality`，与影视排序和菜单使用相同档位。`2k` 显示为 `2K`，位于 `4k` 与 `1080p` 之间，识别 `2k`／`1440p`／`qhd`；从宽高推导时按短边分辨率划档，不由平台名或目录名推测画质。

影视会话在收到已选分享或明确需要解析的文件时，才由 `pan.list`／`pan.play` 按 provider 能力取址，不在详情枚举时自动转存。provider 将真实上游 `url` 与 `headers` 原样组合为 Cat 标准播放包；具备多地址时保留地址顺序与线路标签，`play` 不另带 `mode`，播放失败后的来源重选归 Node film 会话。

### 取址行为

各 provider 的 `play` 只按其真实接口解析被选文件，统一返回 Cat `play` 数据，保留上游实际提供的一个或多个地址及 `header`／`headers`。夸克／UC 在同次真实响应内可能同时得到播放与下载地址；provider 不生成伪造质量，不宣称两个地址具备转码差异。百度、天翼和移动分别遵循自身取址端点与认证要求。

影视 Node 会话负责智能候选排序、网盘族／画质筛选、失败排除和重新解析；pan provider 不做选择或重试。`pan.runtime.v1` 不再公开 `prepare` 或 `modes` 操作，也不创建通用媒体 relay。相同 provider、账号代次和文件身份的同时进行取址会合并为同一在途工作；完成后不保留取址结果缓存。

## 二维码生命周期

- `login.start({provider})` → `{sessionId,provider,status:"pending",challenge:{type:"url"|"image",url},expiresAt}`。`url` 类型供调用方编码二维码；百度 `image` 类型由运行器使用该登录会话获取上游二维码图片，以 `data:image/...;base64,...` 交付，不要求客户端补带运行器的会话 Cookie，不是网页自动化。
- `login.poll({sessionId})` → `{sessionId,provider?,status:"pending"|"scanned"|"confirmed"|"expired"|"cancelled",account?}`。confirmed 只在凭据真实取得且原子持久化成功后发布，并发 poll 共用同一在途交换，不重复提交账号。
- 同 provider 新建登录会撤销旧挑战；换号、关闭与上游有效期结束均清理临时 Cookie／令牌和计时器。未知或已清除的过期 session 报 `LOGIN_EXPIRED`。
- 运行器不后台轮询、不引入 qrencode／浏览器／脚本引擎；客户端登录浮层可见时驱动轮询，弹窗内切换登录方式只暂停轮询并保留未过期二维码，关闭浮层、显式刷新二维码或登录完成才取消会话，包括清理迟到的 `login.start` 回执。已经 confirmed 的账号不因关闭浮层退出登录。

## 设置页

影视设置中的「网盘账号」保留平台、状态、操作三列。原生 UI 按当前凭据与在线观察呈现四态，行内动作固定为：

| 状态 | 行内动作 |
| --- | --- |
| `signedOut` | 登录 |
| `unverified` | 编辑、刷新、退出登录 |
| `signedIn` | 编辑、刷新、退出登录 |
| `expired` | 重新登录、退出登录 |

已有凭据但无匹配当前内容的在线观察时为 `unverified`；仅空白（含去除首尾空白后为空）的非密码凭据视为未配置，不把配置存在或运行器默认状态当作已验证。编辑打开登录浮层并默认落于手动凭据页，不自动发起二维码请求；支持扫码的平台可手动切换至扫码登录。操作失败走应用统一通知，在线操作可显示自身进度，不为原生配置读取增加进度条。

百度、夸克和 UC 默认扫码，可切换手动 Cookie；其余 provider 按其凭据字段手动登录。手动输入只持有当前浮层草稿，不读取或回显已有秘密，提交采用账号配置的整份替换语义。二维码 `url` 使用客户端二维码编码能力，`image` 解码运行器交付的 data URI，不套用音乐平台的域名约束。

Windows 的 `PanAccounts(IRuntimeClient runtime, IStorageDatabase store, OwnerDispatcher dispatcher)` 由 App 独立装配，负责账号、导入导出及关闭，并注入影视设置。表格直接读取原生设置，不自动请求 refresh，手动提交与退出等待原生 CAS 回执；二维码及显式验证仍调用运行器。`PanAccountLoginDialogView` 经 `DesktopModalHost` 呈现，异步 `PanLoginSession` 持有二维码轮询与取消排空。迟到结果按实际登录会话及账号身份接纳，关闭浮层不清除已保存账号；保护与回写见[原生设置](../common/settings-storage.md#owner-与并发写入)。

iOS 的 `PanAccountService(settingsRepository:connection:)` 直接读取原生配置；`providers/accounts/replace/clear` 不请求运行器，页面进入不自动 refresh。iOS 账号行只显示紧凑的「登录」或「管理」按钮。未配置时「登录」打开登录浮层；已配置时点行或「管理」打开管理弹窗，实时展示账号状态，复用扫码、Cookie 或平台凭据输入，并提供「刷新」与「退出登录」。`PanLoginViewController` 复用 `MeowUI/Settings` 的 `SettingsBadgeView`、`SettingsActionButton` 与公共输入组件。手动保存及退出在原生事务完成后结算，不等待验证或旧在线工作排空；扫码、显式刷新仍请求运行器，离线真实失败。关闭浮层不清除已保存账号，手动保存完成不冒充扫码 confirmed。文件保护与状态接线见[iOS 设置](../ios/film-settings.md#网盘账号)。

未采用原生存储的消费者继续使用 内部 `pan.port` 的 `settings.get`、`list`、`play`，不能把 Node HTTP 写入当作本地同步事务。页面及单行操作都须隔离迟到结果，已经接纳的持久化按真实回执结算；在线登录关闭、离页及后台取消轮询，但已 confirmed 的账号不因关闭浮层退出。端侧接线分别见平台文档。

百度未扫码时 `/channel/unicast` 可能等待超过 30 秒才返回 pending；该请求的上游预算为 40 秒，并取二维码 session 剩余有效期的较小值，仍受调用方取消控制。其他二维码请求保持 30 秒。调用百度 `pan.login.poll` 时使用现有单次调用 deadline 选项留出 45 秒：

```js
await client.call('pan.login.poll', { sessionId }, { timeout: 45000 });
```

45 秒仅覆盖本次调用的等待，不改变通用 client 默认 30 秒，也不是新增配置。实际网络超时仍返回 `TIMEOUT`，不会当作 pending。

## 上游传输、并发与安全边界

原生 `http/https` keep-alive 与 Buffer 聚合供完整响应接口使用；仅执行上游协议明确需要的 JSON/JSONP、解压、Cookie、签名与 AES/RSA。JSONP 不 eval，大整数精确保留。HTTP 重定向不设域名／Origin／降级访问门禁，显式请求头与 307/308 的 body 保留；301/302 POST 和 303 依协议转 GET 并去掉正文头。百度二维码、天翼登录和播放取址可跟随来源提供的 HTTP(S) 地址；登录 Cookie jar 仍按 Domain/Path/Secure/expiry 选取，不混入其它账号或目标的 Cookie。分享 URL 的 provider 识别属于分享协议解析，不是网站访问限制。错误只使用封闭码，不回传请求 URL、底层异常、上游正文或账号资料。

百度／天翼解析播放重定向时仅需要响应头：保持上游要求的 GET／Range，收到头后停止并排空响应，不下载媒体正文。它不是按响应大小分类，也不改变其他完整响应接口。

各请求可同时等待网络，无全局业务队列、并发额度或每账号线程。解析计算在 Node 主线程执行。同 provider/账号代次的刷新、相同文件的在途取址（含转存）及相同登录交换合并；页面准入、流关闭与撤权排空遵循[三层异步生命周期](../common/design-philosophy.md)。普通网络请求默认截止 30 秒；协议任务轮询受自身截止时间和登录会话取消控制。`close()` 等待实际工作排空，不以等待者提前取消冒充物理释放。

## 错误边界

### 响应体优先与 HTTP 分级原则

所有网盘 provider 处理上游 HTTP 响应时遵循**先安全解析响应体业务码，再按 HTTP 状态码分级**原则：无论 HTTP 状态为 2xx、4xx 还是 5xx，均先安全读取并尝试解析响应体业务码／状态语义；仅当响应体不包含更具体的业务错误时，才按 HTTP 状态码执行公共回退分级（`429` → `RATE_LIMITED`；`401` 按是否已携带凭据分别映射为 `AUTH_FAILED` 或 `AUTH_REQUIRED`；分享接口无业务体 `404` → `SHARE_NOT_FOUND`；其余非 2xx → `UPSTREAM_HTTP`）。

### 分享与上游闭集错误码

| 错误码 | 语义 | 标记账号失效 | 不回退共享账号（`NON_FALLBACK_ERRORS`） |
| --- | --- | --- | --- |
| `SHARE_EXPIRED` | 分享已取消、已过期、已失效或违规屏蔽 | 否 | 是 |
| `SHARE_NOT_FOUND` | 分享链接不存在或文件已删除 | 否 | 是 |
| `SHARE_PASSWORD_REQUIRED` | 分享需要提取码但未提供 | 否 | 是 |
| `SHARE_PASSWORD_INVALID` | 分享提取码错误 | 否 | 是 |
| `PERMISSION_DENIED` | 无权访问该分享或资源（如审核中、无权限）或配置写权限拒绝 | 否 | 是 |
| `CHALLENGE_REQUIRED` | 需要完成账号安全验证或人机校验 | 否 | 是 |
| `AUTH_REQUIRED` | 未登录或缺少该网盘账号凭据 | 仅已选账号命中时 | 否（允许回退共享账号） |
| `AUTH_FAILED` | 网盘账号凭据已失效或认证被拒绝 | 是（针对已选账号） | 否（允许回退共享账号） |
| `RATE_LIMITED` | 上游频控或请求过于频繁（HTTP 429 或限流业务码） | 否 | 是 |
| `NETWORK_ERROR` | 底层网络连接失败或中断 | 否 | 否 |
| `TIMEOUT` | 请求超时 | 否 | 否 |
| `UPSTREAM_HTTP` | 无更具体业务码的上游非 2xx HTTP 异常 | 否 | 否 |
| `UPSTREAM_ERROR` | 上游未知业务异常 | 否 | 否 |

除上表外，运行期控制、输入、存储与登录会话使用封闭错误码：`INVALID_REQUEST`、`UNSUPPORTED_OPERATION`、`NOT_CONFIGURED`、`NOT_FOUND`、`UPSTREAM_FORMAT`、`CANCELLED`、`CLOSED`、`STALE_ACCOUNT`、`STORAGE_ERROR`、`CORRUPT_STORAGE`、`LOGIN_EXPIRED`、`PAN_FAILURE`。调用方应按 `code` 处理，不解析供应方文案。不支持的模式、provider 操作及失效引用在网络副作用前拒绝。

### 共享账号回退与账号过期隔离规则

- **`NON_FALLBACK_ERRORS` 不回退边界**：分享级错误（`SHARE_EXPIRED`、`SHARE_NOT_FOUND`、`SHARE_PASSWORD_REQUIRED`、`SHARE_PASSWORD_INVALID`）、权限与风控限制（`PERMISSION_DENIED`、`CHALLENGE_REQUIRED`、`RATE_LIMITED`、`NOT_FOUND`）以及请求／生命周期／存储错误（`CANCELLED`、`CLOSED`、`STALE_ACCOUNT`、`INVALID_REQUEST`、`STORAGE_ERROR`、`CORRUPT_STORAGE`）均不切换共享账号重试，直接返回准确错误码；其中 `STALE_ACCOUNT` 确保换号或清号触发的过期账号错误绝不穿透回退共享账号。
- **账号过期隔离与防误判边界**：各 provider 的错误分类均将分享提取码错误（`SHARE_PASSWORD_INVALID`／`SHARE_PASSWORD_REQUIRED`）严格置于宽泛账号认证文案正则之前（含天翼 `api()` 的内联重试刷新判定），绝不将提取码缺失或错误误判为账号认证失败。仅针对已选账号的 `AUTH_FAILED`／`AUTH_REQUIRED` 才触发单飞刷新核实并在确认认证失效时标记账号失效（`status: "expired"`）；分享提取码缺失／错误、分享过期／不存在、权限不足、安全验证、频控及一般网络或上游错误绝不标记账号失效，避免分享级故障污染用户账号健康态。


## 验证与分页边界

正常分享与播放流程不预检或隐式探测账号；在线验证由显式 `refresh` 发起，仅在自有账号实际命中 `AUTH_REQUIRED`／`AUTH_FAILED` 且同代次尚未 `expired` 时才按同代次单飞触发一次 `refresh` 核实或轮换凭据。计时器延迟受有符号 32-bit 毫秒上限约束，长于上限的到期工作按该上限分段等待。分页按 provider 返回的 continuation/游标推进并消费实际页，不以固定页数截断；上游错误按封闭错误码透传分类，认证、限流、格式与网络失败不伪装为空结果。

## 分享标识、刷新与设置同步

天翼与移动播放标识统一为 `base64url(JSON)***name`，JSON 载荷与尾部名称必须一致；不接受旧的分隔格式。移动例行刷新成功后，当前取址请求直接消费最新提交的授权快照。

账号设置按 provider 隔离错误；一个平台的存储故障不影响其他平台读取或会话。运行器提供 `rebind()` 重新读取全部账号并等待失效监听排空。原生本地保存／退出与运行器撤销是两个独立结果：本地事务成功不代表运行器已生效，调用方必须分别呈现通知未启动或失败。

网盘局部导入只消费出现的 provider 与字段。省略 provider 不改动，显式空值才清空；天翼缺少账号归属的 Cookie／用户名／密码组合保留原账号并在导入回执中记为未采用。

百度、夸克及 UC 的转存目录由 provider 上下文 `savePathSegments` 给出，从根逐级定位并创建缺失目录。默认路径为 `['MeowFilm']`，不按账号或设备自动扩展路径。
