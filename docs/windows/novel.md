# Windows 小说

共同业务、共享纯规则与排版位置语义见[小说业务与阅读契约](../common/novel/reading.md)。本端原生书源 owner 直写共享 SQLite，执行使用 `source@0.3.0` / `source.runtime.v2`，RPC 与受信图片见[运行器书源仓库](../runtime/source-library.md)，通用请求与撤权作用域遵循[三层异步模型](../common/design-philosophy.md)。

`NovelCapability` 装配在影视之后，拥有 `novel-home`（首页）、`novel-data`（隐藏栏目详情）与 `novel-reader`（原生阅读器）三个路由，不保留独立分类页、书架页或阅读历史子路由；小说的在架收藏与阅读历史与影视统一收口在侧栏顶部分割线上方的公共「历史」页（`HistoryPage`，`小说` 标签下固定 `我的收藏` 与 `历史记录` 两栏，点击书卡统一进入 `novel-reader`）；统一搜索显式区分音乐、影视和小说会话。顶部媒体“小说”进入 `novel-home`，该首项不在下方侧栏重复展示；下方侧栏直接承载 `NovelSidebarView`（已启用书源列表与导入入口）。小说导读与阅读器直接在主窗口内容区打开，保留外壳侧栏、页头与底部音乐条，并支持经顶栏 `小窗弹出` 弹出为独立 `NovelReaderWindow` 辅助窗口。设置沿用壳的小说类别，编辑草稿只在当前窗口内存在，配置经独立 owner 保存。

小说呈现体系按 `Novel/Presentation/{Reader,Views,Dialogs,Settings}/` 分层组织，采用编译期 `{x:Bind}` 的声明式 WinUI XAML 构建：`Views/NovelView.xaml` 负责内容视图切换与阅读器工具栏，首页、栏目详情与公共「历史」页的小说标签复用 `Shared/Catalog/CatalogBrowseView.xaml`、`Shared/Catalog/CatalogShelf.xaml` 与 `CatalogCard`，小说卡片隐藏视频播放角标；详情、侧栏、设置及各类编辑／导入／目录／换源／分组浮层均以独立 `.xaml` 视图声明。普通文字统一使用系统常规字体，层级只通过字号区分；主题复用公共设置与能力资源。导入预览列表与全选控件使用共享圆形管理复选框，净化规则编辑仍使用方形复选框。

封面通过 App 注入的全局 `ArtworkService` 与 `ArtworkImage` 呈现。阅读导读封面复用公共 `MeowFilm.Artwork.NoCoverTemplate`，不单独绘制占位文字或监听重复的图片状态。小说业务只提供包含来源身份、revision、bookUrl、图片 URL 和 kind 的受信资源描述；受信读取使用来源 Cookie／请求头但不把凭据交给公共图片客户端，结果由 `SQLiteArtworkDiskStore` 归入缓存库 `cached_images`。原生封面像素和请求随稳定条目保留，正文图片由阅读器 `ReaderImagePixels` 按章节与实际解码宽度持有，不另建小说封面组件或缓存仓库。

发现、书架、历史、书籍、设置、编辑器及阅读可视面均位于同一 Shell WinUI 呈现树内，弹窗统一通过 `DesktopModalHost`（`ShowDialogAsync`／`ShowSurfaceAsync`，支持 `stack: true` 叠层确认）居中呈现，不保留 WPF 可视岛或独立窗口追位。阅读核心仍保留 Win2D／DirectWrite 正文排版与绘制（`NovelReadingSurface`、`NovelPageRaster`、`CanvasTextLayout`、`CanvasRenderTarget`、`CanvasImageSource`），字体枚举使用 `CanvasTextFormat`，颜色使用 WinUI 类型转换，图片使用 SkiaSharp 解码；小说数据、规则或存储 owner 不变。

## 首页与栏目详情

阅读器默认承载在主窗口内容区域；可独立弹出的 `NovelReaderWindow` 在其独立的 `XamlRoot` 中持有独立的仅阅读器 `NovelView` 宿主，与主窗口共享同一阅读会话（`NovelBookSession` 与 `NovelAnchor`），不重挂载同一 `UIElement` 阅读表面，停靠与弹出不另建阅读会话。桌面阅读正文纸张列默认宽 `540 DIP`（用户可调，夹取范围 `420..580 DIP`），居中呈现；整舞台支持鼠标左键拖拽／滑动与惯性，页面表面使用三槽环形复用，正文图块按 512 DIP 环形槽复用。元素排版按 1:1 尺寸约束，不以缩放改变排版尺寸。目录为单列纵向列表。

进入首页或栏目详情页（`novel-data`）时，导航提交路由并启动加载，不等待书源网络请求完成。发现请求按实际请求对象确认结果归属，模块关闭时等待在途任务完成。两页共享一个活动书源及该源 `exploreKinds` 构建的栏目集合。首次准备来源投影后，默认选择排序中首个启用、允许发现并同时声明 `exploreKinds`／`explore` 的来源；后续由侧栏显式切换，不跨源聚合，不因失败或来源停用而静默换源。页面只展示运行器返回的真实字段及来源，没有统一评分、完结筛选、热度排序或榜单正则推断。

