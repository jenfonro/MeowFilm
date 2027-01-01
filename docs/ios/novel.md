# iOS 小说

阅读字重在共享 `novel_reading_settings.font_weight` 中以 100–900 数值保存并直接驱动 UIKit 字体；跨端传输的 `bold` 仅由该值派生／映射。排版编辑按字段在 Library 的事务 owner 上合并，避免并发编辑用旧整份设置覆盖其他字段。

小说使用现有 UIKit 页面、导航、搜索组件和配色，不嵌 Reader 网页外壳。
共同业务语义与排除项见[阅读契约](../common/novel/reading.md)，RPC、Cookie 与 Web
helper ABI 见[书源仓库](../runtime/source-library.md)。本页记录端侧装配与生命周期；通用短请求、长连接和撤权排空遵循[三层异步模型](../common/design-philosophy.md)。

## 使用与 owner

- 底栏“小说”直接显示 `NovelHomeViewController`，与影视首页共用 `MeowUI/Catalog/` 下的
  `PosterHomeViewController`、`PosterCategoryViewController` 与 `PosterCatalogCell`，
  不设独立分类页。页头左侧按钮打开限高、可重排的书源菜单；首页每一横向海报栏目对应当前书源
  `exploreKinds` 返回的分类分组（空 URL 标题归拢其后连续 URL 项，无分组标题的 URL 项
  各自独立成栏），取得分类后一次性调度当前书源各栏目加载，不由滚动进入视口分批准入。点击栏目标题进入
  `NovelCategoryViewController`（`novel.data`），多子分类栏目在顶部展示 `FilterTagsView`
  “分类”筛选行，单入口栏目隐藏筛选区；默认首项直接复用首页已加载的第 1 页书籍，切换筛选项
  或滚动到底部自动按页码请求并去重。不推测题材／字数等组合请求参数。
- 小说首页不设置独立 `sourceBar`；书源菜单由 Novel Home 主页面头 leading 按钮触发（`presentSourceMenu(from:)`），不设页内来源栏，消费 `NovelFeature.sources` 并切换域级同一个发现会话；停用或没有发现能力的源不准入发现。仅变更来源 `order` 时保留当前发现内容与滚动位置，不触发重载。
  本地书架与阅读历史收口在底栏“我的”页的「小说」标签（`NovelPersonalLibraryViewController`／`NovelPersonalCategoryViewController`，复用 `PosterHomeViewController` 固定呈现「我的收藏」与「历史记录」两栏）。
- `NovelFeature` 持有 `NovelDiscoverySession`，后者拥有当前来源、栏目列表与各栏首页状态，
  不依赖首页视图重建。`NovelCategoryModel` 拥有栏目详情页的子分类选择、页码与书籍列表。
  隐藏停止后续准入，已在途短请求自然完成，返回恢复当前未完成需求；实际请求／会话身份与来源
  revision 防止旧结果覆盖当前状态，关闭等待已接受请求排空。来源失效不自动跳到另一个源，
  首页书源请求失败时在内容区居中显示「请求书源失败」，不重复弹出顶部通知；健康来源不受单源坏定义影响。
- 首页与栏目详情使用 `PosterCatalogCell` 海报卡片（封面走 `NovelImageStore` 受信图片通道，
  无封面显示系统书籍占位图标；个人书架与栏目海报卡片在测量高度时计入标题文本区，避免裁切），
  封面按稳定资源身份缓存并合并并发请求，滚出视口只归还视图借用。
- 小说搜索使用三列海报网格。分类栏末尾显示「书源 x/y」进度与「原始列表」开关，切换原始和聚合展示不重新搜索。空网格加载时居中转圈，已有结果时只在网格页尾转圈。
  从阅读器返回后保留原查询。进入 `NovelReaderViewController` 不取消后台 `NovelSearchSession`；在途短请求自然结算，阅读器换源与返回搜索页复用同一结果。换源浮卡只显示当前书源与实际搜索命中的有效书源，不显示失败、无效、未匹配或搜索中的占位行。搜索逐源记录失败与页码，来源 revision 变化撤销旧结果发布资格；全部游标失败或耗尽后 `canLoadMore` 为 false；用户拖动或减速接近底部才允许追加，分页后重新锁定，不显示常驻加载更多或取消按钮；隐藏查询返回后才恢复准入。
  `NovelSourceClient` 在搜索／发现页内隔离不可消费的书籍，保留健康兄弟；空页正常结束追加，
  非空页全部不可用或缺少列表则失败，不提前推进页码。
