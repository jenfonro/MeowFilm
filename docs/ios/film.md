# iOS 影视

`MeowFilmFeature` 持有影视目录模型、豆瓣首页适配、搜索、原生收藏、播放快照模型和 UIKit 页面。App 在 `MeowfilmAssembly.filmSources` 装配首页数据源，并通过 `FilmPlaybackTransport` 借用唯一 RuntimeSession 的 film 业务；智能播放会话、业务缓存与新增播放资料由 Node 持有，具体见[影视播放契约](../runtime/film-playback.md)。原生媒体复用共享 `MeowPlayback`／`KSPlayer`（或可选 `MeowAetherKernel`），不依赖音乐业务模块。页面请求遵守[共同契约](../common/pages/data-requests.md)。规则、猫源和视频源设置见[影视设置](film-settings.md)；管理清单已接入影视搜索，侧边栏中的视频源行仅用于列表展示，尚不作为源内容首页或独立搜索入口。

## 首页和数据源

底部“影视”进入保留的首页，使用所属主页面的 App 页头；四个主页面各自保留独立页头。影视页头保留左侧菜单，剩余标题区域为搜索胶囊；菜单打开影视侧边栏，搜索胶囊复用 App 的统一搜索路由，默认选择影视目标，返回恢复原影视首页及滚动位置。当前影视首页数据源仅有豆瓣；侧边栏“首页”返回影视首页，底部“首页”仍进入音乐推荐页。搜索复用现有页面的影视分类，不另建专用搜索页；视频源内容首页尚未接入。

