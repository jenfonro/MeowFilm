# Windows 影视播放页

`FilmCapability` 的隐藏路由 `film-playback` 承载 `FilmPlaybackPage`。`FilmPlaybackSession` 借用 App 运行器，维护连接、事件、命令与当前原生播放，并持有页面驻留与 `PlaybackMedia`；`FilmPlaybackPage` 持有单作品的浏览状态，消费 `work/sourceMenu/lineMenu/directory/player` 投影。智能选源和地址解析见[共同播放契约](../common/film/playback.md)，搜索交接见[共同搜索契约](../common/film/search.md)，字段见[运行器协议](../runtime/film-playback.md)。

## 原生媒体与合成

`FilmPlayback` 在 `MeowFilm.Media` 内通过 MpvKernel 的 libmpv／D3D11 输出。`FilmPlaybackSession` 持有正式 `FilmVideoSurface` 并经 `AttachTarget` 注入媒体 owner。surface 是含 `SwapChainPanel` 的 WinUI Grid，唯一 `PlayerOverlay` 直接挂为 Content；画面、覆盖控制层与 Shell 在同一 XAML 合成树内布局。

页面加载即挂载稳定 surface，`AspectRatioDecorator` 在测量中确定 16:9 尺寸；Loaded／XamlRoot 可见性、合成缩放、swapchain 绑定与资源退休归媒体 owner。全屏和显式 PiP 将同一 `PlayerFrame`、surface 与控件树移到 `FilmPlayerWindow`，不创建新播放器或重复提交媒体；浮窗关闭归还原树，页面保留同尺寸占位。

进入播放页自动调用 resolve。原生按一次返回包的地址顺序准备，首帧可见后取得 App 输出准入。首帧前仅智能模式且未固定单站点的候选打开失败可自动尝试下一候选；用户指定站点／文件与 retry 不自动换源。首帧后不再自动切换候选：媒体故障先在原候选与精确位置尝试恢复，再以一次同候选地址刷新恢复；无法恢复时停止并显示「影片地址失效」。用户 seek 故障保留 `LastConfirmedPosition` 并报告 seek 错误；本地播放器／渲染／设备故障不触发地址恢复。原生错误使用 `FilmPlayback.LastErrorCode`，目录浏览不清除媒体执行／关闭错误。

无可用视频源或从未匹配到可播候选（`NO_VIDEO_SOURCES`／`NO_MATCH`）仅呈现无片源状态，不设置执行错误、不显示「重连」，也不误报「媒体暂不可用」；当顶层 `sourcesPending` 为真且尚无视频源时，页面、目录与站点选择浮层呈现「正在加载站点源…」加载态而不提前落入终态无源，并在 `noSources` 由真转假后自动清理去重错误与恢复起播。已获得真实片源但打开、取流或解码失败时才报告对应媒体失败并在画面内呈现状态。画面内不提供重连、重新加载或重新取址按钮。同一 resolve 轮次内，SSE 快照与 RPC 失败按错误码双向去重，同一错误只通知一次；全部用户可见错误与来源状态均按 `film.playback.v1` 错误码契约本地化为中文，`CANCELLED`／`MEDIA_CANCELLED` 静默忽略。

替换与停止等待旧原生工作及事件处理排空。准备期间的新暂停意图按当前 donor 状态交接；旧 occurrence 事件不能改变新媒体。Node 不持有 D3D11 renderer、句柄或原生解码器身份，详见[Windows 媒体实现](media-playback.md)。

## 页面保留与读取恢复

`FilmPlaybackSession` 按独立 `NavigationIdentity` 保留页面，Shell 位置为 `film-playback:<NavigationIdentity>`。会话按导航可达性释放最终不可达实例，返回／前进直接选择原页。

页面按来源结果、typed 线路、资料入口与季度持有成功浏览切片、目录控件和滚动位置；切片不保存媒体 stage/current。已加载选择切回恢复原切片，未加载选择同步进入 loading。相同目录由 `FilmEpisodeDirectory.Apply` 复用条目，`HasExecution/SnapshotFor` 单独计算执行资格；迟到回执只归属自己的切片。