- `NovelSource` 在原生配置读取、定义编辑与导入／保存回执中共用来源投影；
  weight／lastUpdateTime／respondTime 只接受可选数字，hasExplore 只接受可选布尔值，
  不可消费时视为未提供，排序和管理菜单沿用缺省展示。安装身份、revision、启用状态
  和 actions 使用各自声明类型，管理指标不授予执行能力；原生按需投影不改变共享定义，
  也不改变来源退休／租约边界。
- `NovelLibrary` 通过 `NovelLibraryRepository` 直接读写共享 `novel_*` 强类型关系，保存本地 UUID、
  书架／历史、锚点、排版和净化规则。提交使用 SQLite 事务与 revision CAS，失败不发布内存快照，
  不覆盖损坏数据；不限制书籍、来源或搜索结果数量。`NovelSourceConfiguration`
  是原生书源配置与 SQLite 读写的唯一 owner，直写共享 `novel_sources`／`novel_source_definition_nodes`，
  由 `owner_revisions('novel.sources')` CAS 保护；`Double order` 对应 `sort_order REAL`。
  管理字段只写关系列，不回灌定义树；实际编辑／导出／执行才按源消费开放定义，单源解码错误
  为 `CORRUPT_STORAGE`。本地保存后以 `RuntimeSettingsChange.novelSources` 通知 Node 直读，
  不发送配置快照，不为离线通知启动运行器；执行失败不回滚保存。
  已有书籍按本地 ID 优先、来源 locator 次之确认成员，加入／移出书架直接本地持久化，
  不改书籍元数据、identity 或锚点；只有新书的身份归并调用 Node。