`exploreKinds` 的返回顺序保持不变：空 URL 项作为分组标题（形成一个多子项栏目，首项作为首页横向架默认预览入口），未归属分组标题的非空 URL 项各自形成独立单入口栏目，不含有效 URL 项的空分组省略。首页复用影视首页同一套 `CatalogBrowseView` 与横向 `CatalogShelf`（`Shelf` + `CatalogCard`），在所选书源的 `exploreKinds` 返回后一次性并发调度全部栏目，不依赖滚动视口准入或栏目并发信号量；栏目标题带右侧 chevron，点击进入 `novel-data`。栏目详情页复用影视数据页同一套虚拟化 `MeasuredGridView` 网格、顶部刷新与胶囊“加载更多”：当栏目包含多个子分类选项时展示“分类”筛选行（`FilterChrome.xaml` 样式），单入口栏目自动隐藏筛选区；默认首项直接复用首页已加载的第 1 页书籍而无需重复请求，切换子分类停止旧查询后续准入并从第 1 页加载，新结果按当前查询发布，已在途短请求自然完成。“加载更多”按连续页码请求并按 `SourceIdentity` 去重，无新增书籍时结束分页。

分类逐项消费标题与 URL，书籍逐项消费书名与非空 `bookUrl`；坏项不影响同批健康项，原始附加字段仍供页面读取。分类或书籍列表的坏根及非空全坏响应报告失败，不提交候选分类、书籍或页码；合法空数组与仅含分组标题的分类保留空状态，更多失败重试原页。

`NovelDiscoveryState` 与 `CatalogSectionState` 区分待加载、加载中、成功、空、失败、已取消和不可用。切源或切换子分类清除对应旧查询结果；分页失败保留已加载页并由同一按钮重试。Shell 通过显式页面可见性契约下发状态，页面隐藏停止后续请求与图片准入，已在途短请求自然完成，返回时按当前查询恢复；来源 revision 与实际请求／会话身份隔离迟到结果。来源失效时保留所选身份、清除旧栏目；可用来源的新 revision 通过刷新或恢复路由重载，停用／删除的来源保持不可用，直到用户显式选择其他来源。书卡按 `SourceIdentity` 增量协调，书源 revision、书籍或封面 URL 变化时才替换对应图片；书籍详情保留 session 的页面和封面，只更新元数据、书架状态与目录差异。统一搜索小说结果采用相同成员／图片身份边界，状态回执不清空书卡。

`NovelCapability` 实现 `IDesktopSidebarSource`，保留同一个 `SidebarView`，只投影真实已启用书源；当前源可切换，无发现能力的行不可请求。`Sources.Changed` 更新来源投影，不形成第二书源库。管理图标发出 `SettingsRequested`，Shell 仅为当前 owner 打开既有设置，不增加设置路由或重挂 SettingsView。侧栏导入及空页导入复用现有网络／内容预览和多选确认；HTTP(S) 地址使用 URL 预览，确认后只导入选择定义，不重复下载，也不强制改写源的 enabled 标记。

阅读器第一个页面为书籍导读。无历史书籍停留在导读页，预取目录与首章但不写进度；有历史书籍则直接恢复所选来源的章节锚点。来源未返回封面地址时，发现页、公共历史、统一搜索的小说书卡（CatalogCard）与阅读导读页封面（NovelReaderIntroView）保留封面比例并显示公共 MeowFilm.Artwork.NoCoverTemplate 矢量图形占位，不生成或补配其他书籍图片；该占位沿用主题与系统高对比颜色。