`SuspendPresentation` 停止可见页面读取。Shell 通过 `DesktopPresentation.IsHiddenToTray` 明确通知入托盘；该状态不等同于常规离页，不调用 `Catalog.Suspend()`。只有准备中的会话没有实际媒体输出时才退休该会话；已有输出按 occurrence 保留。宿主的 `DesktopPresentation.IsHostVisible` 变为真时调用 `ResumePresentation`，恢复存活会话观察，或以 `restoreOnly:true` 和原 entry 重开。页内模态遮挡不构成入托盘。真正导航离开经 `LeaveNavigationAsync` 退休普通输出，显式 PiP 由媒体 owner 保留。恢复边界见[读取恢复](../runtime/film-playback.md#读取恢复)及[页面生命周期](../common/pages/data-requests.md#展示与执行生命周期)。

关闭询问或取消不退休系统媒体会话。准确入托盘隐藏保留已有实际输出、occurrence 与暂停进度，恢复不重开；准备中无实际输出则取消排空。进程内重置等待排空，托盘退出及真正进程退出调用 `StopForProcessExitAsync` 立即停输出后结束进程，见[App 生命周期](app-runtime.md)。

## 页面布局与目录

`FilmPlaybackView` 由 `FilmHeroPanel` 编排左侧 16:9 画面与右侧 `MetadataPanel`：内容区域达到 840 DIP 时两栏等高并排，右栏随容器宽度在布局上下限内自适应；较窄时上下堆叠，信息卡片不整体包入内层滚动容器，简介展开内容在限定高度内滚动。`MetadataPanel` 是圆角整块信息卡片，满宽 `ArtworkImage` 以 `SmartCrop` 铺满背景并以 `SmoothTransition` 平滑切换（`ShowRetry=False`，无图时不展示重试按钮）；有图时叠放整块纵向渐变遮罩 `MetadataScrim`，结合真实解码宽高比（`AspectRatio < 1.0`）与回退海报判定（`work.backdrop` 为空或与 `work.poster` 相同），竖版海报应用强化下半部遮罩以遮蔽海报底字避免与前景标题叠压，横版剧照保留轻渐变。`MetadataContent` 贴底显示于遮罩之上，无图时信息区透明透出 Shell 共享画布、使用主题文字色并贴顶对齐。内容自上而下为自适应字号的单行标题、收藏图标与短视频开关、单行年份等信息，以及最多三行截断并支持内联「更多／收起」的简介；简介展开时向上推高上方内容与遮罩。信息区不呈现导演或演员，详情投影提供官方 Logo 可用状态。包含官方资料且仍在解析时，先等待最新官方剧照解析完成再平滑淡入；解析完成后依次选择官方背景图、官方海报与入口海报。由搜索聚合或站卡直接进入且已有海报时立即展示入口海报，之后匹配到官方资料再通过淡入淡出平滑切换。页面及无图信息区透明透出 Shell 共享画布，像素区与浮窗保留黑底。

来源、线路、季度、分集区间、点映、原始目录入口与卡片／列表切换使用原生控件。来源菜单用 `FilmSourcePicker`：收起态只显示站源与序号（`TriggerLabel`），展开 WinUI 原生 `Flyout`（`BottomEdgeAlignedLeft`，自带 light-dismiss/Esc）按稳定身份增量展示站点行及其本地化状态副标题（`idle`/`ready` 省略、`loading` 显示「加载中…」、`error` 映射中文错误），底部根据 `sourcesPending` 与 `canLoadMore` 显示「正在加载站点源…」或「加载更多」按钮（`canLoadMore` 由假转真且无站点或位于底部时自动补发一次 `search.more`）。点击 `tmdb`/`douban`/`smart` 时立即收起已展开站点行并等待原子 `browse.source`（不传 `lineId`，`tmdb`/`douban` 仅提交成功后持久化 `metadataViewProvider`）；点击 `site`/`manual` 时先以 `refresh: false` 调用只读 `POST /v1/film/browse.inspect`（45s 超时并支持取消，浮层生命周期内按 `sourceId` 缓存有效可展开结果并在显式刷新、会话切换、项移除或状态转为 `error`/`loading` 与浮层关闭时失效）：单条非 5 盘直连线（`autoSelectLineId != null`）自动提交 `browse.source` 并关窗；多线或 5 大网盘线路仅在当前行下方行内展开圆角胶囊（不提前列盘），再次点击已展开行收起，点击其他项立即收起先前展开行，点击胶囊后等待原子 `browse.source({ sourceId, lineId })` 成功再关窗；失败、空目录（`EMPTY_DIRECTORY`）或未选关闭时取消在途请求并保持原页面目录不变。`LinePicker` 仅在 `lineMenu.visible` 且线路多于一条时显示，经 awaited 原子 `browse.line` 切线且失败不切空；「查看原始列表」为 36×36 文件夹图标按钮，打开 `FilmDirectoryDialogView`（经 `DesktopModalHost`），按结构对比 `(id, path, fileName, title)` 忽略动态 `active` 字段以在切集期间保持打开并刷新当前项。站点栏下方单行横向滚动带 `EpisodeNavScroll` 承载季度切换与 50 集分集区间（缺集跳过空区间，缺首集指向区间内首条实际集数），区间高亮跟随横向/列表滚动的当前视口锚点集数实时联动（同结构快照刷新保留当前视角高亮，点击区间胶囊设置程序化滚动锁定防跳闪并将高亮胶囊滚入可见区）。来源、线路、季度与目录命令仅转发运行器语义，菜单打开只读取快照。

简介默认展示 3 行截断文本，「更多／收起」切换完整正文；推荐和剧照使用各自内容列表。标题、主简介、总量及推荐来自稳定 work.metadata，不从当前文件数推导。资料视图偏好经原生 `FilmPreferences.MetadataViewProvider` 保存，切回已加载切片仍保留控件与滚动位置。相关推荐使用 `Shelf`（最小 190 / 最大 236 DIP、间距 20、封面比例 0.6667），翻页按钮沿用统一圆形样式。

仅当分集和电影候选均为空时，目录区才显示加载、错误或空态提示。已有条目时保留其展示与选择，不因目录附带错误隐藏选集。

分集区外边距为 `0,20,0,10`；横向选集卡片最小卡片宽 204 DIP，封面 16:9（`ImageAspectRatio="1.7778"`）使用输入底色占位，缩略图启用 `SmartCrop` 与 `DisplayIdentity`；无简介折叠不占位。当前集数常驻绿底与白色播放／暂停图标（`CardPlayMark` 绑定 `IsActive`/`IsPlaying`），点击已选中的当前集数切换暂停/继续。列表视图缩略图为 148×83 DIP，`EpisodeList` 关闭容器过渡并用负外边距为悬停放大留出空间。仅在智能来源且目录允许追加时，在「更多」前显示「加载更多」，由点击触发 `episodes.more`，滚动不加载分集；当前集数身份变更时自动滚动定位到对应页与列表项，切源时按稳定槽位原地 `Rebind` 复用条目避免容器重建；智能列表的剧照优先于作品海报及背景候选，候选列表增量变化不重置稳定图片身份，支持无闪烁降级和竖图重点裁切。刷新目录期间同一来源与季度的既有选集及其加载状态保持不变，来源菜单变化只通知相关投影属性。搜索卡片按 selection identity 在原集合中 `Move` 排序并就地更新，主海报稳定时尾部候选扩充不触发海报重载。详情演示快照由会话持有有界 LRU 缓存；重入先投影缓存，等待中间加载快照不覆盖既有展示，稳定快照更新缓存，运行器恢复或会话关闭时清除。电影候选为紧凑 `{画质} - {站源}` 胶囊列表，当前项高亮，无片源时显示「暂无片源」。

## 播放器交互

`FilmPlaybackView` 的浏览层绑定 `FilmPlaybackPage`，画内播放控制层直接绑定其 `FilmPlaybackSession`，读取媒体、轨道、章节与播放状态并提交命令；影视进度与音量使用专属 `SeekBar`。进度条以圆角轨显示已播放段与缓冲范围，已播放轨宽按滑块圆心计算并随 `Value`/`Minimum`/`Maximum`/`TrackHeight`/`ThumbSize` 更新，短剧模式使用较细轨和较小滑块；音量条使用细轨和小滑块。拖动时按预览位置更新时间标签，拖动完成或轨道左键释放时提交当前 occurrence 的 seek，拖动取消、失焦、窗口失活或卸载时取消预览。海报复用 `ArtworkImage`。浏览页不镜像媒体属性或转发播放器命令；`FilmPlaybackSession` 只发布具名媒体属性通知，`SelectPage()` 单独通知 `Playback`/`HasPlayback`。

画内控制层在常规与全屏模式下采用顶部上黑→下透明渐变栏 `TopControlBar`（全屏左侧呈现退出全屏返回键与片名/集数标题，短视频模式隐藏并由短视频顶栏替代）与底部下黑→上透明双胶囊底栏；内嵌画面圆角 12 DIP，全屏／浮窗为零。播放器设置与弹幕设置分别在对应控制栏按钮上方就地锚定弹出，使用纯深黑圆角浮层并避让底栏与全屏顶栏；设置浮层不包含弹幕设置入口，弹幕设置由独立的 `DanmakuSettingsButton` 打开。播放空闲 3000ms 后隐藏，暂停、缓冲、菜单、拖动或控件持有键盘焦点期间保持；鼠标离开、窗口失活或点击画面后重置悬停状态。画面单击立即显示控制栏并在短暂双击判定期后播放／暂停，双击全屏；空格控制播放，左右键跳转 5 秒，控件自己的键盘输入优先。主窗和独立全屏／PiP 窗均接入键盘快捷键，独立窗按 Escape 退出；输入框获焦时不接管播放快捷键，模态打开时 Escape 先交给模态处理，空格及左右键不穿透到播放器。没有实际媒体输出时画面单击或空格只唤醒控制栏，不发送暂停命令。

进度拖动或键盘调整只预览，拖动完成或轨道左键释放提交，拖动取消或失焦取消；旧 occurrence 不跳转新媒体。右侧显示网盘、画质、换源、错源、PiP、设置与全屏；非网盘直连来源隐藏网盘按钮。画质按真实分辨率分为 8K、4K、2K、1080P、720P 等级，4K 可结合 HDR 与帧率标注；切换未命中时以非阻塞通知提示，保留在播画面。网盘菜单使用移动、天翼、夸克、UC、百度简称，空间不足依次隐藏前五项。设置卡片提供七档倍速、默认倍速、比例、信息面板及内核实际报告的视频／音频／字幕轨和章节。外部进入播放时读取默认倍速；换集、换源、切换画质或显示模式沿用当前倍速。只有会话缺失 `SESSION_NOT_FOUND` 才以最近快照回灌；资源缺失与过期 occurrence 不按丢会话处理。

音量前的「弹」按钮控制持久化开关。弹幕独立于起播异步请求，响应同时核对 sessionId 与 occurrenceId。覆盖层复用固定与滚动轨道，随媒体位置、暂停、倍速和定位同步；两秒内同文同色同模式合并，重复计数可单独隐藏，支持屏蔽固定、滚动、彩色和高级弹幕。

右键画面使用紧凑深色菜单，提供统计信息开关、只读引擎版本与关闭项。统计信息以双栏 HUD 展示实时版本、播放 URL、音量、时间、时长、分辨率及名称、站源、网盘、路径与文件；URL 仅在内存中供界面显示，值可选择并截断显示。详情随当前播放项刷新，仅在用户点击关闭钮、取消勾选或真正离页时收起，不随控制栏自动隐藏、菜单开关或画面点击消失；点击详情不会暂停画面或切换全屏。浮层与播放器随同一控件树进入全屏和 PiP，独立窗有自己的模态宿主，片源屏蔽确认始终在当前播放器窗口内呈现。

PiP 在切集、换源与新媒体发布期间保留窗口；只有不再拥有原生媒体且没有在途播放过渡时才按空闲状态关闭。上一集、下一集按当前快照的方向资格启用。已有输出的换源在画面底部显示状态胶囊：匹配中可取消并保持原源，失败显示 3 秒信息，成功显示 5 秒可撤回操作；撤回由运行器恢复前一候选与精确位置，不将新候选加入跳过列表。

画内暂停／恢复只控制实际媒体；`media.retry` 转换为 `play.resolve {action:'retry'}`。错源确认绑定 occurrence，屏蔽成功后停止当前输出再请求换源，耗尽保持停止。状态、缓冲与进度来自内核，画内中央在缓冲时显示白色旋转环，暂停时显示播放按钮；阶段文案（`加载片源…` → `匹配片源…` → `正在获取播放地址…` → `缓冲中…`），不显示离散阶段进度条。`playing` 阶段无输出时按是否仍在过渡、快照错误或列表错误呈现“准备播放…／播放失败／待播放”，有输出时呈现“播放中／已暂停／缓冲中…”。切集、切条目、上下集与自动下一集走 `immediateSwitch`：立即取消旧发布、不继承旧暂停态、经原生过渡停旧输出并同步清空画面，旧结果不叠加到新目标；`CANCELLED`／`MEDIA_CANCELLED` 静默过滤，不作为错误呈现。

## 短视频模式

电影与剧集播放页的「短视频」模式将同一个 `PlayerFrame` 从 `PlayerSlot` 移至全黑满视口舞台，隐藏滚动页面并保存进入前的纵向位置；退出时先关闭播放器菜单，再将播放器归还原槽位、恢复滚动页面与位置。独立全屏与 PiP 窗口使用相同的播放器树，关闭窗口时根据当前短视频状态归还至舞台或原槽位。短视频模式不改变播放器输出的等比承载方式。

短视频画面提供顶部渐变遮罩、返回按钮与 `{片名}·{集数}` 标题，中央复用 62 DIP 半透明播放按钮和缓冲环；底部渐变遮罩展示实时／拖动预览时间、进度条、全屏按钮和独立倍速菜单。倍速菜单包含 `0.75×`、`1×`、`1.25×`、`1.5×`、`2×`、`2.5×` 与 `3×`，短视频切集和退出时保留当前倍速。桌面交互不使用触屏滑动切集：纵向滚轮每累计 120 单位向下切下一集、向上切上一集，横向滚轮忽略；`Down`／`PageDown` 与 `Up`／`PageUp` 分别切换下一集与上一集。解析进行中忽略继续切集，首末集边界只提示并保持当前播放，不停止媒体；自然播放结束时末集平稳停驻。Escape 按菜单、独立全屏、短视频模式的顺序关闭。

Debug CLI 支持 `playback shortvideo [true|false]`、`playback panel rate`，播放器状态快照的 `shortVideo` 字段反映当前模式。

播放器的倍速和设置面板保持中央播放／暂停控件可见，设置卡片使用纯深黑底与中性灰选中态；设置与弹幕设置均在对应控制栏按钮上方就地锚定弹出，不使用整侧抽屉。弹幕设置按开启、显示区域、不透明度、字号及弹幕类型屏蔽排列；Windows 提供固定、滚动、彩色、高级和计数五类屏蔽，不提供人物防挡设置。弹幕渲染区域按短视频、全屏和内嵌布局避开顶部与底部控件。

头图信息区始终底部对齐；存在作品艺术字 Logo 时按比例显示并保留片名文本降级。收藏按钮在头图上使用半透明圆形底和细描边。单行元信息固定占一行，简介折叠态固定为三行高度，「更多／收起」链接随主题和头图切换语义蓝；选集加载槽最小高度为 196 DIP。

## 收藏与数据

原生 `FilmLibrary/FilmFavoritesStore` 在 `film.playback.library` revision 事务内写共享 `film_favorites` typed 行，稳定主键为 `target_id = work:<sessionKey>`，保存 keyword、展示字段和可选上游引用。心形 `FavoriteButton` 的状态与无障碍名称同步，失败经统一通知呈现。收藏身份不随浏览资料或播放文件变化，持久边界见[共享 SQLite 契约](../common/settings-storage.md)。

播放器会话错误已显示在播放器画布时不再重复派发操作失败通知；非致命的用户 seek 失败仍由统一通知呈现。播放按钮在原生输出存在或当前页面可播放且播放器不忙时可用。

## 历史卡片标签

影视历史目录只使用运行器 `history.get` 的卡片投影：有效 TMDB 绑定时隐藏片名下方标签；无 TMDB 绑定时显示历史实际命中的视频站点名称。网盘提供方、线路名、文件名和“聚合”不作为站点标签，缺少站点名时不显示标签；`CORRUPT_STORAGE` 直接进入历史页面错误状态。

### 历史分页与损坏记录

Windows 历史页的分页唯一调用是 `history.get`；当页任一历史卡片无法消费时整页显示 `CORRUPT_STORAGE`／“历史记录损坏”，不提交部分卡片或新游标，页面保留上次成功集合。`library.remove` 的历史清除使用 `{removed:true}` 回执，不为确认事务再次读取历史。

## 短视频播放管线

播放处于 preparing 状态时，暂停意图立即更新 `DesiredPlaying=false` 并在首帧提交后保持暂停；继续播放设置 `DesiredPlaying=true`，不被准备阶段的旧快照覆盖。短视频纵向手势切集使用 `prev`／`cur`／`next` 三槽预缓冲环，切换只重绑槽位并复用跨集管线。Season 选择器的 `CommonStates` 为单选状态，切集不复制播放器 owner。

播放控制在已有媒体输出时直接将暂停态下发至 libmpv；播放尚未产生输出且不在转换期时，播放意图触发正常起播。自然完播上报 `play.progress` 的 `ended:true`，末集没有下一集时停驻。播放候选逐条解析 `header`／`headers`，本地逐候选 CENC 地址必须匹配 `/cenc/<ownerId>/<resourceId>/(manifest.mpd|stream.mp4)`。预缓冲任务由自身释放 `CancellationTokenSource`，环清理只撤销并等待任务结束。

## 视频磁盘缓存与路由

影视能力在 `<dataRoot>/resources-v1/film-video/` 持有分块视频缓存及 LRU 元数据，按滑窗预读复用同文件的跨路由数据；路由回执写入 `film_play_routes` 并在重启后按来源与账号 revision 恢复。明确 HTTP(S) 直链不进入 Node 回环代理，`MeowFilm.Media` 仅接收中性的 URL 与 headers。

选集导航区仅在存在多季时显示可交互季切换；唯一非首季显示静态不可交互的「第X季」标签，唯一第 1 季或无季号不显示季标签。

## 播放信息与进度

播放器顶栏季集标签锚定当前目标播放意图，不随匹配中的候选站源变化；短视频标题显示作品名与集数，不显示季度。带有有效观看历史的播放在原生输出就绪前以历史位置呈现进度条与时间，seek 仍由原生就绪状态决定；只有实际进度落位或用户成功 seek 后才上报播放进度，未确认前离开不会以零进度覆盖历史。统计信息面板展示当前媒体真实远端视频地址（缓存回环传输仍保留为内部传输地址），地址文本可选择，长地址默认两行截断并可展开；面板内容可滚动，不展示请求 Headers。

缓存先行起播时，影视回环代理在 `pending-upstream`／`standby` 状态下可先由本地缓存响应；远端取链完成后激活上游。替换媒体实例期间，`MpvD3D11Renderer.DetachTarget()` 与 `FilmPlayback` 保留现有画面，等待新实例首帧就绪后再原子切换渲染目标，避免提前清屏。