- `NovelBook`／`NovelChapter` 保留运行器业务字段及 variable 的 JSON 类型，
  从 info／toc 往返 content／payAction；这些字段不是安装定义。
  正文块消费边界遵循[正文与全局净化](../common/novel/reading.md#正文与全局净化)。
- `NovelRuleProcessor` 借用现有 `NovelRuntime`，通过 source 的 `rules.process`
  一次发送完整规则及转换快照。Node 负责启用筛选、order 稳定排序、逐条预算
  （缺省 3000ms）和末尾简繁；规则执行依赖运行器可用。原生 SQLite 仍独立保存
  书架、历史、排版与净化配置，Node 不另建配置仓库。
  导入预览和普通保存不调用规则检查 RPC，关闭规则处理器不阻止本地配置编辑；
  正则编译等错误只在实际 transform 使用时报告，已保存配置不因阅读刷新失败回滚。
  普通配置与执行的边界遵循[设置存储契约](../common/settings-storage.md)，不为小说再建运行器配置副本。
  首次普通载入处理失败可读原文，重算失败保留上次完整正文与锚点；
  目录刷新、换源和支付刷新须处理完整成功，不提交中间结果。
  每个保留阅读会话记录成功应用的 rules／conversion；
  设置变更不打断首载／换源，处理完成及旧进度保存排空后均核对最新输入再提交。
  隐藏／后台停止后续准入，不清除未完成需求，返回可见／前台时复用原文补算；
  首载尚无正文时保留首载或已明确选章的意图，返回后按当前会话重新准备，隔离迟到结果。
  待选歧义目录及已明确选章的恢复均绑定产生目录的书源快照／revision；
  当前源或候选换源更新／停用后，待选失效并提示重新载入，不把旧目录交给新版来源，
  不替换当前可读状态；旧章节选择页的回调不再发起请求。
  待选歧义章节、未知作者确认及购章不由 resume 自动确认，关闭清除未完成意图。
  取消购章确认返回可见阅读页也补算，不依赖 page sheet 触发隐藏回调。
  成功后的相同输入及单纯排版变化不重复处理或下载。
  处理器关闭取消并等待自身接受的 RPC，不关闭共享运行器。远端错误保留明确分类，
  取消及关闭拒绝迟到结果。
- `RuntimeHTTPClient` 普通调用默认 30s；仅 `source/rules.process` 按需复用专用
  HTTP session，request／resource timeout 均以 URLSession 的 0 语义关闭。
  Node 的共享串行队列可先执行其他合法批次，客户端不计算预算或增加批次总时限；
  逐条执行预算仍由 Node 控制。调用方离页或切换仅退休前端接纳、不取消已在途短请求，客户端关闭立即撤权、
  取消并等待专用 session 的真实 invalidation；不延长其他 source 方法。
- 首页、分类、搜索、书架和历史的书卡统一直达 `NovelReaderViewController`。首次打开从导读页（`index = -1`）开始，展示书籍资料和入架、开始阅读等操作；已有进度按锚点恢复。仅浏览导读页不写正文历史。`NovelReadingSession` 维护章节流窗口（`streamChapters: [NovelStreamChapter]`）、按来源身份与 revision 绑定的会话章节缓存、单飞 `prefetchTasks` 及按预载任务登记的非交互 `prefetchOwners`（向 `NovelWebBroker` 注册 `allowInteractive: false`）：无历史目录就绪后立即触发 `preloadChapter(0)`，前后翻页或连续滚动按需触发相邻章预载，通过 `commitChapter`、`activateStreamChapter` 与 `pruneStreamWindow` 协同提交、基准线切章及窗口裁剪；`sourcesChanged`、`leave` 与 `close` 立即停止新预载准入并释放全部 `prefetchOwners`，退出／关闭在 `closeTask` 中物理排空全部在途 `prefetchTasks` 后再释放阅读会话。目录、换源、排版与背景设置、自动阅读和点击区域编辑均在阅读器内呈现。三段式与九宫格分别保存每个区域的菜单、前翻、后翻或无动作设置。
- 连续滚动（`.scroll`）在单一 `UIScrollView` 内串联流窗口章节（封面页 `index = -1` 置于流首），由多 section `NovelReaderTileRenderer`（接收 `[NovelReaderScrollSection]`，各段按自身 `originY`、`height` 与独立图片字典合入分块瓦片并支持后台预光栅化）复用分块绘制层，自动滚屏在支持的设备上请求最高 120Hz 刷新。覆盖（`.cover`）、平移（`.slide`）与无动画（`.instant`）分页使用三个 `NovelReaderPageSlotView` 容器（`prevSlot`／`curSlot`／`nextSlot`）承载正文瓦片、嵌入封面页（仅 `curSlot` 承载封面时开启交互）或加载占位指示器，支持跨封面与跨章跟手切换及覆盖模式动态边缘阴影。交互手势边界由 `shouldBeginInteractiveBack`（仅左缘 `x <= 28` 或 `.scroll` 模式允许系统返回，保证分页模式下第 1 章第 1 页右滑可平滑回到封面页）与 `gestureRecognizerShouldBegin`（`.scroll` 模式下即便处于封面页也禁用水平 `pan`）共同约束。向前跨章落在上一章末页；`ios_novel_progress_extras` 记录行内偏移比例与标题区位置，重排或再次打开时与正文锚点共同恢复视口。
- 阅读器提供覆盖／平移／无动画分页／连续滚动。页号是派生状态，文字 UTF-16／组合
  字形与图片相对锚点才是重排事实；字体、字重、边距、Safe Area 和高清图片晚到
  不代表用户移动。正文变化重新解析锚点，必要时按章内比例回退。
  目录刷新、冷恢复与换源共用唯一 URL／规范化章名匹配，歧义显式选章，不夹取旧序号。
  同名未知作者候选可选，但需详情核验与用户确认；双已知不同作者拒绝切换。
  刷新候选的 book／variable、目录、正文、章节序号及锚点在完整准备且实际会话仍有效后同步提交；
  下载／处理失败或取消保留原显示及可保存进度，目录缩短或重排不提前替换当前章节。
- 只有实际展示正文／锚点变化才接受进度写入，静止重绘不重复落盘。隐藏／后台退出
  自动阅读并保存；后台保存借用系统 background task。阅读页退出退休页面意图、挂起 WebBroker SSE、停止新的插图读取准入，并等待在途排版设置持久化完成；已在途短 RPC 与图片读取不取消或阻塞等待，图片读取自然完成并写入共享图片存储。仅应用关闭与重置取消并等待全部任务物理排空。
  首载、补作者及候选换源／刷新在准备阶段取得与 book 准确对应的 Node identity，
  随成功正文一起接受；换源准备不提前保存新来源，失败／取消保留旧来源与进度。
  新正文实际展示后，保存 owner 捕获已接受的 book／identity／锚点，一次本地原子 record，
  display／flush／close 不再调用身份 RPC，运行器不可用仍可保存。保留本地 ID、
  书架、置顶与历史关系；未知作者补全后，第三源同已知作者仍匹配同一本地书。
  阅读时隐藏 dock 和音乐控件，不停止音乐；退出恢复。
- 同进程数据重置与装配关闭等待同一 `NovelFeature.close()`，排空发现、搜索、阅读、存储和 Web owner。
  普通系统终止不依赖析构或终止回调补存进度，已确认保存以运行中的 COMMIT 为准。
- `NovelRuntime` 借用 App 唯一 HTTP client，将 `rules.process` 与 `library.releaseImage` 一并纳入幂等断连重放范围（与只读 `library.invoke` 动作一致），并以 `after: -1` 订阅 source 事件流。在底层共享连接层，`RuntimeHTTPEvents` 对未终止客户端上的单条 SSE 正常 EOF 仅向该流返回 `.connectionFailed(NSURLErrorNetworkConnectionLost)` 而不置 `connectionLost` 或触发 `onConnectionLost`（避免影响共享 `RuntimeHTTPClient`），`RuntimeEmbeddedLauncher` 在内嵌执行器仍存活且可恢复时若 `rebindSession` 返回 `.closed` 则回退 `startSession` 重建会话。`NovelImageStore` 持有独立 `cover`／`content` 单飞池，
  共用 `SQLiteArtworkByteCache` 的 `cached_images` 与资源目录；封面按缩略需求解码，正文保留原尺寸。
  图片只走受信 opaque reference，传输不设总字节配额；正文插图展示槽位绑定书源版本、书籍、章节与正文块位置，跨章或切源的迟到回执不得覆盖当前章节槽位。插图读取在章节分页布局落定及可见视口变化后准入；滚出或隐藏不取消已在途读取，当前页面／流窗口内保留已准入资源，卸载、窗口裁剪、身份变化、来源退休或关闭按 owner 边界释放。
  `NovelSourceClient.readImage` 在读图完成后通过独立非取消任务执行 `library.releaseImage`：读图本身失败时仅记诊断日志并原样抛出读图错误；读图成功但释放遇 `CancellationError`、`.closed`、`.cancelled` 或 `.connectionFailed` 时仅记诊断日志并返回图片数据；仅运行器在线且释放返回非预期协议故障时抛出 `imageReleaseFailed`。封面与正文插图的释放故障不写入全局 `feature.error`，避免跨页滞后或双弹窗。HTTP 成功获取收据不因晚取消被丢弃；消费者与 owner close 共用实际释放收据，
  释放失败可观测，关闭等待真实完成。
- `NovelWebBroker` 通过 `/v1/source/events/{sessionId}`（`after = -1`）SSE 接收当前 Web 交互快照，
  以 `web.respond` 完成或取消当前待办，不轮询；隐藏、切源或断开立即关闭流并释放交互。SSE 传输错误（`.connectionFailed`／`.timeout`／`.closed`）仅记诊断日志并取消当前挂起交互，不推给全局 `onError`；其中仅瞬态 `.connectionFailed` 与 `.timeout` 在仍存在订阅 owner 与活跃调用时于观察任务内执行可取消的指数退避重连（300ms／1s／2s 上限），遇 `.closed` 直接结束观察而不循环重连。`web.respond` 回执对 `.closed`、`.cancelled`、`STALE_SOURCE`、`STALE_SESSION` 静默忽略。
  每次受控 Web 使用全新 nonpersistent `WKWebsiteDataStore`，以 owner 的 cookies
  精确播种，不拆 Cookie header 或扩大 Path／Domain。基线与最终 WK store 比较，
  按 Cookie origin 回传新增／修改／删除；取消、源退休不回传完成结果。
  URL 正则通过同一处理器的固定 matchUrl RPC 执行；页面关闭仅退休页面意图并阻止迟到结果回写 Cookie，不取消已在途短请求，也不关闭共享处理器。等待远端匹配期间取消或退休同样禁止 Cookie 回写。
  Foundation 把 SameSite=None 与未声明都投影为 nil：仅在 name／domain／hostOnly／path
  全部相同、实际策略不可见时，从 seed 延续已知 None 到基线，再从基线延续到最终快照；
  实际 Lax／Strict 优先，其余 nil 保持未声明。快照只枚举实际 store，不复活删除项。
  公开 API 无法无损区分网页新建 None／未声明、既有 None 撤除、Lax／Strict→None
  或同键删后重建；此平台边界已接受，不使用私有 API 或历史响应头猜测。
  JavaScript 保留 null／false／number，参数保持原槽位；仅 request／browser 包装页面
  响应，webviewajax 保留脚本原值；Legado browser 返回页面响应，
  sourceRegex 返回资源 URL，override 命中先取消导航。未核实 QYSG 扩展不猜签名或
  套用 Legado StrResponse。无 URL 的验证码可直接输入。
- 购章先显示书名、来源和章节，只有原生“确认购买”按钮调用 payAction；取消无购买
  调用，成功刷新目录并按原章节 URL 定位。新目录元信息／已购标记优先，目录缺失的
  content／pay 开放字段保留，支付上下文的最新 variable 带入下一次 content；
  成功支付回执独立保存在会话内待刷新上下文中，后续失败／取消不回滚支付，也不发布
  候选显示。目录／正文新返回的字段及正文 variable 即使净化失败仍保留于该上下文；
  显式刷新、同章跳转或再次确认仅重试目录／正文，不重发已成功的 payAction。
  已转到另一章时，目录刷新仍匹配当前锚点；成功提交支付章正文后清除待刷新上下文，
  源 revision 失效或会话关闭同样清除，resume 不自动重发购买。

日志只记录脱敏状态和错误，不输出令牌、Cookie 值、正文或私密查询。

## 模块职责

`MeowNovelFeature` 按职责划分为 `Sources/`（原生配置与共享关系仓储）、`Library/`（书架／历史和阅读设置）、
`Browse/`（首页、栏目详情、多源搜索与各自会话）、`Reading/`（正文与进度会话）、
`Reader/`（原生阅读呈现、目录／换源／购章组件）、`Artwork/`（双图片池）、`Runtime/`（执行、规则及 Web 事件适配）、
`Settings/`（书源、替换规则、搜索净化与导入／导出）、`Web/`（受控 WK 呈现与 Cookie 差异）和 `Debug/`（领域语义调试适配）。
每个页面控制器与独立组件各自组织文件；页面不兼任配置、发现或图片资源的长期 owner。

## HTTP 路由与验证边界

HTTP 路由要求 `library.releaseImage` 以原大小写进入受信 source HTTP 路由。首段为小写字母，后续点分段允许 lowerCamelCase，并支持影视多段方法及全串匹配；路径、编码分隔符、query／fragment、空白／控制字符等非法 operation 在发请求前返回 `invalidRequest`，语法合法但未发布的方法由服务端返回 `METHOD_NOT_FOUND`，source 响应契约精确校验。App 沿用全局 `NSAllowsArbitraryLoads`；运行器 HTTP 无需认证头，源站 Cookie 仍由对应书源 owner 管理。

领域语义调试接口见[Debug 模式](debug-mode.md)，来源协议可用性与平台 Web API 边界分别判定。

## 原生书源与替换管理

管理与导入行为、当前书源协议字段和净化表单遵循[共同管理契约](../common/novel/reading.md#书源与替换管理)。

`NovelSourcesViewController`、`NovelRulesViewController` 使用 MeowUI 的 `ManagementListView`、`ManagementFormView`、`ManagementDialog` 与 `ManagementImportView`。管理／编辑页使用公共 App 页头，页面背景和表面遵循[设置语义配色](architecture.md#设置语义配色)。来源管理使用搜索／圆形工具栏、24 点外距、22 点整表圆角、紧凑行和底部批量栏，适配动态字体与窄屏；同一列表供视频源、音源复用。书源和替换规则编辑器采用与阅读器一致的分组卡片，单行输入使用统一的 42pt 行高。键盘不覆盖输入。地址输入使用标题在上、下划线输入在下的公共字段结构；地址与导入确认以居中浮窗覆盖当前页面，保留后方内容；已受理操作按实际 owner 结算。二维码图片使用系统 CoreImage 解码。

小说设置提供书源管理、替换规则、「搜索净化」、搜索并发、「自动换源」与「自动换源并发」。自动换源并发默认 `10`，仅在自动换源开启时可调整；搜索净化页只管理按序启用的净化规则。阅读排版在阅读器内设置。

书源有启用整源、发现和搜索三个开关。发现要求总开关、发现开关与相应动作；小说搜索和阅读器换源要求总开关、搜索开关与 `search` 动作，候选缓存的消费边界见[共同阅读契约](../common/novel/reading.md)。已停用的书源仍可显式检测。分步诊断验证发现和搜索链取得真实书籍并可读取目录与正文，采用静默 Web 模式，不打开交互弹窗。

`valid` 恢复整源并启用已声明的发现和搜索能力；`explore_error` 恢复整源与搜索、关闭发现；`search_error` 恢复整源与发现、关闭搜索；`invalid` 关闭三个开关。手动开启整源不会同时开启发现或搜索。最近一次检测可查看汇总、检测时间和各步骤；仅诊断变化不产生书源云同步或运行器配置变更。


## Reader 移动端布局契约

阅读器在正文沉浸态隐藏系统状态栏，根容器与导航宿主将显隐决定转发到阅读页。顶部保留安全区留白，安全区下方的章节名可点按返回，无章名时显示书名。底部安全区上方的状态栏显示当前章内进度（百分比、一位小数）、`HH:mm` 与电池；显示主控制栏或非自动阅读面板时，系统状态栏按阅读主题显示。导读页隐藏两条阅读状态栏，未展开控制栏时提供独立的轻量返回按钮。电量监控在状态栏可见期间按引用计数启用，最后一个使用者离开时恢复原系统设置；时钟在可见期间对齐分钟边界刷新，离页或失活时释放监听与计时。

主题索引为 8 套独立色阶，其中 `6` 是夜间、`7` 是纯白；页面背景、纸张、文字与浮窗颜色彼此独立。导读页控制栏不提供正文进度、章首／章尾或自动阅读操作；正文简介以居中浮窗呈现。导读的「开始阅读」在加载期间以加载状态替换按钮标题；嵌入连续滚动流时不再独立滚动。

首次打开按共同阅读契约分流：无历史时预取第 1 章有效正文，全源失败则导读页「开始阅读」禁用并显示「暂无书源」；有历史时优先读取本地会话缓存或历史源，正常不自动换源，仅历史章无缓存且历史源失败防白屏，或底部加载下一章的历史源失败时触发。自动换源仅探测 `enabled && enabled_search` 的匹配来源，首个有效正文返回即早停，无次数硬上限且已在途短请求不强杀、不覆盖当前状态；关闭总开关时如实呈现错误。底部全源失败保留当前正文与进度，并行内显示「暂无可用书源」。

左右操作圆钮与导读返回钮使用区别于纸张的主题强调底色和边框。顶部菜单底边、底部菜单顶边以及设置、目录和自动阅读抽屉顶边以一物理像素的主题分隔线区分，抽屉与底栏相邻处不叠线。目录与设置紧贴底部菜单栏展开，书源与简介使用独立浮卡；再次点按目录或设置只关闭对应抽屉，保留主控制栏，点按外侧遮罩关闭整个控制界面。四个二级设置页（字体、背景、间距、更多）向上滑入覆盖主设置页，返回时向下退出，遵守系统减弱动态效果设置。颜色选择使用 `UIColorPickerViewController`，浮窗背景可单独设置；「操作设置」与「点击区域模式」位于同一行，编辑器仅配置当前三段式／九宫格的区域动作。

自动阅读的运行态与设置抽屉的显隐彼此独立。只有启用自动阅读时底部状态栏才显示「设置自动阅读」入口；设置抽屉在底部按内容撑开，展开、调整速度及切换分页／滚屏不会关闭抽屉或停止自动阅读。手动拖动滚屏在拖动及惯性滚动期间暂挂自动时钟，结束后从当前位置继续；显式退出、离页或失活、来源失效及末章结束会结束自动阅读。

滚屏正文由视口固定的渐变透明度遮罩在顶部和底部平滑渐隐，自定义背景图与纯色主题共享该方式；导读内容抵达视口顶边时取消顶部渐隐。导读与正文使用相同视口几何，状态栏及抽屉显隐不改变正文视口高度。首次读取的默认排版为字号 `20`、行高倍率 `1.75`、段距 `14`、左右边距 `20`、顶部与底部边距各 `8`；行高倍率可调整至 `1.2...4.0`。章节标题左对齐，字号为正文字号加 `5`，上、下各留 `12`、`24` 的间距。

阅读器水平分页（`.cover`／`.slide`／`.instant`）通过三个 `NovelReaderPageSlotView` 槽位实现封面↔正文与跨章跟手翻页，上下滚屏（`.scroll`）通过多 section `NovelReaderTileRenderer` 在单滚动流内分块复用并后台预光栅化临近瓦片。模式切换保存 `capturedAnchor` 与 `inkHeight`，以正文锚点定位而非页号跳转；排版变更经防抖后持久化，实时重排保持句子锚点。

书源管理支持多行 URL 并发网络导入，批量预览合并后提交；QYSG HTML 书源的 `origin` URL 在预览与保存中保留。`NovelHomeViewController` 直继 `PosterHomeViewController`，不再通过独立 discovery 内容控制器承载首页。

## 搜索、待办与阅读位置

小说搜索列表按相关度呈现分批回执，以稳定卡片身份增量移动或更新变化项；聚合与原始列表分别保留滚动位置，副标题仅显示作者（为空则隐藏）。小说搜索按净化后的查询及书源、规则指纹逐源缓存所有成功页、下一页页码及可继续状态，保留三十分钟，按最近使用淘汰至最多 48 项、12 MiB。冷命中直接恢复已得条目和耗尽状态，仅从未耗尽来源的下一页继续；单源失败不抹掉已得页。小说搜索使用小说专属 `search_concurrency` 偏好控制来源请求并发，默认 64；搜索与自动换源并发分别由 `search_concurrency` 和默认 `10` 的 `auto_switch_concurrency` 控制。离开搜索页、关闭换源弹窗或进入阅读器取得首章正文／命中历史进度时暂停后续派发；在途短请求照常归并进缓存与会话，再次使用时复用结果并从断点续跑。Web 待办通过 `callId` 与搜索会话关联；同一快照存在多个有效待办时，完成或关闭前一项后自动继续下一项，迟到待办不覆盖新会话。普通分页统一使用章节响应 URL 与锚点地址，换章时释放上一章插图资源；书源纯调序不递增单源 `revision`，内容变更才刷新相关栏目与缓存。

## 受控网页与书源登录

自动搜索、取态和规则网页由 `NovelSilentWebRunner` 驱动不可见的非持久 `WKWebView`，不弹出交互浏览器；交互模式仅在书源管理、阅读器或发现页显式允许时呈现。搜索会话收到交互请求直接取消回执。静默网页有十五秒总期限，首次采集未命中目标资源时继续等待跳转或异步加载，完成或超时释放网页槽位。静默网页支持 JS 质询后的稳定等待与 Cookie diff，书源管理可对声明 `login` 的 Legado／QYSG 书源手动登录，重搜复用已保存 Cookie。


应用失活时阅读器仅暂停自动阅读；有待保存进度时立即提交刷盘，不挂起小说搜索或章节加载。三域请求由 App 级后台续跑窗口等待结算，系统配额到期时仅暂停可恢复的长连接／搜索观察，回前台后恢复，不把应用失活视为页面离开。