操作通知按事件通过公共 `NoticeOutlet.Post` 发布，页面状态重绘不重发保存或导入结果；保存回执与运行生效失败是独立通知。绿色书源点只表示启用，不证明实际发现取数通过。`WEB_INTERACTION_REQUIRED` 保持失败状态，在页面失败状态与错误通知中显示“书源需要网页验证”并提供重试，不呈现为“暂无书籍”。纯脚本响应与真实空榜的运行器错误边界见[Reader 来源](../runtime/reader-source-runtime.md#兼容边界)。

## 书源配置与设置保存

切换来源确认使用可叠加的模态层，父层保持打开。书源导入支持多行 URL 批量输入；预览项内联显示「新增」或「已存在」徽标。阅读外观变更以 180ms 防抖持久化；共享阅读外观在 iOS 与 Windows 间往返保留共同字段，Windows 专属字段仍留在本端扩展关系中。

`NovelSourceConfiguration` 是 Windows 唯一书源配置 owner，通过 `NovelSourceStore` 与 `NativeDatabase` revision CAS 读写共享 `novel_sources`、`novel_source_definition_nodes` 及 `owner_revisions('novel.sources')`。原生配置与外部交换投影包含：

```text
{version:1,revision,sources:[{installationId,revision,name,sourceUrl,group,order,
  enabled,enabledExplore,protocol,definition}]}
```

打开设置、预览、导入、编辑、管理与导出不等待运行器。`order` 使用 `double`，对应共享 `sort_order REAL`；批量管理更新在同一 SQLite 事务中同步更新定义节点的 `bookSourceName`、`bookSourceGroup`、`customOrder`、`enabled` 与 `enabledExplore`，避免之后编辑／导出时旧定义覆盖管理值。导入替换同一 `installationId` 时单源 `revision` 严格递增，确保运行中的来源实例按新配置退休。原生配置只投影当前字段，实际运行可用性由运行器确认，JavaScript 初始化不是保存门禁。SQLite schema、owner revision 和 CAS 保证提交边界，不存在整份原始 JSON 文档的内部存储或旧数据回退。重复身份不猜测归属；无法解码的单源定义以 `CORRUPT_STORAGE` 隔离，不阻断健康来源管理。

保存后经 `RuntimeSettingsChange.NovelSources` 发送仅含变化目标的 `POST /v1/settings/changed { block: "novel.sources", sections?, sources? }`。Node 直读共享目录并按需懒解码实际使用的来源；运行器未启动时不为通知启动，通知或初始化失败不回滚保存、不重启整体运行器。调用、图片与 Web 仍按当前源 revision 和真实资源清理约束执行，不能凭离线保存认定书源可用。Cookie／源私有变量仍由运行器单独持有。

设置页提供“书源管理／替换净化／搜索净化”；搜索净化规则初始为空；「自动换源」默认开启，设置提供「自动换源并发」（默认 `10`，受总开关控制）。排版设置属于阅读器浮层。设置页首次加载书源投影后驻留内存；宿主隐藏保留已加载章节图片与在途解码，恢复可见时复用当前投影，侧栏导入或真实变更时更新，不因设置大类切换强制重读。页内弹窗不改变宿主显隐。设置页隐藏停止新操作，已在途短请求与本地提交自然结算，关闭等待本 owner 排空。列表圆角、背景和内部虚拟化滚动使用公共管理列表样式。加号菜单中新建直接打开编辑浮窗，标题右侧依次为协议下拉、更多、导入、导出、关闭。仅启用且声明登录动作的书源显示登录入口。导入预览用中性色标示已有项，用强调色标示新增项。

编辑浮窗标题与底部操作区固定，不设外层滚动。顶部单行控制条提供类型、启用、发现与 CookieJar，居中下划线标签按协议划分字段，有扩展字段时提供独立标签。控制条和内联字段即时读写同一份草稿，切换标签保留输入。字段区独立纵向滚动，控制条和标签栏在窄窗下可横向滚动。公共遮罩覆盖应用头栏并使用浅灰色；编辑器关闭、取消、Esc、点遮罩、导入及协议切换共用保护流程。初始载入不算输入，用户修改后清空或恢复原值仍算，成功保存重置标记。有输入时提供“保存／丢弃／取消”三选确认，确认位于编辑器内部嵌套层；Escape 或点外部关闭确认等同取消并留在编辑器，保存成功或显式丢弃后继续原动作，保存失败保留编辑器。换协议进入空草稿，已存在源不删除、不做字段转换，新草稿另存。

排版、替换净化、搜索净化、自动换源总开关与并发偏好仍归 `NovelLibrary`；保存只依赖本地回执。纯原生排版立即由本端消费，净化／简繁以最新完整输入送入既有规则处理器：活动正文异步更新，隐藏或保留会话在下一次实际使用时重处理。执行失败保留已保存配置及上次成功正文，不增加无意义的规则配置 reload RPC。

## 搜索与首次打开

搜索会话以净化查询和当前有序的启用搜索来源身份／revision 为边界；每个消费者取得后独立激活、失活与释放。来源阶段、最后成功页、真实来源错误和整体准备错误在单一快照中发布；纯阶段更新不替换候选集合。来源失败不推进页码、不在同一会话重试；合法空页或全重复页结算后停止该来源分页。活动消费者全部失活时停止新页面准入并解除对应 Web 观察，在途短请求仍自然结算到原会话；来源配置变化替换事实会话并重绑现有 holder，隐藏 holder 不启动请求。书卡投影由实际显示消费者按当时候选、净化规则、显示模式与锁定封面输入计算，不写入搜索事实。查询按来源版本与清洗规则隔离缓存，各来源每次成功回页在同一事务提交候选、下一页和可继续状态；失败不删除已有页。冷命中复用已完成来源，仅补未完成来源；后续加载从各源保存的下一页继续，已耗尽来源不再派发。缓存期限 30 分钟，开库、读写清过期，写事务按最近使用限制 48 条、12 MiB。

首次无历史打开即时提交 `novel-reader` 路由并在后台异步准备导读与首章（`RestoreNavigationAsync` 同样即时提交 `novel-data` 路由并异步加载分类，不阻塞导航）。`bookInfo` 规则或网络失败时，只要书籍保留目录/主页地址即可降级继续读取 `toc`。导读准备中可加入书架和手动换源；`NovelBookSession` 维护章节流窗口（`StreamChapters: IReadOnlyList<NovelStreamChapter>`）、按来源身份与 revision 绑定的会话章节缓存、单飞 `prefetchTasks` 与独立取消源 `prefetchCts`（预载任务纳入 `work` `NovelOperationLifetime`）：目录就绪后立即后台单飞预载第 1 章并挂入流窗口，相邻章预载通过 `PreloadChapterAsync`／`ActivateStreamChapter`／`PruneStreamWindow` 协同管理。`ContentAsync` 的 `backgroundPreload` 路径向 `NovelSourceService.InvokeAsync` 显式传 `allowInteractive: false` 且不调用 `ReportError`（保留失败状态供用户显式进入该章时以交互态重试）；`SetOpenTarget`、`InvalidateSources`、换源与 `PrepareShutdownAsync` 立即取消并重置 `prefetchCts`、清空失效流缓存、停止新准入，并在关停时经 `work.PauseAsync()` 物理排空全部在途预载。无历史时预取第 1 章有效正文；全源失败时导读页「开始阅读」禁用并显示「暂无书源」。自动换源由总开关控制，默认并发 `10` 且不设次数硬上限；只并发探测满足 `enabled && enabled_search` 的匹配来源之目录与目标章正文，首个有效正文返回即早停。已在途短请求不强杀、不等待并正常归并，但不得覆盖当前状态，不用 `generation`／`epoch` 票据；关闭总开关时不自动换源并如实报告具体错误。历史打开优先读取本地会话缓存或历史源，正常不自动换源，仅历史章无缓存且历史源失败防白屏，或底部加载下一章的历史源失败时触发自动换源。底部全源失败保留正文与进度，不锁死阅读器，仅在章节底部行内显示「暂无可用书源」，上滑回看正常保存进度。确认的同书来源候选存入独立可重建缓存库，读取时要求当前来源及搜索启用、声明 `search` 且 revision 一致；缓存不包含章节正文、书源定义或凭据，历史恢复只读缓存候选，不触发搜索。

## 阅读数据与生命周期

`NovelLibrary` 通过 `NovelLibraryStore` 使用永久库共享 `novel_books`、`novel_progress`、`novel_book_variables`、`novel_rules` 与 `novel_reading_settings` 等强类型 `STRICT` 表，保存稳定 bookId、书架、历史、阅读位置、用户净化规则与排版；背景图由共享 `background_image_blob` 保存。来源配置关系遵循[共同存储契约](../common/settings-storage.md#共享设置直读与变更通知)。内部业务字段使用声明类型，仅第三方书籍扩展与书源开放定义使用 `StorageValue` + `TypedValueNodes`，保留精确数值和 UTF-8 键身份。单书、排版和规则在事务中分别更新，不把完整业务 JSON 文档存入数据库。损坏的根或当前编辑记录拒绝提交，不覆盖其他记录；SQLite 提交失败不会发布候选快照。

阅读字重唯一保存在共享 `novel_reading_settings.font_weight`（100–900）；Windows 专属偏好不另存一份字重。所有外观字段由 `NovelLibrary` 在事务内对权威当前值应用字段更新，不用视图的旧整份设置回写。传输 `bold` 由字重数值派生，导入时只在传输边界映射到数值。外观未知模式、简繁值、主题或不可消费字段只在当前控件／阅读消费时回退；打开编辑器或修改其他字段不会把回退值写回，明确修改该字段才替换原值。

净化规则的名称、分组、执行字段、顺序、禁用标记和预算按 `NovelRule` 类型读取，坏的持久字段报告存储损坏。规则扩展不参与管理字段校验，仍随规则保留；正则语法及实际执行预算由 Node 消费，不在原生保存时预执行。无关保存和等值规则重存保持规则快照及精确扩展，坏的启用正则在运行器执行时失败。保留会话按规则输入快照判断是否需要重新处理。

原生源列表投影共享配置；Cookie、源变量由运行器持有。本地收藏、置顶、历史与锚点不依赖运行器就绪；书架／历史继续阅读与详情加／移书架消费原有数据。继续阅读按准确 `BookId` 恢复 entry／会话及锚点，不重新按来源或规则身份选择 canonical 条目；相同来源身份或规则身份的已有条目仍可分别保留。打开书籍、书架／历史列表展示及恢复正文不新增或改写 ReadAt／Anchor，实际阅读进度仍由既有保存路径提交。封面／书籍／正文图片调用直接按当前共享配置准入，不要求先进入首页或设置，也不会以旧书籍恢复已停用／删除的来源。章节模型以开放 JSON 保留目录字段和规则上下文，正文／购章返回的变量更新与原字段一并进入后续调用。

配置列表先读取当前关系字段，管理指标或能力提示在实际需要时按单源解码定义；冷读不执行来源规则，不以提示替代宿主执行许可。缺失或损坏的单源定义报告该源存储损坏，健康兄弟仍可管理与执行。导入替换同一 `installationId` 时单源 `revision` 严格递增，搜索按整源和搜索均启用且声明 `search` 动作的书源执行；小说专属 `search_concurrency` 偏好控制并发，默认 64。搜索／发现按当前配置和实际规则执行，管理操作不等待运行器。

正文块按[共同阅读契约](../common/novel/reading.md#正文与全局净化)消费；失败时保留已有正文、章节、锚点和签名。

保留书籍会话的加／移书架在本地串行写入内读取当前持久成员事实；删除历史后，不从旧会话回填 ReadAt 或 Anchor。即使无书架的历史成员已被删除，再加书架仍保留原 bookId 和当前正文，只有之后实际阅读保存才重新记历史。

`NovelRuleProgram` 通过 `source.runtime.rules.process`（HTTP `/v1/source/rules.process`）发送 `{request:<纯规则输入>}`，消费身份、归并、章节匹配、净化／简繁与固定 URL 匹配结果。调用前取得完整输入快照，transform 一次发送全部规则和 conversion；Node 负责启停、order 稳定排序、逐条 timeoutMillisecond（默认 3000ms）及末尾简繁，URL 匹配预算为 2000ms。Windows 不内嵌规则资源或执行引擎；本地保存、导入、启停和更名不先调用规则检查，净化配置可离线保存。真实正则编译、预算及执行失败在处理正文时报告，整章失败保留上次显示内容，不删除已经保存的规则。

规则 RPC 只接受调用方与连接取消，不套用其他 source 方法的 30 秒 HTTP 总截止时间，避免合法多规则被较短的批次计时器截断；实际执行预算由 Node 逐条落实。App 适配器等待该调用实际结束，`NovelRuleProgram` 在取消后拒绝迟到成功结果，暂停／关闭只取消并排空本 owner 接纳的调用，不关闭共享运行器。整章全部成功才提交显示数据。正文签名变化使旧块锚点失效，按当前章比例恢复；通常重排使用 blockIndex 和 UTF-16 行首位置。

小说主页按 Shell 下发的可见性区分内容遮挡和宿主切换。内容不可见时暂停自动阅读，页内弹窗遮挡期间保留正文渲染帧。宿主隐藏保留已加载章节图片与在途解码，恢复可见时重新呈现当前页面，按需恢复发现加载并应用最新阅读设置。

保留阅读会话记录原始正文及最后成功处理的净化／简繁输入；恢复路由、继续／开始阅读以及设置普通返回显露阅读视图时，以最新输入从原始正文重处理，不重下正文。仅排版变化或等值规则重存不重复处理。处理中输入再次变化则重新处理原始正文，全部成功才提交；失败／取消保留旧显示内容及本地 bookId、章节和锚点，之后恢复可重试。

换源按候选详情计算共享身份，在正文成功后与新来源、锚点一并提交；未知作者补全后，重开本地库仍能把第三来源的同书匹配到原 bookId，保留书架、置顶与历史关系。

已有正文时，显式目录刷新及来源 revision 变化触发的自动重载先准备候选 Book、identity 和目录，完成章节匹配与正文处理后才整体提交章、正文及锚点；失败或取消保留原活动组合。重排目录按旧目标章节匹配，继续跨章使用新索引；首次仅加载 metadata 不记历史。元数据保存保留持久历史的锚点和对应正文签名，进度保存再同步新签名。

阅读视图采用双色舞台与居中的纸张版心。正文顶部轻量章节栏可返回，底部左侧显示一位小数的阅读进度百分比，右侧仅显示本地 `HH:mm`，不显示电池；导读页隐藏两栏。显隐不改变正文与导读共享的版心坐标。正文默认字号 19 DIP、行高 1.75、段间距 14 DIP、附加水平边距 16 DIP；章节标题左对齐，正文保留两全角首行缩进与独立左右／顶部／底部边距。滚屏时透明正文叠在固定纸色或居中裁切的自定义背景图上，顶部和底部状态栏区完全覆盖滚动文字，内侧渐隐至正文；导读顶部不叠渐隐。分页仍随页面绘制纸色和背景图。

工具层默认收起。展开后，顶栏底边和底栏顶边使用 1 DIP 分割线。左侧简介、右侧刷新／日夜切换及导读返回圆钮采用与纸色区分的主题底色和边框。底栏由上一章／下一章、进度滑块和 `目录 / 自动阅读 / 设置` 组成，导读页不显示自动阅读入口。目录与设置抽屉紧贴底栏并保留顶栏和底部操作行，仅收起进度行与侧边圆钮；再次点击同一入口只收起抽屉，点击抽屉外侧空白才退出整组控制。字体、背景、间距和更多设置从底部滑入覆盖设置主面板，返回时向下收起；更多设置中的 `操作设置` 与点击区域模式同行，打开全屏点击区域编辑器。目录仍为虚拟化列表，支持排序、跳转与刷新。

导读页呈现封面、书名、作者、分类、最新章节、简介和书架／阅读操作；阅读中的简介以纸张宽度内的独立浮卡呈现。开启自动阅读后，底部状态栏中间出现 `设置自动阅读 ⌃`。打开紧贴纸张底边的设置抽屉、调速、切换翻页／滚屏模式或点击正文切换抽屉显隐，不退出或暂停自动阅读；速度即时生效并防抖持久化。

裁切的 `PaperViewport` 内由 XAML `IntroHost`（带 `TranslateTransform` 与 `IntroCoverShadow`，Z 序位于 `ReaderSurfaceHost` 之上）与 Win2D `NovelReadingSurface` 统一合成，不再严格互斥隐藏：在 `scroll` 模式下，`NovelReaderIntroView` 通过 `SetEmbeddedScrollDisabled(true)` 关闭内层 `IntroScroll`（简介模态浮卡仍保持独立滚动）并上报实测内容高度，`NovelReadingSurface` 在统一滚动坐标系中串联封面首段与窗口内多章并经 `ScrollOffsetChanged` 实时驱动 `IntroHost` 纵向平移与显隐，距底自动追加预载下一章不跳动，顶部加载上一章精确补偿偏移量，并按阅读基准线同步活跃章与锚点；在 `cover`／`slide`／`none` 分页模式下，两端协同完成封面↔第 1 章与跨章的水平跟手拖拽与缓动（封面页仅向左拖动或向下滚轮进入第 1 章，向右拖动不误触发开始阅读；第 1 章第 1 页向右拖动可回到封面页；`cover` 渲染 `IntroCoverShadow`、`slide` 同步平移双层、`none` 瞬时切换）。物理纵向滚轮由覆盖完整阅读区域的内容层统一分派，工具覆盖层与内容层同级：分页模式导读向下开始首章、正文沿方向翻页，`scroll` 模式交由统一连续滚动流平滑推进；开始按钮、方向性导读手势与滚轮共用已准备首章的开始动作，首章准备进行中不会被重复输入取消，简介浮层不接管滚轮或手势翻页。版面重排只更新展示锚点；导读实际开始和无恢复锚点的显式换章在目标正文提交后保存新锚点，正文反向跨到上一章落在新章末尾；带锚点恢复、同章刷新和首开预取不产生新读进度。用户移动正文位置、跨页／跨章及既有明确保存动作仍按会话当前正文锚点提交。`NovelReadingSurface` 是 WinUI `Grid`，由 Win2D／DirectWrite `CanvasTextLayout` 完成段落与 UTF-16 排版；`NovelPageRaster` 将当前页绘制到复用的 `CanvasRenderTarget`，再写入普通树内 `Image` 的 `CanvasImageSource`，翻页快照持有独立表面。排版只在正文或布局输入变化时重算，绘制请求在 UI DispatcherQueue 合并，当前尺寸的 GPU 目标复用；DPI 取 `XamlRoot.RasterizationScale`，尺寸、主题和系统高对比变化触发重排。覆盖与平移动画使用同树图像的 WinUI transform／Composition 缓动，不移动其他窗口。提供无动画分页与上下滚动，保留指针、滚轮、键盘和自动阅读交互。页号不持久化；字号、窗口尺寸和图片尺寸变化重新从正文锚点定位。滚动定位另记录行内比例及标题区域位置到 Windows 专属扩展表，公共阅读进度仍保持非负 block／offset 和 0..1 ratio。`ratio` 采用正文 UTF-16 长度、图片固定权重组成的逻辑进度，与 `blockIndex` 配合恢复图片内相对位置，不使用全章布局像素推算长图切片。正文图片以 `(ChapterUrl, Block)` 键在当前流窗口内隔离保留，首次进入视口才读取，滚出再滚回不重载；仅当前可见图片在所需解码宽度增大时重解码，窗口裁剪／换章／卸载／来源退休与关闭按章释放；暂时隐藏停止新准入，保留成功像素，已在途读取自然完成。正文按显示宽度解码，不套用封面 512 像素缩略规则。`AppRuntimeClient.Replayable` 包含 `"source.runtime.library.releaseImage"` 支持断连后幂等重放；`NovelSourceService.LoadCoverBytesAsync` 与 `NovelReadingSurface` 正文读图在 `finally` 释放阶段区分读图失败与读图成功：读图已失败时释放异常仅记诊断日志而不覆盖原错误，读图成功后遇传输终止类释放错误（`IsTransportEndedReleaseError`：取消、已释放、关停、`CLOSED`／`CANCELLED`／`DISCONNECTED`／`STALE_SESSION`）仅记诊断日志而不伪报释放失败；`NovelReadingSurface.ReleaseImage` 仅排空 `lease.Task` 并记录异常日志，不将下载失败误报为图片资源释放失败。小说与元数据受信二进制图片统一使用 `IRuntimeImageClient.ReadImageAsync(reference, cancellationToken)` 完整读取；公共HTTP和受信图片读取均不套用编码缓存的单项4MiB配额。原生 byte[] / MemoryStream 表示边界由类型本身处理，不用最大值模拟无限额。自动阅读在退出、离页、主窗口失焦、窗口最小化、打开互斥浮层或到达末尾时停止；手动滚动／拖拽／滚轮／键盘翻页仍触发短时暂停后自动恢复。

布局完成通过 `LayoutCompleted` 刷新页码与章内比例标签，不发送 `PositionChanged` 或启动进度保存计时器。首页、栏目详情及搜索封面同样按实际裁剪祖先和滚动视口取得需求；首屏外不获取，首次进入后由当前挂载页面保留请求、像素和来源引用，滚出再滚回不重取。真正卸载后已在途封面自然完成并写入缓存，迟到请求不覆盖新封面；来源退休或关闭等待实际资源排空。已退役来源不恢复封面准入；替代资源使用新的实际 owner，隐藏／卸载不新取图。真实获取失败不因普通布局通知自动重试。

受控 Web 使用锁定版本的 WebView2 SDK 和系统已安装的兼容 Browser Runtime，不静默安装或分发 Browser Runtime。仅承载当前来源的登录／验证码／动态页面，每次交互使用独立临时 profile，禁止弹出其他应用、下载及额外设备权限。动态 request／rule／webview 在加载和异步脚本完成后自动回传；登录／验证码／browser 保留用户确认。Legado browser 的 value 为带最终 URL、状态和正文的响应对象，由共同 helper 适配成 StrResponse；QYSG 不推测额外返回格式。以运行器 `request.cookies` 为权威种子，普通请求头剔除 Cookie；注入后取得 SDK 实际全量 baseline，完成时以全量 Cookie diff 生成逐 origin 的 `cookieChanges`（含删除），保留 hostOnly、Domain、Path、Secure、HttpOnly、SameSite 与到期信息。结果使用共同 `value/url/headers` 封套；不混入原始响应 Set-Cookie 以免使已删除 Cookie 复活。取消／退休不提交 Cookie；返回前等待 Browser 实际退出并删除临时 profile。购章须先确认具体书籍与章节，随后才调用源声明的 payAction，取消不发购章 RPC。

host-only 与同域 Domain Cookie 互换时，先回传旧 scope 删除、再回传新 scope 写入；避免运行器按归一域／路径／名称写入时误删替代值。Cookie 变更在运行器 owner 与 WebView2 之间保留主域和子域的可见性语义。

章节选择（`NovelCatalogDialogView`）、换源（`NovelSwitchSourceDialogView`）、简介浮卡（`NovelReaderIntroView`）、点击区域编辑器（`NovelClickAreaEditorView`）与阅读设置（`NovelReaderSettingsSheet`）五类阅读浮层由 `NovelView` 自身的 `ReaderSheetLayer` 在纸张列（`Paper`）内承载，宽度随 `Paper - 24 DIP`（默认 `516 DIP`，最大 `580 DIP`），无暗色遮罩，与控制栏互斥显隐并支持外点或 `Esc` 收起。购章确认、分组管理（`NovelGroupManagerDialogView`）、设置编辑（`NovelSourceEditorDialogView`／`NovelRuleEditor`）、导入（`NovelImportInputDialogView`／`NovelImportPreviewDialogView`）及 Web 交互（`NovelWebInteractionView`）统一通过 Shell 内的 `DesktopModalHost` 呈现；未保存确认通过 `DesktopModalHost` 的 `stack: true` 叠层或编辑器内确认完成，不替换正在编辑的父层。浮层实际移除与在途提交／继续动作全部结束后才完成操作回执，一次性解除可见性订阅、取消登记并释放取消源；关闭请求不代替真实排空。管理与设置页的普通浮层宽度不超过 `520 DIP`、书源编辑器不超过 `760 DIP`，并由 `DesktopModalHost` 按实际宿主视口约束；仅书源编辑器接受外点取消并先完成未保存输入确认，其他管理与设置编辑浮层保持外点不关闭。仍打开的手工浮层通过统一通知显示错误并允许重试；已关闭浮层的非取消真实写失败交回页面或设置 owner 的现有通知，普通取消不报保存失败。Web 使用 WinUI `WebView2`，先排空初始化及资源请求，`Close` 后等待环境级 `BrowserProcessExited` 确认整个进程组和用户目录资源释放，再删除临时 profile 并返回；不以主 browser PID 退出、固定延时或文件删除重试代替。

Web 交互由 `/v1/source/events/{sessionId}`（`after = -1`）SSE 快照驱动，以 `web.respond` 返回完成或取消结果；离页、切源或断开立即关闭事件流及呈现，不做定时轮询。`NovelSourceService.InvokeAsync`／`InvokePhysicalAsync` 经 `allowInteractive` 标志隔离后台预载与搜索的非交互调用（拒绝非自动交互弹窗）；`PumpWebAsync` 在收到瞬态 `DISCONNECTED` 或流正常结束且仍有活跃调用时，在归属 `webPumps` 的同一观察循环内执行受 `observation.Token` 控制的指数退避重连（300ms／1s／2s 上限），关停时由 `PrepareShutdownAsync` 取消观察并等待全部 `webPumps` 与 `interactions` 物理排空。领域调试接口见[Debug 模式](debug-mode.md)。

统一搜索中的小说结果沿用共享相关度排序，原始和聚合模式均按同一规则。Windows 按稳定卡片身份增量更新，在流式回执导致已有卡片位置改变时对可见容器平滑重排；副标题仅显示作者，为空时隐藏。

## 原生书源与替换管理

书源有启用整源、发现和搜索三个开关。发现要求总开关、发现开关与相应动作；小说搜索和阅读器换源要求总开关、搜索开关与 `search` 动作，候选缓存的消费边界见[共同阅读契约](../common/novel/reading.md)。已停用的书源仍可显式检测。分步诊断验证发现和搜索链取得真实书籍并可读取目录与正文，采用静默 Web 模式，不打开交互弹窗。

`valid` 恢复整源并启用已声明的发现和搜索能力；`explore_error` 恢复整源与搜索、关闭发现；`search_error` 恢复整源与发现、关闭搜索；`invalid` 关闭三个开关。手动开启整源不会同时开启发现或搜索。最近一次检测可查看汇总、检测时间和各步骤；仅诊断变化不产生书源云同步或运行器配置变更。 管理列表支持单源检测和有界批量检测，可在批量菜单取消；书源编辑器也可查看详情及重新检测。

管理与导入行为、当前协议字段和净化表单遵循[共同管理契约](../common/novel/reading.md#书源与替换管理)。原生书源表单仅提供 Legado 和 QYSG；独立 Cat 输入不由该表单转换。净化导入只消费当前 `pattern/isEnabled/order` 等字段，旧别名只作为普通扩展保留，不回填或改变当前规则语义。

`NovelSettingsView` 的书源与替换标签使用 Desktop 的 `ManagementList`（虚拟化 `ListView`），行模板绑定强类型数据，行启用控件使用共享 `MeowFilm.Switch` 样式。设置编辑与网络导入统一经 `DesktopModalHost.ShowSurfaceAsync`／`ShowDialogAsync` 居中挂入应用窗口。统一搜索页的小说结果复用 CatalogCard，展示聚合／来源与最新章节角标，顶部显示来源进度和“原始列表”切换，封面使用同一个全局 `ArtworkService`。书源编辑器使用固定标题／操作区、公共下拉协议选择器和未保存确认；普通导入与规则浮层保留提交、取消及 Escape 语义。文件选择器显式绑定当前 `DesktopWindow.Handle`，剪贴板使用 Windows DataTransfer；这些平台能力不成为来源或配置 owner。二维码图片由 SkiaSharp 解码，再由锁定的 ZXing.Net 0.16.11 本地读取，Apache-2.0 许可随 Windows 清单发布。

## 搜索、书源修订与 Web 待办

小说搜索以小说专属 `search_concurrency` 偏好（默认 64）控制来源请求并发；搜索页离开、关闭换源面板，以及进入阅读器拿到首章正文或命中历史进度时暂停后续派发，已在途短请求照常归并进缓存与会话。再次回页或打开换源复用既有结果并从断点续跑。封面地址携带书源真实 `revision`，历史页在可见时订阅书源变更并按新身份刷新。书源地址互换在同一事务中完成，保留各自安装身份与私有状态；纯调序不推进单源 `revision`。

需要 Web 验证的搜索请求通过不透明 `callId` 关联 SSE 待办。切换搜索或来源后，迟到待办不得呈现在新会话；同一快照中的多个待办按完成顺序继续调度。

## 受控网页与书源登录

自动请求使用隐藏的 `CoreWebView2Controller`，不挂载 `DesktopModalHost`、不抢焦点并允许有界并发；搜索路径禁止交互弹窗，需登录时由书源管理显式打开。Legado 与仅配置 `bookSourceUrl` 的 QYSG 书源均声明 `login` 动作；Cookie 按完整回执与基线做 diff，不按重定向域名误删。

## 云同步出箱节流与书源跟随

`NovelLibraryStore` 在 `novel_progress` 写入同一 SQLite 事务内写入 `sync_outbox_events`：书籍首次产生阅读历史或书架变更写入 `available_at_ms = 0` 立即推送；后续切章与阅读进度按 30 秒固定窗口节流（仅以最新 `state='pending'` 行的 `MIN(prev_available_at_ms, nowMs + 30_000)` 聚合，不推迟已有窗口）。`NovelView` 与 `NovelReaderWindow` 离页、最小化或失活时先等待 `SavePositionCoreAsync` 落盘，再将待推 `novel_book` 行 `available_at_ms` 原地清零并唤醒推送。服务器模式下开启「书源跟随服务器」时，由云同步协调器应用管理员共享的 `novel_sources` 并经 `NovelSourceService` 通知运行器生效。
