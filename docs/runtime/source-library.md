# 永久书源仓库与原生交互

`source@0.3.0` 使用 `source.runtime.v2`，不再提供旧 `load/unload/status` 或源码上传入口；安装和更新直接消费完整候选，操作集合见下表。书架、历史、阅读锚点和排版由原生业务拥有；书源定义与管理配置只有一个持久化 owner，执行实例、Cookie 和私有变量仍由运行器拥有。

双端原生书源配置 owner 直接读写共享 SQLite 的 `novel_sources`、`novel_source_definition_nodes` 与 `novel_source_probe_steps`；配置关系与 `owner_revisions('novel.sources')` 同事务提交。Node 直读共享关系，独占执行实例、`source_private_*`、Reader 状态和 per-key KV，不持久复制配置。没有 `dataRoot` 的独立模块只保留会话内状态；standalone schema 只承载运行器数据，低层来源加载仍使用源码上传与执行接口。

所有方法使用 `source.runtime.` 前缀，HTTP 为 `POST /v1/source/<operation>`。响应成功为 `{ok:true,contract:"source.runtime.v2",value}`，失败为 `{ok:false,contract:"source.runtime.v2",code}`，错误不携带源代码、Cookie 或底层异常。

## 执行与私有数据方法

| operation | 输入 | value |
| --- | --- | --- |
| `library.exportCookies` | `{}` | `{items:[{installationId,sourceUrl,profileSuffix,cookies}]}`（仅用于应用级设置明文导出） |
| `library.replaceCookies` | `{items:[...]}` | `{applied:number}`（仅用于应用级设置导入离线覆盖对应书源 Cookie，保留既有 KV 存储） |
| `library.invoke` | `{installationId,revision,action,payload}` | 动作原值 |
| `library.probe` | `{installationId,revision,actions,callId?}` | `{result,checkedAt,steps:[{operation,state,error?}]}` |

普通 RPC 只消费各操作列出的参数，额外键不参与动作或触发未知参数拒绝。`library.invoke` 按安装身份、revision 和 action 执行所选书源，value 直接返回动作结果。执行能力来自实际规则和宿主，不由原生管理指标授予。

`library.probe` 允许对停用的已安装书源重新检测，仍核对当前安装身份与 revision。按声明的动作并发探测发现与搜索两条探测链，取其真实候选验证书籍详情、目录及可读正文，对同 `bookUrl` 单飞复用可读性验证，步骤结果按固定顺序（发现→搜索）汇总，不触发登录、购章或交互弹窗。`callId` 将静默 Web 待办关联到本次探测。汇总结果为 `valid`、`explore_error`、`search_error` 或 `invalid`；未声明能力不计为部分失败，均未通过即失效。该方法返回诊断，不自行修改原生配置。

## 原生配置与共享关系

共享 SQLite 的格式、owner、事务与通知规则见[共享存储契约](../common/settings-storage.md)，跨端请求与撤权作用域见[三层异步生命周期](../common/design-philosophy.md)。本节定义书源专属关系与执行边界。

`novel_sources` 保存 `installationId,revision,name,sourceUrl,group,order,enabled,enabledExplore,enabledSearch,protocol` 的强类型关系；`sort_order REAL` 对应 Windows `double`／iOS `Double` 的 `order`，独立 `position` 保存关系顺序。revision 为正整数，管理或定义修改推进单源 revision，并与 `owner_revisions('novel.sources')` CAS 一并提交。`novel_source_definition_nodes` 保存原协议开放定义及精确数值；普通名称、分组、启停和排序修改只写管理列，不向定义树回灌。管理列表可按当前消费投影 `weight,lastUpdateTime,respondTime,hasExplore,hasSearch`，投影不能改变原始扩展值或执行许可。

双端原生配置服务负责预览、导入、编辑、删除和导出，不依赖运行器就绪。导入接受当前 Legado JSON 对象或数组、`sources/bookSources/data` 数组容器、逐行 JSON，以及轻悦时光 HTML／HTML 对象。预览只下载、解析并识别候选，不执行、不写库、不创建私有数据；确认后只提交所选定义，不重复下载。同来源更新保留安装身份，取消不保存。保存与实际 JavaScript 初始化分别结算，运行失败不能回滚已完成的本地提交。独立书源导出只包含定义与管理字段，不混入 Cookie、缓存和私有变量。