侧边栏主菜单首先为“首页”，其后为视频源列表，不提供元数据来源快捷切换。视频列表观察 App 持有的 `FilmSettingsModel` 快照，使用 `FilmSourceSnapshot.homeVideos` 保留目录顺序及 `FilmSourceKey` 精确身份，仅筛选启用且首页可见的项，不按检测结果过滤。源行是只读展示，不发起源内容请求、自动检测或管理详情导航；首页数据切源尚未接入。菜单样式与底部固定设置沿用[App 外壳](architecture.md#ui-所有权)。

`FilmSourceDescriptor.id` 标识来源；`FilmItem`／`FilmItemIdentity` 携带 Node 投影的轻量 `FilmEntry`（`targetID = "work:<sessionKey>"`），相等／散列优先使用非空 `targetID` 的精确 UTF-8，缺少业务身份时仅按来源／影片／类型区分显示项。共同身份语义见[稳定作品身份](../common/film/search.md#稳定作品身份与轻量卡片引用)。来源自行返回栏目与影片，页面不按豆瓣分类解释其他来源。豆瓣读取与 Windows 一致的四个栏目：热门电影、热门剧集、新番放送、热门综艺，每栏请求 12 个摘要，不预取详情或播放地址。`DoubanFilmSource` 按实际影片 id／title 及有效 `entry` 隔离不可消费行，保留健康兄弟，从返回条目读取类型，不按栏目造业务目标；真实空数组成功，非空但全部不可消费的栏目失败，刷新失败保留已完成内容。图片地址沿用豆瓣图片代理归一化。

`FilmHomeModel` 持有所选来源、请求及本页面内按来源区分的快照。重复进入不重复读取；切源立即撤销旧 UI 发布权并停止旧来源的新请求，已在途读取自然完成并按原身份缓存，恢复对应快照或发起首次读取。旧成功或错误不能覆盖新来源。失败在统一错误浮层中提供“重试”，浮层退出后显式重新读取；“确定”仅关闭通知，不发起请求，之后仍可下拉刷新。页面正文只保留加载、失败或空集合状态，不放重试控件。页面从导航生命周期释放时停止新调度并关闭 SSE／媒体长连接。覆盖详情或切换主页面保留首页及滚动位置。

豆瓣 API 与影视图片使用独立匿名 `URLSession`，不使用音乐账号、Cookie 或系统凭据。API 等待后续数据的空闲超时为 15 秒，图片为 30 秒；两类请求的完整资源加载时限均为 30 秒。响应分块读取至完成，不设总字节配额；图片缓存准入与 ImageIO 缩略预算由各自消费者保留。HTTP(S) 重定向继续使用对应的匿名请求，不按域名、Origin、回环或端口阻断；图片地址保留原协议与端口，既有豆瓣图片 CDN 映射除外。真实空结果、网络错误与加载状态分别处理。

## 详情和收藏

详情以显式传入的 `FilmDetail`（携带轻量 `FilmEntry`，统一持久身份 `targetId = "work:<sessionKey>"`）为初始展示，无 TMDB／豆瓣元数据时保底展示入口标题、操作栏与选集区，演职员与相似推荐为空时连同区块标题干净收起；带 `FilmPlaybackModel` 的播放实现投影 Node 会话的规范化 `work`、`sourceMenu`、`lineMenu`、`directory`、`player`、`noSources` 快照。当可用视频源与人工匹配源均为 0 时（`noSources: true`），来源控件与播放提示统一显示 `暂无可用视频源`，不弹报错浮层；无 TMDB／豆瓣且有效剧集站点 `>= 2` 时支持选择首位的 `智能列表` 并在选集区触发 `episodes.more`（「加载更多」）。选集、候选与原始目录文件统一提交 `select.item {itemId}`；仅豆瓣资料且无 TMDB 时默认选中首个视频源，不提供智能列表；来源菜单可选择站点、满足条件时的智能列表或 `meta:<provider/id>` 资料入口，线路与季度切换分别提交 `browse.line` 和 `browse.season`，不另发送 `browse.metadata`。影片收藏由 `FilmLibrary` 经 `FilmFavoriteRepository` 读写永久库共享表 `film_favorites`（`film.library` revision，以 `target_id` 保存 `work:<sessionKey>`，记录 `keyword`、展示字段及可选 `tmdb_*`／`douban_*`／`site_*` 列）。

`FilmPlaybackModel` 将高频播放态（`FilmMediaStateStore`）与低频目录／元数据／选集浏览态（`FilmPresentationStateStore`）物理隔离：全屏播放器消费媒体态，详情页与目录页只订阅浏览态，视频播放进度不再唤醒后台详情页重绘或调用 `applyTheme()`。详情页选集列表、演职员表与相似推荐均由虚拟化 `UICollectionView`（`FilmEpisodeCollectionView`、`FilmCastRailView`、`FilmRelatedRailView`，位于 `FilmDetailVirtualLists.swift`）+ Diffable 数据源承载，支持复用与按目录保留滚动位置。

来源菜单消费 `sourceMenu`，线路、季度、选集分别来自 `lineMenu` 与 `directory`，播放器状态来自 `player`。初始未知／在途时禁用未取得的线路菜单并显示“加载中...”，成功没有可执行视频时显示“无可用视频源”，首次读取失败显示单一“加载失败”状态，错误原因及重试进入统一浮层，不展示未解析分享为假文件。菜单保留同名不同详情项。切换未加载目录先同步发布 loading，目录区域与选集互斥；成功切片按来源、typed 线路、资料身份、季度保留，已加载 A/B 切回不发浏览 RPC。UIKit 按业务身份复用按钮，按目录保留卡片滚动位置及卡片／列表选择。目录缓存只保存展示资料，不保存当前媒体 occurrence、播放 stage 或业务有效期；迟到结果只能更新对应切片。显式刷新保留成功切片、控件与位置，等待新成功结果替换；刷新失败保留成功展示并报告错误，首次失败不伪造成功。只有运行器确认的来源失效撤销该来源切片，关闭执行或恢复连接不销毁页面展示。

作品资料通过 `sourceMenu` 中已证明关联的 TMDB／豆瓣入口展示；具体季度和单集消费所选资料 `directory` 的真实条目。站点线路从 `lineMenu` 取得，成功目录按业务身份增量复用；目录错误保留在对应资料或线路选择中，不将无效条目显示成文件。主作品 `work` 与原始站点目录分开，浏览资料不更换收藏身份，也不更改正在播放的 occurrence。

主标题、简介、总季／集数及海报、背景、logo、评分、日期、演员与相关作品全部消费运行器独立的 `work` 投影；其 `metadata` 为完整作品资料，不从站点详情补字段。主资料固定 TMDB 优先、无 TMDB 使用可靠豆瓣；TMDB 空简介的可靠豆瓣填缺由运行器完成。总量缺失保持未知，不从当前文件数推断。`FilmDetail` 保持稳定业务目标，资料 provider 不能更换收藏对象。顶部仅在作品投影实际变化时更新同一套元素，季度目录从当前所选的资料 `directory` 读取。

资料视图偏好保存于原生 `film.preferences.metadataViewProvider`，默认 `tmdb`，仅手选资料视图才写入；只有一种可靠资料时双向临时回退到该 provider，不改偏好。`sourceMenu` 中的 TMDB／豆瓣 `meta:<provider/id>` 项由 `browse.source` 选择；资料切回命中成功切片时仍保存用户偏好，但零浏览 RPC。设置表单的旧草稿不能覆盖独立保存的资料偏好。成功目录的精确选择只看自身读取状态和连接准入，不受当前媒体状态阻挡。详情总播放、元数据集数、候选及原始目录文件统一发送 `play.resolve`，目录选项以 `select.item {itemId}` 提交，客户端不另行拼装 `playbackTarget` 或 `metadataSourceId`。原始目录固定保留自己的来源、线路与季度选择，另一页面浏览不改变其文件定位。

浏览命令（包括季度、资料入口和显式刷新）只携带该 `browse.*` 动作实际需要的 source、line 或 season 信息，使页面能够读取指定目录；缓存命中不发送命令。浏览更新不改变当前 occurrence 或暂停中的媒体。独立播放器有真实输出时 `pauseOrResume()` 只控制当前原生媒体；无输出时仅在实际播放 owner 可执行时发送 `play`，不使用本地浏览目录作为播放目标。媒体准备的内容类型读取主作品 `work`／实际 target，保留同一电影换源时的位置与现行准确剧集定位。

`MeowfilmAssembly.makeFilmPlayback` 直接消费条目携带的非空 `FilmEntry`（`targetId = "work:<sessionKey>"`）或搜索上下文的 `FilmPlaybackRequest`（`entry` 与可选活跃 `searchReference`）；缺少有效 `targetId` 明确失败，不按旧条目 provider／ID 补造目标。运行器内部按 `entry` 建立或复用关键字固定会话，活跃 `searchReference` 仅用于同步同词搜索游标、已匹配成员及跨词附加展示项。

`FilmPlaybackModel`／`FilmPlaybackMedia` 将 Node `play.resolve` 返回的 `occurrenceId`、`candidateId` 和标准 `play` 包交给共享 `MeowPlayback`（`VideoPlaybackCoordinator`）的两阶段 prepare／commit；客户端按地址顺序消费字符串、`[label,url,...]`、`name`／`url` 或 `name`／`playUrl` 地址描述及标签到 URL 映射，并将 `header` 与 `headers` 经 `PlaybackHTTPHeaderPolicy` 归一化合并后直接交给原生内核请求。播放状态来自实际内核输出，不用本地计时模拟。`MeowPlayback` 内部仍用 `PlayAttempt` 与 `PlaybackVideoMediaLease` 管理原生引擎、轨道和关闭；这些是播放器内部身份，不是 Node `film.play.*` 请求或媒体资源回执。默认主核 `KSPlayer`（`KSPlayerVideoSession`）基于锁定 Core-only `KSPlayer` + 静态 FFmpeg 8.1.2（含 `libavfilter`）与内置原生 `AssParse`+`PGS` 字幕容器，可选 `MeowAetherKernel` 保留相同的 prepare、实际首帧、命令及关闭协议，具体选择与回退见下文。核心关闭等待真实输入、解码、轨道、音频与渲染工作退出。直连输入的 HTTP headers／Cookie 通过每实例内核选项注入；首帧提交后流式 Seek 失败或取消锁定 `confirmedPosition` 并单次报错，不触发 `smart` 换源。Node 拥有作品会话、取址与当前 occurrence，不持有平台媒体字节资源授权，见[共同原生播放契约](../common/film/playback.md)。影片收藏由稳定 `FilmLibrary` 经 `FilmFavoriteRepository`（`film.library` revision）持久化于共享表 `film_favorites`；重复主键或非法列值按存储损坏拒绝并保留原库行，它与 Node 持有的历史／人工匹配／屏蔽／偏好库及音乐曲库各自独立。

视频定位能力由对应 session 经 `PlaybackVideoDecoding → VideoPlaybackCoordinator` 透传：`KSPlayer` 准备后的有限 HLS／DASH 时间线使用实际探测到的 demuxer 时间定位能力，不要求主清单支持 HTTP Range；普通 progressive 输入使用核心的字节定位能力。Aether 使用真实引擎的 `canSeek`，候选回退后改为透传实际 `KSPlayer` 主核能力。未准备、失败或已撤销的 session 不接受 seek，已知时长不等于可定位。不按 URL 后缀或调用方 format hint 推断能力，也不新增 live／DVR 时间线支持。

媒体准备或播放失败由 iOS 原生 owner 按实际错误更新页面状态，不发送 `media.failed` 或 `media.started` 回执。同一 `play` 包内的多个地址按顺序交给原生媒体 owner 尝试；包内地址均失败后，仅 `smart` 模式使用当前 occurrence 对应的 `candidateId` 发起新的智能 `play.resolve`，`direct` 模式保留错误供用户重试。底层过程中间错误不伪装为 Node 的媒体反馈。客户端仍以内部 `PlayAttempt` 管理引擎命令和取消，但跨端业务协议以 Node 的 `occurrenceId`／`candidateId` 为准。

iOS 以与 Windows 相同的 session 协议打开会话；`iosAutoPrepare` 由客户端本地读取并决定是否自动发起 `play.resolve`。开启时，打开后处于 idle 且没有当前播放项的会话发起 `film.play.resolve`，并以 `paused: true` 准备，不自动开始播放；已有展示的重开不触发自动准备。
已有展示的重开由 `FilmPlaybackRequest.restoreOnly` 避免自动准备；目录展示在客户端页面保留切片中维持，运行器按当下来源与资料重新装配 `sourceMenu`、`lineMenu` 和 `directory`。同一执行 snapshot 仍有效时 `open()` 只恢复观察，不再额外创建业务会话。

地址重试控件消费 snapshot 的 `player.canRetry`，触发原生 `media.retry` 操作后，客户端发送 `play.resolve {action:'retry'}` 恢复当前失败候选并刷新短效地址；不发送旧 `retryMediaAttemptId`。运行器 `error`／`errorStage` 表达初始化失败时不启动媒体；资料刷新失败沿 `browse.refresh` 保留错误状态，不以媒体地址重试代替。
收到 `prepareOnly` 也不启动原生媒体或写入观看事实，进入详情不自动实播或呈现全屏播放器。

`FilmPlaybackModel.snapshot` 持有实时执行数据，`presentation` 独立保留已加载展示；
`FilmDetailViewController`／原始目录读取后者；原生已提交输出的暂停、缓冲、播放、结束和失败优先读取实际 owner，下一候选准备及目录读取不覆盖它。无输出时才使用实时执行阶段；没有活动输出或可执行意图时禁用播放及媒体操作。
`close/resetSession` 不清展示，读取恢复完成前保留已成功内容；成功目录切片与当前展示选择独立于执行会话。详情轨道按相同业务身份和条目内容复用视图，
不以新 session 或来源 generation 清空选集。页面可见性通过 `presentationOwners` 登记，
隐藏不直接关闭；真正 inactive 仍收口执行／媒体，不把保留展示当作媒体保活。
共同保留和导航边界见[页面生命周期](../common/pages/data-requests.md#展示与执行生命周期)。

App 的 RuntimeSession 就绪回调由 `MeowfilmAssembly` 转给影视搜索、当前详情模型及仍持有媒体资源的模型；
`runtimeDidBecomeAvailable()` 只为可见展示在旧 executor／原生媒体排空后
`renew` transport 并用 `restoreOnly` 重开。Transport 在释放／关闭回执结算前仍固定旧 client，
不把旧回执发给新 epoch；隐藏页再次激活才按需绑定。

详情模型 `MeowfilmAssembly.filmPlayback` 与实际媒体模型 `filmMediaPlayback` 分开。每个模型使用绑定自身的媒体适配 Session，正式资源记录保留其模型；创建／激活 B 详情不覆盖 A 的媒体记录，A 的真实 PiP 可保留。系统上下集路由到准确 current 的模型，PiP 恢复通过媒体 session 定位 A 的独立播放器，而不是当前正在浏览的 B。新正式媒体提交才交接 owner，原媒体资源排空后释放记录；后台、关闭及运行器生命周期同时覆盖详情和仍活跃的媒体模型。详情页不新增内嵌播放器。

iOS 影视只使用共享原生媒体 owner，不提供外部播放器入口、URL 模板或应用启动注入。进入后台或离开播放器时，仅真实 PiP／系统 owner 可在 `session.release {keepMedia:true}` 后继续保留当前原生媒体；该选项保留业务会话，不管理原生媒体资源。普通关闭先停止并等待原生输出、输入及解码工作排空，再结束业务会话。页面重开沿用既有会话恢复与显式播放流程。

片源屏蔽通过当前 `occurrenceId` 请求运行器阻止对应来源／线路，回执为 `{blocked:true,snapshot}`；随后先停止并排空当前原生输出，再以当前 `candidateId` 发起智能换源 resolve。没有备选候选或换源失败时不会继续播放已屏蔽片源；可用候选成功准备后再开始输出，并保留屏蔽前的暂停意图。

运行器不可逆退出时，Node 业务会话的 release 回执可能无法取得，`isReleased` 与释放错误如实保留。`canLeave` 另外要求本次关闭流程完成、该会话的解码／输出／I/O 已实际排空，才允许退出失效页面；普通 RPC 或 SSE 断连不能绕过这一门槛。

搜索交接规则只见[共同契约](../common/film/search.md)；本端装配与验证边界见[影视搜索](film-search.md)。本节描述当前 iOS 消费者实现，恢复晚到更新的公共限制见[读取恢复](../runtime/film-playback.md#读取恢复)；静态边界校验、原生编译与 `--debug` 实跑验证需分别取得证据，不能把接线完成视为整端验收。

搜索与播放快照仅以 `sequence` 排序，搜索交接携带准确 `selectionId`。播放模型按活跃 `sessionId`／`occurrenceId` 与独立展示切片发布状态，高频媒体进度不刷新无关目录。影视与网盘共用 `@meowfilm/film-rules/quality` 的画质归一化，`2k` 显示 `2K`，位于 `4k` 与 `1080p` 之间。

## 内核选择与候选回退

先由 Node 返回 occurrence、候选身份和标准播放包，再由原生播放器选择地址内的媒体输入并按设置使用内核；不让用户退出播放页或重新匹配取址。首选 `KSPlayer`（`ksplayer`）／AetherEngine（`aether`）的选择、生效时机与倍率校正见[播放器设置](film-settings.md#播放器设置)。`PlaybackVideoEvent` 携带实际 `engine`、`chapters`、`tracks`、缓冲、分辨率与诊断遥测，`FilmPlaybackMedia` 投影为 `FilmMediaState`，播放页与 `--debug` 据此反映真实运行态。

`makePlaybackVideoDecoder(engine:)` 直接返回对应主核（`VideoSession`）或可选核（`AetherVideoSession`），不再使用多层包装视图壳。未提交阶段的 `.unsupportedFormat` 一次 Aether → 原生内核回退由 `PlaybackVideoLease.play(...)` 显式编排：覆盖 prepare、提交位置对齐或首帧渲染阶段；先记录 `film-playback` 的 `decoder.fallback` 结构化日志，撤出旧视图并等待 Aether 本地排空（`closeLocal()`），再为同一业务 occurrence 创建原生主核，按最新 donor 位置重新对齐、渲染首帧与提交。回退只发生在原生播放器内部，不触发第二次 `play.resolve`，也不产生 Node 侧的 `media.failed`／`media.started`／release 回执。

网络／输入失败、超时、普通输出失败、seek 失败及取消不作为能力回退理由；原生主核失败也不再回退。首帧及最终准入检查成功并提交后，不再换核。取消期间不创建替代，旧输出的排空仍属于原候选释放路径；这些语义须在 `--debug` 实跑中确认，不能只凭状态标记证明。

Aether 7.68.0 的 DASH 路径仅覆盖未加密 static、单 Period、SegmentBase／sidx 的有限结构，不提供 SegmentTemplate、SegmentList 或加密 DASH 能力；本地 wrapper 对非空 ClearKey 明确返回不支持。运行器按[共同播放契约](../common/film/playback.md)为支持的 HLS 与 ClearKey CENC 提供清洗入口，不转码或扩展播放器自身的清单结构支持。`FilmPlayPayload` 只接受 ClearKey `type` 或 `keySystem`，并在 `clearKeys` 字典、`keys` JWK 数组、`key` 字符串（JWK Set JSON 或逗号分隔 `kid:key`）三种密钥载体中恰好选择一种；显式 null 不算载体，空值、格式错误或重复 `kid` 以 `MEDIA_INPUT_INVALID` 拒绝，其他非空 DRM 以 `MEDIA_DRM_UNSUPPORTED` 拒绝。运行器本地 `/cenc/<token>/stream.mp4`／`manifest.mpd` 候选已输出明文，因此不向内核传入解密参数，原始候选仍保留 ClearKey 供支持的内核使用。上游有限 typed 能力错误经宿主补丁分类，是否在实际清单／错误包装路径到达 `.unsupportedFormat` 仍须实测，不承诺任意失败都自动回退。

Node 仅返回标准播放包，不保留或提供原生媒体 receipt。可信原生直连输入的请求头通过原生主核逐实例 `AVDictionary` 传入并在 open 后即时擦除，在 Aether 使用本次 `LoadOptions.httpHeaders` 并关闭 `nativeRemoteHLS`，避免绕回 `AVPlayer` 共享 `HTTPCookieStorage.shared`。短期清洗 URL 与来源账号撤权由 [Node 媒体流](../runtime/film-playback.md#停止撤权与本地流)管理。

Aether 候选配置 autoplay=false、静音、关闭上游系统 owner 并设 15s prepare 截止；原生路径读取 `AVPlayerLayer.displayedPixelBuffer()`，软件路径读取 `sampleBufferRenderer.displayedPixelBuffer()` 作为首帧检查，不把 ready 当作首帧。15秒等待截止归类超时，不触发能力回退。关闭先取消准备／seek／渲染／进度任务，再等待有界 `stopAndDrain()`；依赖隔离及宿主补丁见[Aether 构建边界](../../native/AetherKernel/README.md)。Apple 编译、首帧／seek／排空及回退须分别核对真实结果；HDR／Dolby Vision 标签和配置不证明显示效果或 profile7／FEL 支持。

## 真实章节与跳过

原生主核和 Aether 均将容器真实章节映射为零基时间轴上的 `PlaybackVideoChapter(title,start,end)`；不按影片名、固定秒数或无标记音视频猜测片头片尾。`FilmPlaybackChapterModel` 通过当前 `sessionId`／`occurrenceId` 的 `play.chapters` 请求 Node 识别明确完整标签，输入范围和响应语义见[运行器章节识别契约](../runtime/film-playback.md)。

「自动识别片头片尾」默认开启，但识别本身不自动 seek。播放位置落入有效识别区间时提供「跳过片头」或「跳过片尾」，用户操作经当前原生媒体 seek 到区间终点，不伪造 ended。关闭开关、更换 occurrence、取消或关闭使旧识别结果失效；无真实标记不展示跳过。实际章节读取、识别接线与 seek 完成须分别验证。

## 布局和交互

首页竖海报为 2:3，一屏三张完整卡片及第四张边缘；宽度按当前安全区视口计算。卡片只显示海报与标题，不显示评分（评分在详情元信息中）。卡片使用 `pic.normal`；同一条目规范化后的 `pic.large` 作为 `FilmItem.largePosterURL`，供详情顶部大图使用。详情按详情背景图、`largePosterURL`、卡片海报的顺序读取，大图失败时回退到下一项。顶部大海报放在固定裁剪的图片框中，透明度渐变遮罩挂在图片框上，在其下缘衔接页面背景；标题、元信息与播放、收藏位于图片框下方，不叠在海报或渐变上。海报静止时略微放大，上滑时图片框与正文同速上移，框内图片随标题接近页头缩回原尺寸，始终铺满图片框，两侧不露空白，渐变固定在图片框下缘。页头背景在海报位于其下方时保持透明，标题接近页头下缘时淡入，到达时不透明并显示片名，因此滑动时页头下缘不出现色带；下拉回弹时图片框保持在顶部。海报可见且页头未过半显现时，状态栏和返回键为浅色，并配随页头显现淡出的顶部暗色渐变；之后或没有海报时恢复页面默认样式。减少动态效果时取消缩放。

音乐与影视共用 `MeowUI.PressFeedback`：触摸时立即缩小和降低透明度，释放、滚动取消、离屏及复用恢复。单元格通过 `layoutAtRest` 在静止几何下完成系统布局，按压缩放不改变内容尺寸，标题不会重新折行。共享 `ArtworkImages` 与 `ArtworkView` 负责缓存、后台解码与复用，同一缓存内相同 URL 的并发读取和解码合并；图片首次可见时请求一次，同页滚回直接复用，滚出、离页或换图不取消已在途短请求，页面隐藏停止新请求，owner 关闭等待实际资源排空；音乐、影视分别注入自己的数据读取规则和独立缓存。音乐保留显式重试和可见新挂载时的可恢复错误重试，非法地址、坏图及资源超限不重发同URL；影视不增加自动挂载重试。

## 分类浏览

首页支持分类浏览的数据源将栏目标题与紧随其后的 SF Symbol `chevron.forward` 合为一个无边框按钮，点击整块标题入口通过 `FilmCategorySource` 与 `FilmCategoryModel` 打开对应 UIKit 页面，不再显示独立“查看更多”。按钮保留 `film.home.more.<section>` 标识、“查看更多栏目名”无障碍名称和标题语义，点击区域沿用 44pt 页头高度；不支持分类的数据源只显示静态栏目标题。首页刷新继续使用原生下拉刷新及既有加载状态，不增加栏目级请求。卡片进入既有详情导航。豆瓣电影、剧集、动漫、综艺使用原有 `recent_hot` 数据来源，动漫保持 `tv_animation`，不接入服务端番剧日历。

分类页安全区内每行三张 2:3 海报卡片，沿用首页图片与按压反馈。筛选名称固定在左侧，每个维度一行，右侧使用共享 `MeowUI.FilterTagsView` 胶囊：单行横滑，溢出才显示箭头，展开后换行并撑开布局，选中后收起该行。音乐通过自己的业务类型适配器使用同一控件，原有标识和行为保持不变。

电影组合“分类＋地区”；剧集在“剧集”分类下支持地区，选择动漫或纪录片时隐藏地区（上游的 `type` 无法同时表达这两种类型与地区）。切回剧集保留先前地区选择。综艺支持国内／国外；动漫固定为现有豆瓣动漫来源，不展示无效筛选。

分类每次请求 24 条，成功页按响应原始条数推进偏移，短页结束；混合页的坏行及重复项仍占用原始偏移。非空全坏页失败，不推进或结束分页；真实空页成功结束，首屏刷新成功为空时清空旧内容。显示条目按来源与影片 ID 去重，不受首页 12 条预览裁剪影响。下滑接近底部或点击“加载更多”读取下一页；筛选变化清空旧列表并从首屏重载，当前筛选与请求所属身份阻止旧结果覆盖新 UI，已在途短请求自然完成并按原身份进入缓存。分页失败保留已加载影片，通过统一错误浮层中的“重试”显式重读同一偏移，失败期间底部分页禁用且滚动不自动重试；“确定”关闭浮层不发请求，仍可下拉刷新首屏。离开页面生命周期时停止新请求与旧 UI 发布，详情返回保留当前筛选与滚动位置。

## 影视播放器

`FilmPlayerViewController` 通过 `present(from:)` 全屏模态进入，默认横屏并支持两侧横屏；呈现前记录原页面方向，退出完成后恢复，避免读取已经被播放器旋转的场景方向。全屏是页面呈现方式，不再提供全屏切换按钮。画面始终由同一原生媒体 surface 承载，显示控制层、旋转、打开设置和 PiP 恢复不创建第二播放器。

控制层采用服务器 `ArtPlayer.vue` 的双层胶囊样式：深色半透明外壳包裹整组，内层图标按钮为圆形、文字按钮为细描边短胶囊，点击区域至少 44pt。顶部保留返回与片名／来源；进度条下方两组分别为播放／暂停、上下集、音量和时间，以及网盘、画质、换源、片源错误、PiP 和设置。组宽不足时分行，不拉伸为整屏裸文字按钮；仍需收缩时优先截断可变来源／画质名称，保留固定操作名。音量入口打开设置中的音量滑块；倍速、画面比例、短视频和地址重试仍在设置内。网盘与画质显示当前候选，不从线路标签猜测标准网盘身份。片源错误操作捕获当前 `occurrenceId`，按当前 `candidateId` 屏蔽并尝试智能换源。

画面按触摸起点左／中／右等分，单击等待双击识别失败，按[播放器偏好](film-settings.md#播放器设置)执行；默认单击显隐播放栏、双击播放／暂停，两边选择快进／快退时分别后退／前进指定步长。手势不接管控件或系统边缘返回区域；长按绑定当前原生控制身份，临时提升播放倍率。

播放器偏好按实际消费字段去重：同值 reload／保存不重发偏好；手势配置未变不取消临时倍率和进行中的手势，章节开关未变不重置章节识别，控制中心可见性仅在该字段变化时更新。播放 occurrence 或内核变化仍收口原交互。

一次 pan 在开始移动时锁定方向及操作：横向调进度，左侧纵向调亮度，右侧纵向调音量，中区纵向仅在短视频模式与切集开关同时开启时进入相邻集流程。禁用的操作不转成另一种手势；进度拖动只预览，正常结束且身份仍有效才提交一次 seek，取消不跳转。亮度调整在隐藏、后台或离开时归还原屏幕值；长按、亮度、音量、进度分别受对应触觉开关控制。

正常播放空闲2.2秒隐藏控制；暂停、缓冲、未起播、错误、设置／原生菜单、拖动进度、长按及 VoiceOver 期间暂停自动隐藏，手动显隐仍由点按动作控制。交互结束后重新计时，离开可见生命周期停止计时并取消进行中的手势。普通关闭等待原生媒体与会话排空，真实 PiP 则沿用[系统 owner 生命周期](system-media.md#影视卡片与内核边界)。手势交互与 PiP 接缝需经真实运行与设备验证确认，不以文档或编译代替实机结论。