原生提交后发送 `POST /v1/settings/changed { block: "novel.sources", sections?, sources? }`，其中可选字段只描述变化范围，不传配置正文。Node 重读共享目录并按实际差异更新：未变来源复用实例，修改、停用或删除的来源撤销旧执行、Web 和图片并等待实际资源清理；删除源同时清除其运行器私有关系。未启动时不为通知启动运行器，后续调用直接读取最终关系。字段契约以[设置变更通知](runtime-bridge.md#设置变更通知)为准。

运行器不设固定数量槽位上限；书源调用归零且无在途网络、适配器或图片任务时立即受控休眠并释放 QuickJS。休眠保留已持久化的源私有 Cookie、KV、Reader 状态及会话内未撤销的图片引用，再次调用同一 revision 时重新初始化并恢复私有状态；不使用 60 秒空闲定时器。

目录读取不解码全部定义。首次执行所选来源时，运行器在同一读取快照核对单源 revision、读取定义节点、归一协议并初始化；普通业务调用不执行禁用源，显式检测除外，未消费的坏定义不封锁健康兄弟。单源坏定义或协议无法识别以 `CORRUPT_STORAGE` 关闭该源准入，来源脚本或远端依赖初始化失败保留实际执行／网络错误码，旧 revision 返回 `STALE_SOURCE`，实际存储 I/O 失败返回 `STORAGE_ERROR`；不写空树、不恢复旧定义，不凭私有 Cookie 或 KV 恢复已删除配置。

Node 仅把 Cookie、Reader 状态、变量和 per-key KV 写入运行器私有关系，私有 KV 在读取所选键时解码。未消费的兄弟坏值不阻断健康键，覆盖某键不先解码旧值；未编辑材料保持精确原值。guest private volume 仍由现有脚本文件 capability 管理。私有字段的持久表示遵循共享存储契约。运行器关闭前排空已接受的数据库写入和真实宿主资源，仅取消信号不算清理完成。

## 小说纯规则

小说纯计算方法为 `rules.process {request}`，即 `POST /v1/source/rules.process`；版本仍为 `source@0.3.0/source.runtime.v2`。成功 value 直接是原纯规则结果，不再套一层结果对象：

| request.operation | request 其余字段 | value |
| --- | --- | --- |
| `identity` | `book` | `{name,author,key}` |
| `merge` | `books` | `{books}`，保留 `groupKey` 与各源 `candidates` |
| `sourceCandidates` | `books,target` | `{targetIdentity,candidates:[{book,identity,sameBook,needsConfirmation,sameSource}]}`，用于批量换源候选身份匹配与同源判定 |
| `matchChapter` | `chapters,anchor` | `{index:int|null,requiresSelection:bool}` |
| `transform` | `title,blocks,rules,book?,source?,conversion?` | `{title,blocks}` |
| `cleanSearch` | `text,rules` | `{text}`; enabled ordered regex/literal replacements then trim |
| `searchDisplay` | `query,books,sources,cleanRules,rawMode,previousPosters` | `{cards:[{displayKey,title,author,poster,badge,subtitle,sourceCount,primaryBook,candidates}],lockedPosters}` |
| `matchUrl` | `pattern,url` | boolean |

`matchUrl` 使用无额外 flags 的 `new RegExp(pattern).exec(url)`，仅原匹配从 0 开始且长度等于完整 URL 才返回 true；不重写正则或将部分命中当作成功。请求分派固定为这八种 operation，只取对应字段；附加字段不会成为程序、源码或执行入口。源定义中的脚本仍走既有隔离来源调用。规则保存、导入和管理不依赖独立检查 RPC。

`@meowfilm/novel-rules` 提供受信纯程序，`source-rules.mjs` 将正文变换（`transform`）与其余交互式规则运算隔离在两个按需懒启动的独立 `NativeJsonProgram` 实例中执行，关闭时物理排空全部实例。原生一次提交完整规则列表；Node owner 按原 order/position 升序、相同顺序保持输入顺序，跳过禁用规则，单规则预算读取 `timeoutMillisecond ?? timeoutMs ?? 3000`。`transform.rules`、`cleanSearch.rules` 与 `searchDisplay.cleanRules` 的启用规则预算以 3000ms 为基础累加，并限制总预算不超过 300000ms；transform 简繁转换另用 3000ms。普通小说计算默认 3000ms，`matchUrl` 为 2000ms。每次预算在排队请求获得执行时使用，取消贯穿整次调用。

JS 公开 `createRuntimeClient().call("source.runtime.rules.process",...)` 使用共享 `requestWithoutDeadline()`，不以客户端默认 30000ms 或单次 `options.timeout` 截断排队及多规则执行；调用方用 `signal` 取消，客户端关闭撤销本地交换，Node owner 继续负责真实资源排空。其他 RPC 的默认及显式 timeout 不变。

章节匹配忽略没有可消费身份的条目，返回原数组下标，不压缩目录；非空全不可用列表明确失败，重复 URL／标题仍需选择。

净化只消费实际执行规则的 pattern、replacement、scope 和预算，不检查 name/group 等管理字段或非文本块的图片成员；禁用、scope 不匹配或没有目标文本的规则不编译正则，也不因无效规则材料阻断正文。仅标题净化和不转换时原样保留未消费的正文块；正文文本只在实际替换或简繁转换时检查，不能将坏值改为空文本。

只在全部步骤成功后返回完整正文；异常、超时或取消不返回中间正文。无法消费实际输入、实际执行的坏正则／规则或转换参数返回 `INVALID_REQUEST`，原生执行超时为 `TIMEOUT`，取消为 `CANCELLED`，关闭为 `CLOSED`，原生资源预算失败为 `LIMIT`，载体身份或 ABI 不符为 `CAPABILITY_UNAVAILABLE`，其他执行异常为 `SOURCE_FAILURE`，不携带规则或正文。失败调用等待实际原生线程和 Runtime 释放，后续调用才重建同一程序；关闭拒绝排队工作并等待全部已接受的 transform 和真实资源排空。

净化规则配置、书架、历史、偏好与原文仍由原生存储拥有；Node 只执行请求中的计算，不创建规则配置仓库。原生仅在页面／会话仍有效时发布结果；远端 URL 匹配结束不能恢复已取消或退休的 Web 待办，也不获得 Cookie／profile 写权限。

## Reader 调用上下文

payload 显式传 `book`、`chapter` 和稳定 `bookUrl`，缺省顶层 URL 可从相应对象补齐。正文应同时传 `nextChapterUrl`，或在 `book.catalog/book.chapters`（也可顶层 catalog）和 chapter.index 中提供下一章；分页不会跟随此章地址。JSON／JS 对象目录数组中的空项或名称和地址均为空的条目以 `INVALID_RESPONSE` 失败，不删除后重编号；合法具名无 URL 章节和卷仍沿现有语义解析。Legado DOM 目录选择器跳过空布局节点，以及已配置章节地址规则但未取到链接的非卷节点，不以目录页地址补造章节。目录支持 `preUpdateJs`、`book.tocHtml`、多 nextTocUrl 和字段规则，多页 `nextTocUrl` 列表在无跨页可变状态依赖且请求无动态脚本或 WebView 时受限并发拉取并严格按原始页序解析去重，链式单页翻页或存在跨页状态依赖时保持顺序拉取；正文支持多 nextContentUrl、title、imageStyle、合并后 replaceRegex 和有序块。重复页去重，循环结束，不设置固定页数截断；超时、取消及已有 DOM／解析预算仍生效。

content 返回 `{title,chapter,chapterUrl,content,blocks,imageStyle,nextUrls,type}`，`blocks` 的公开结构只有 `{type:"text",text}` 或 `{type:"image",src,alt}`，图片地址按所属页面最终 URL 解析。Legado 在实际变量读取或结果写回时导入 book／chapter.variable，各并行动作隔离；content 写回 chapter.variable 本身就是消费者，导入失败在 HTTP 前终止并释放本次上下文。Cat 和纯 Cookie loginStatus 不解析 Reader 变量；loginCheckJs 实际读取变量时仍执行导入并传播失败。`source.get/put/getVariable/setVariable`、cache 和 Cookie 由源仓库持久化；Reader 永久变量启动时只捕获存储材料，解析和字段消费延后到实际 get／put。values 与 variable 分别读取，修改其一不校验或重写另一项；未改键和封套扩展精确保留。实际解析／读取／提交失败仍报错，串行提交、取消和回滚不变；只恢复源私有数据，不恢复 QuickJS 执行内存。jsLib 的 JSON 库名→HTTP URL 映射与轻悦时光的多外部脚本库在每个 generation 初始化时并发拉取、按原始声明顺序拼接并缓存，普通 jsLib 字符串继续作为内联脚本。

源私有数据在实际 generation 的 profile 中读写，候选执行使用隔离副本。只有当前已发布且未取消的 generation 可写回仓库。失败候选、退休请求、停用、删除及关闭后的迟到写入被拒绝；重启和启用会从持久状态向新 generation 注入副本。

`source.get`、Reader cache／登录信息、Reader local 及轻悦时光 storage helper 在实际交给脚本时，将选中的 JSON 值投影为脚本 Number／字符串／对象；原持久值和未读取键仍保持精确材料。读取、修改返回对象或写入另一键不会将该投影回写覆盖原值；仅显式写入该键才替换它。Reader 永久封套的恢复不走脚本投影，后续变量写入仍保留未编辑材料。

## 受信图片

`library.image {installationId,revision,url,bookUrl,kind:"cover"|"content"}` 返回 `{reference:"/v1/source/images/<opaque>"}`。运行器使用源请求头、源 Cookie、URL 选项下载二进制，执行封面／正文图片解码规则，检查图片类型后保留原始大小。普通图片不经 JSON Buffer／数字数组。

客户端通过同一运行器端点 `GET reference`，得到 `image/png|jpeg|gif|webp|avif|bmp` 原始字节；HTTP 沿用[公共运行器](runtime-bridge.md)的无鉴权与跨域契约，不向公共图片客户端转交源站 Cookie。运行器不做卡片降采样，平台按封面／正文需要解码。`library.releaseImage {reference}` → `{released:true}` 在该引用的实际字节消费结束后释放，重复释放幂等；平台页面继续保留自己的缓存／像素，滚动不取消已准入读取。源退休和关闭撤销引用及活跃流。reference 是会话内不透明路径，不是持久图片身份；过期引用返回 `SOURCE_NOT_FOUND` 或 `STALE_SOURCE`。

产品图片消费统一走 `library.image` 的二进制通道。

## Web 待办与购章

`GET /v1/source/events/{sessionId}` 以 SSE 推送当前 Web 交互快照 `{sessionId,sequence,requests:[{id,installationId,mode,request}]}`，帧事件名为 `snapshot`，`id` 为 sequence；可用 `after` 续接最新快照，不做定时轮询或心跳。快照不公开 generation、profile 或 host scope。原生仅呈现当前仍有效待办，离页、切源或断开立即关闭事件流并释放交互。`web.respond {id,result?,cancelled?}` → `{accepted:true}`，取消与结果是互斥 payload：取消为 `{id,cancelled:true}`，完成为 `{id,result}`。SSE `after:-1` 重放当前快照；后续序号只发最新状态。

mode/request 严格沿用 [capability ABI](source-capability-abi.md)，没有第二个 Web 格式：

- Legado request 为 `mode:"request"`，request 带 `url,headers,method?,body?,sourceRegex,overrideUrlRegex`；正文 webJs 另带 `script`。
- Legado `login/browser/openUrl/verificationCode/webview/rule` 保持各自请求字段，如 `url,title,headers,html,script,sourceRegex,overrideUrlRegex,delayTime`。
- 轻悦时光 bridge 使用对应方法名为 mode，request 为 `{arguments:[...]}`；原始槽位（包括 `null`）保持不变，不能压缩参数后再判断 URL。运行器可另补 `headers`，平台应按来源 ABI 解释参数。

owner 覆盖 `request.cookies` 为当前源 HTTP profile 全部未过期 Cookie，每项为 `{name,value,domain,hostOnly,path,secure,httpOnly,sameSite,expires}`。domain 没有前导点；sameSite 为 `null` 或 `Lax`／`Strict`／`None`，expires 为 `null` 或 Unix 毫秒。jar 持久化这些当前属性，不补写旧记录缺失的 httpOnly／sameSite。原生以 cookies 为权威种子初始化隔离临时 Web store，并剔除大小写无关的 Cookie 请求头；不得从 Cookie 字符串重建根路径 Cookie。源代码传入的 cookies 数组不能覆盖 owner 状态。

已有 Cookie 仍可注入受信 `request.headers.Cookie`，不写日志。源显式 Cookie 请求头由 owner 大小写无关地合并到本次临时种子：当前 URL 已匹配的同名同值 Cookie 保持原作用域和属性；同名不同值复用匹配作用域；没有匹配项才生成当前 host-only、URL 默认目录路径的 Cookie，HTTPS 时带 Secure。临时种子不会提前落盘，也不会扩大已有同值 Cookie 的作用域。HTML-first 的 `webview`／`webViewGetSource` 取原 arguments[1] 为 URL，不把 HTML 或后面的脚本误作地址；未定义的 QYSG 方法不推测额外参数布局。

统一结果封套为 `{value:<原ABI结果>,url:<最终HTTP(S)地址>,headers:{"set-cookie":[string]},cookieChanges?:[{url,setCookie:string}]}`。封套和 Cookie change 的普通附加成员不参与识别或传给 guest。headers 中的 Set-Cookie 仍按响应 URL 处理；cookieChanges 的每条 URL 必须是对应 Cookie 的实际 HTTP(S) origin，跨域 A→B 不得全部写成最终页面域。原生应对注入后基线做差异，未改 Cookie 不回写；删除用 `Max-Age=0`，保留 hostOnly／Path／Secure／HttpOnly／SameSite／有效期，`__Host-` 不添加 Domain。owner 在当前 generation／取消 fence 内用一次持久化事务处理整批有效变化，失败回滚，然后仅把 value 交回脚本，cookieChanges 不进入 guest。

iOS 公开 WebKit／Foundation API 对 SameSite=None 与未声明的投影有损：仅为完整作用域相同的实际 Cookie 延续 seed／baseline 中已知的 None，实际 Lax／Strict 优先，未知 nil 不猜测。新建／撤去或同键重建等不可区分的 SameSite 变化不承诺无损回传；不影响删除、逐 origin、取消与源隔离要求。平台细节见 [iOS 小说](../ios/novel.md)。

验证码、rule、webview 或 QYSG bridge 的标量放在 value，`null`、`false` 和数字不因封装改变类型；request 的 value 为原 `{url,statusCode?,headers?,data|html|body}` 响应对象或 HTML 字符串。原三字段封套、外部能力直接返回原 ABI 值及旧式动态响应对象的 `headers["set-cookie"]` 继续有效。平台 Web 会话不得把 Cookie 放入公共图片会话，并按 installationId 隔离 Cookie 与存储。

### 已核实的 Web helper ABI

Legado Web helper 保持脚本参数顺序及以下返回语义。

| 脚本方法 | 原参数顺序 | 原生结果及 guest 返回 |
| --- | --- | --- |
| `java.startBrowser`／`startBrowserAwait`／`showBrowser` | `(url,title)` | 原生回页面 HTML 或响应对象；guest 经 StrResponse 包装，支持 `.body()`、`.url()`、`.raw()`、`.code()` 等，不把 bool 当作页面响应的实现。 |
| `java.webView` | `(html,url,script="",delayTime=1000)` | 原生执行页面／脚本，guest 得原 ABI 值；第四参数是延时，不是正则。 |
| `java.webViewGetSource` | `(html,url,script="",sourceRegex="",delayTime=1000)` | sourceRegex 命中时返回资源 **URL**，不是下载该资源的 body。 |
| `java.webViewGetOverrideUrl` | `(html,url,script="",overrideUrlRegex="",delayTime=1000)` | overrideUrlRegex 命中时返回导航 URL。 |

browser 的返回由共同 helper 包装为 StrResponse；sourceRegex 与 overrideUrlRegex 的命中值均为 URL，不下载匹配资源正文。v2 Web 结果按既定标量约定保留 `null`／boolean／number，不强制字符串化。

QYSG 已知调用保留方法名与原 arguments；登录 fallback 的 `[loginUrl,sourceName,"{}"]` 仅是现有调用形状，不能据此定义第三参数格式。限定参考中没有 `startBrowser`／`webviewajax`／`Dp` 完整签名或统一返回类型证据，不套用 Legado 的 StrResponse，也不新增推测格式。

pending 的真实调用取消／超时、源退休、禁用／删除和关闭会立即撤销待办；迟到 respond 返回 `STALE_SOURCE`，不能重建 Cookie。用户关闭交互应 respond cancelled，取消不会执行购章。

只有来源声明 `ruleContent.payAction` 或 QYSG `pay` 时 actions 才含 `payAction`。平台先展示并确认书籍／章节对象，用户明确确认后才调用 `library.invoke action:"payAction"`；普通 content 或 Web 呈现不会调用它。payload 必须提供 bookUrl 和 chapterUrl／chapter.chapterUrl。Legado URL 动作在该显式调用中进入受控 browser；脚本动作返回来源结果。成功后平台重新调用 content；取消保持当前阅读状态。此契约不绕过登录、验证码或支付确认。

## 空闲实例、Cookie 导入与 Web 关联

书源执行实例没有固定数量槽位上限。无在途调用且无关联任务时立即休眠并释放 QuickJS；关闭会等待实例与相关操作排空，并保留持久 Cookie、KV 与阅读状态。

`library.replaceCookies` 区分显式空、全坏、完整有效（D2）及混合有效／无效（D3）：显式空清除 Cookie 但保留 KV；非空全坏零写库；完整有效精确替换可转移 Cookie；混合输入只更新有效命中的来源并保留其他来源。回执返回采用、清除、未变更与跳过计数。

`library.invoke` 可携带不透明 `callId`，该值透传至 SSE 待办以关联原生请求；不得暴露内部 scope 或 generation。替换规则按当前书籍命中后评估，未命中或单条无效规则隔离跳过；`tocHtml` 只在首次消费后保留必要的书籍变量并从后续回执移除。书源纯排序调整不递增单源 `revision`。
