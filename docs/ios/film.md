# iOS 影视

`MeowFilmFeature` 持有影视目录模型、豆瓣首页、搜索、收藏、播放投影与 UIKit 页面。`MeowfilmAssembly` 装配来源、图片与媒体服务，`FilmPlaybackTransport` 借用唯一 RuntimeSession。智能播放和搜索的共同规则分别见[播放契约](../common/film/playback.md)与[搜索契约](../common/film/search.md)，本端设置见[影视设置](film-settings.md)。

## 首页和数据源

底部“影视”进入首页；页头左侧按钮打开限高、可重排的视频源菜单。内置「豆瓣首页」与猫视频源按视频源管理中的顺序排列，仅展示已启用且 `homeVisible` 的来源；选择猫源通过既有 `cat.script.invoke` 读取 `home`、`homeVod` 或 `category` 内容。猫源条目以 `FilmEntry.siteEntry` 直接打开，不强制补造 `kind`。搜索胶囊进入统一搜索路由并默认影视目标，返回保留首页和滚动位置。

`FilmSourceDescriptor.id` 标识来源，FilmItem／FilmItemIdentity 携带轻量 FilmEntry；非空 targetID 的精确 UTF-8 用于身份与散列。`DoubanFilmSource` 读取热门电影、热门剧集、新番放送、热门综艺，每栏 12 条摘要；不预取详情或播放地址。可定位坏行局部隔离，真实空数组成功，非空全坏栏目失败，刷新失败保留成功内容。

`FilmHomeModel` 按来源持有页面快照。重复进入复用展示，首次读取和显式刷新由模型调度；切源停止旧 UI 发布。错误经统一浮层提供显式重试，正文保留状态，返回恢复原页。

## 详情和收藏

`FilmDetailViewController` 以显式 FilmDetail／FilmEntry 为初始展示，FilmPlaybackModel 提供运行器 work、菜单、目录与播放器投影。资料头部依次展示 TMDB 标志、「站源 · 季度 · 集数」和播出日期，缺失字段不补造。主资料、演职员、相似推荐和季集均按真实内容呈现，空区块收起。上游来源准入和智能列表资格由运行器决定，原生不造集数或关联关系。

`FilmMediaStateStore` 与 `FilmPlaybackModel` 分离高频媒体态及低频目录态。全屏播放器消费前者，详情和目录仅观察后者的低频字段；进度变化不唤醒后台详情重绘。`FilmEpisodeCollectionView` 使用虚拟化 UICollectionView 和 Diffable 数据源；演职员与推荐横轨在 `Detail/FilmCastRailView.swift` 中共用 `FilmHorizontalRailView`，按稳定身份复用条目及图片资源。

详情按来源、typed 线路、资料入口与季度保留成功切片、目录控件和滚动位置。切回已加载项不发 browse RPC，未加载项同步显示 loading；刷新失败保留成功展示并通过统一浮层报告。切片不保存媒体 stage/current，也不授予过期文件执行资格。实际命令与恢复见[运行器读取恢复](../runtime/film-playback.md#读取恢复)。

资料视图偏好经原生 `film.preferences.metadataViewProvider` 保存，仅用户明确选择时写入。`FilmLibrary/FilmFavoriteRepository` 在永久库 `film_favorites` 及 `film.playback.library` revision 事务保存稳定作品身份和展示字段；收藏不随目录浏览或资料 provider 改变。

影视详情主操作下方由三块紧凑内容组成：仅图标透明背景的收藏操作（无圆形底色与边框，保留 44pt 点击区）、可折叠且内容为空时隐藏的简介，以及横向紧凑选集轨；详情页不另设行内状态文字元素，加载态在选集轨区域居中呈现。简介默认三行，超长时在第三行行尾内联显示「更多」并切换展开。完整选集列表是独立的 `FilmEpisodeListViewController` 页面，提供排序切换。详情右上角“更多”菜单汇集来源切换、原始目录、刷新与预览；来源选择使用固定高度浮动弹窗。自动预备期间主播放操作仍可用，播放就绪与用户主动播放意图由会话状态协调。电影模式选集区按提取出的「画质 - 站源」展示候选并对同画质同站源重复项追加序号；电影资料不重复渲染年份／地区／时长。

`isDirectoryLoading` 表示尚无首份快照、入口解析中或空目录仍在加载；此时主按钮显示「加载中」。无源时显示「暂无可用视频源」。目录就绪后，点选剧集只切换预览目标，匹配未完播历史时显示「继续 MM:SS」，否则显示「播放」。主按钮（228×44pt）始终水平居中，非电影作品的短视频按钮（44×44pt）紧邻其右侧，分别进入普通播放和竖屏播放。暂停态预热（`prewarm`）不写观看历史、不覆盖续播位置，也不延长目录加载态。

选集卡片按实测内容顶部对齐计算高度，缩略图复用竖图入横框的偏上焦点对齐，避免裁掉人物头部。选集卡片与完整选集页的当前播放集均保留主题色高亮边框，并在活跃集缩略图上叠加居中的 32pt 半透明播放／暂停徽标，活跃集身份变化时自动滚至该集。长剧集按 50 集分段提供共享区间快捷跳转条，详情页在选集标题行内向左展开（跳过空缺区间，区间数大于一才出现），高亮并自动滚动定位至当前所在 50 集窗口。完整选集页移除页尾手动「加载更多」按钮，仅保留触底自动加载与尾部加载转圈。

## 业务会话与原生媒体

`makeFilmPlayback` 消费有效 FilmEntry 或搜索 FilmPlaybackRequest，不按显示标题／旧 ID 补造业务目标。影视工作身份统一为 `work:` 规范字符串；运行器 `MEDIA_CENC_*` 错误按 `FilmPlaybackWire` 映射为可呈现的媒体错误，保留原始错误码与重试边界。FilmPlaybackModel 持有实时 snapshot 与独立 presentation；`close/resetSession` 结束执行仍保留成功展示。可见性由 presentationOwners 登记，真正 inactive 时收口执行和普通媒体。

本地 `iosAutoPrepare` 决定新详情是否自动发起暂停态纯取址 `play.resolve`；预热只保存有效解析结果或同目标在途取址，不启动 KSPlayer／Aether 输出；已有展示重开采用 restoreOnly，显式发起播放才进入输出。详情状态展示以播放模型单一状态为准：无视频源只由主播放按钮显示，不在来源或集数区域重复；自动预备尚未播放时不呈现“已暂停”。后台预备失败（含跨来源编排超时与内核预热）只记录诊断，不写入详情页错误状态或通知，也不改播放键；播放相关错误只在进入播放器后以精确本地化文案展示。`NO_MATCH`、`MEDIA_UNAVAILABLE` 与 `NO_VIDEO_SOURCES` 分别表示无匹配候选、媒体不可用与未配置视频源；确认已展示的错误会消费对应错误身份，避免后续状态投影再次触发同一提示。`FilmPlaybackModel/FilmPlaybackMedia` 将 occurrenceId、candidateId 和标准播放包交给 `VideoPlaybackCoordinator` 的 prepare／commit，客户端内部 PlayAttempt 和 PlaybackVideoMediaLease 只管理原生资源。

播放器退出与详情页离开是两个独立生命周期动作：`dismissPlayer()` 立即撤销播放器呈现并触发 `KSPlayer` 中断回调，随后在有界超时内排空输入、解码和渲染资源；超时只报告真实排空失败，不阻塞导航。退出播放器释放当次播放流（画中画接管时保活），不断开详情页 SSE、不释放会话、不清空目录快照，再次进入同一作品直接复用热会话；离开详情页才关闭本页 SSE 长连接并把 Node 会话标记为脱离活跃态。正常退出、打断或切换造成的 `CANCELLED`／`MEDIA_CANCELLED` 不写入错误状态也不向用户呈现。选定同集时复用已预热的同集播放模型；所有换集与换源均先解析新目标，提交新输出时由传输层自然接管画中画并收尾旧实例；解析期间不预先停止旧输出。导航协调器串行化影视激活（`activateFilm`）与离页清理（`leaveFilm`），在关闭旧模型并核验可离开状态后先清空旧激活引用再检查任务取消，避免并发切换留下指向已关闭模型的残留引用。多步编排与外部 I/O 的运行器 RPC 使用有界超时，并将单请求截止交给 Node。

FilmPlaybackMedia 通过 PlaybackHTTPHeaderPolicy 合并请求头；KSPlayer 每实例 AVDictionary 在 open 后擦除，Aether 使用本次 LoadOptions.httpHeaders 并关闭 nativeRemoteHLS。普通直链由内核请求，清洗路由归[运行器本地流 owner](../runtime/film-playback.md#停止撤权与本地流)。地址回退、智能失败切换与用户 seek 锁定遵循[共同故障边界](../common/film/playback.md#首帧前后故障边界)。

真实 seek 能力由 PlaybackVideoDecoding 透传。KSPlayer 的有限 HLS／DASH 使用探测出的 demuxer 时间定位，progressive 使用字节定位；Aether 透传 canSeek。已知时长或 URL 后缀不授予定位能力。KSPlayer 拖动时保留当前显示帧而非清黑，暂停态拖动在定位成功后立即呈现目标时间点画面帧；目标时间位于内存已缓冲区间内时直接内存快进，不丢弃缓冲也不重新请求网络。已缓冲时长只反映内存中实际已缓冲、可免网络命中的区间，不因到达文件尾虚报全程可播。

## 内核选择与候选回退

默认 `KSPlayerVideoSession` 使用锁定 Core-only KSPlayer、静态 FFmpeg 8.1.2（含 libavfilter）及 AssParse／PGS 字幕。可选 MeowAetherKernel 由相同 prepare、首帧、命令和关闭协议接入，设置见[播放器设置](film-settings.md#播放器设置)。

`makePlaybackVideoDecoder(engine:)` 直接创建对应 session。Aether 在未提交阶段出现 `.unsupportedFormat` 时，PlaybackVideoLease 显式关闭并排空旧核，为同一业务 occurrence 创建 KSPlayer，按最新 donor 位置对齐、渲染首帧后提交；不重复 play.resolve。网络、输入、超时、普通输出、seek 和取消不触发能力回退，提交后不换核。

KSPlayer 没有视频轨时在 ready 前以 `videoTracksUnplayable` 失败，不把被移除的视频输出解释为取消；非取消的未就绪或首帧前 EOF 会作为地址失败返回候选消费流程，真取消仍停止当前请求。等待首帧期间只有尚未接受任何帧的非循环 EOF 立即失败；已经接受的画面仍允许完成实际呈现。未提交事件携带该内核的真实 duration，与 `canSeek` 使用相同的有效时长边界。

Aether 7.68.0 的 DASH 支持未加密 static、单 Period、SegmentBase／sidx，缺少 SegmentTemplate／SegmentList 和加密 DASH；本地 wrapper 对非空 ClearKey 返回不支持。运行器提供的本地 CENC 候选为明文，原始候选仍可携带 ClearKey。FilmPlayPayload 对支持的 DRM 密钥形状执行实际输入校验，非法为 MEDIA_INPUT_INVALID，非 ClearKey 为 MEDIA_DRM_UNSUPPORTED。

Aether 准备时 autoplay=false、静音并关闭上游系统 owner，截止 15 秒。原生路径以 AVPlayerLayer.displayedPixelBuffer、软件路径以 sampleBufferRenderer.displayedPixelBuffer 确认首帧；ready 状态不作为像素准入。关闭取消准备、seek、渲染和进度任务并等待 stopAndDrain。依赖与封装见[AetherKernel](../../native/AetherKernel/README.md)。

## 系统媒体与 PiP

实际进入后台时，活跃或正在启动的 PiP 由系统媒体 owner 继续持有；未被 PiP 接管的普通全屏与短视频播放暂停输出并保留当前帧、播放会话、目录和选集位置，同时停止新播放准入并释放非活跃预热资源。仅收到失活而未实际进入后台不触发此处理。iOS 独有「自动画中画」偏好默认关闭，开启时仅由系统在符合播放意图的活跃内联播放期间接管；暂停、结束、失败或无当前输出时不自动启动 PiP。

实际进入后台后再回到前台时，装配层按媒体承载分流运行器探活。普通播放执行强制连接重绑，猫源网关与流清洗回环随运行器重建；PiP／保活播放先探测既有连接，仅在探测失败或连接已失联时重连，并保持系统媒体 owner 与原生输出，不因探活而预先停止 PiP。连接重连后，仍由相应播放会话重开其运行器身份；保活输出仅在播放意图仍有效时继续，后台暂停画面不因回前台自动起播。

普通非 PiP 播放回前台仍保持暂停保帧，用户明确恢复时先尝试续用原输出；若运行器重绑使回环流失效，则按已保存播放位置重新解析，待新输出提交时自然替换旧输出。PiP 保活期间若探活确认连接可用，则不强制重绑；若需重连，保留原生 PiP 输出直到播放会话完成恢复或用户结束系统媒体。失活但未实际进入后台不会触发后台暂停或强制重绑。

`AVPictureInPictureController` 与共享原生媒体 owner 协作，详情模型 filmPlayback 和活跃媒体模型 filmMediaPlayback 分开。打开 B 详情不会覆盖 A 的真实 PiP 资源；系统上下集路由到准确 current 模型，PiP 恢复定位所属播放器。

新正式输出准备完成并提交时才交接媒体 owner；活跃 PiP 在提交新输出时迁移到新输出，旧解码器随后按正常关闭流程排空。详情 UI 生命周期与有效播放会话分离：详情离开后，真实 PiP owner 仍可接收系统播放／换集命令；PiP 结束时若仅由 PiP 保活，则停止新准入，等待已接受的播放操作排空后释放媒体与会话。运行器关闭后的原生媒体存续不代表旧运行器会话可继续使用，恢复播放时按当前会话重新建立运行器身份。普通关闭等待输入、解码、轨道、音频和渲染排空。详见[系统媒体生命周期](system-media.md#影视卡片与内核边界)。

## 真实章节与跳过

两核将真实章节映射为 `PlaybackVideoChapter`，`FilmPlaybackMedia.swift` 内的章节模型按当前 sessionId／occurrenceId 调用 `play.chapters`。标签与时间边界由[运行器章节契约](../runtime/film-playback.md#真实媒体章节识别)定义。自动识别默认开，仅提供有效区间的跳过按钮，用户点击才 seek；关闭、换 occurrence 或关闭模型使旧结果失效。

## 布局和交互

首页海报 2:3，一屏三张及第四张边缘，仅显示标题。详情大图按有序海报候选逐项回退；主视觉加载失败或候选耗尽仍保持图片容器高度和顶部布局，不折叠图片区域。固定图片框与下缘渐变衔接背景，标题和操作位于下方。海报随滚动缩放，页头随标题接近淡入；减少动态效果关闭缩放。FilmItem.largePosterURL 来自规范化 pic.large。

列表复用 MeowUI.PressFeedback、ArtworkImages 和 ArtworkView。图片按可见项请求、同页复用，影视不增加自动挂载重试；滚动和按压只更新几何与呈现，资源生命周期见[设计理念](../common/design-philosophy.md#三层异步与资源生命周期)。

## 分类浏览

支持分类的栏目以标题和 chevron.forward 组成 44pt 入口，通过 FilmCategorySource／FilmCategoryModel 打开 UIKit 分类页。每个分类模型只持有一个 activeRequest；刷新、筛选与追加只有一个逻辑请求所有者，已发出的短请求自然结算，只有当前请求所有者能发布内容或推进游标。分类控制器失效时关闭其模型；页面仍有效但暂不可见时保留模型状态。筛选行按实际容器宽度重算高度，避免首次布局时零宽度造成行重叠。每行三张海报，FilterTagsView 单行横滑、展开换行；电影按分类＋地区，剧集地区筛选按上游类型能力显示，综艺国内／国外，动漫保持 tv_animation。

每页 24 条，按响应原始条数推进偏移，短页结束；坏行和重复仍占原始偏移，非空全坏页失败。分页失败保留成功内容，通过统一浮层显式重试同偏移；返回保留筛选和滚动。首页刷新使用原生下拉刷新。

## 影视播放器

FilmPlayerViewController 全屏模态普通模式横屏，短视频模式竖屏并提供倍速菜单，退出返回竖屏根容器；播放器强制深色界面样式，弹出菜单使用播放器深色主题覆写，避免浅色外观下出现亮底菜单。同一 surface 贯穿控制层、旋转与 PiP。横屏按左右 `safeAreaInsets` 避让刘海／灵动岛并延展为宽屏布局；顶栏使用非胶囊 `20pt` `.continuous` 圆角长条，与底栏保持同款几何。顶部与底部使用一致的深色半透明遮罩覆盖全宽；横屏超宽画面下控制层仅保留圆角边距通栏延展，左右侧边按钮只在真正存在刘海／灵动岛的对应单侧避让安全区。控制层提供播放、上下集、时间、网盘、画质、换源、错源、PiP 和设置，底部控制栏保持对称间距，进度条支持点击轨道直接定位（tap-to-seek），无可用上一集或下一集时隐藏对应按钮；旋转与锁定按钮分别位于左、右侧。触控区至少 44pt，空间不足分行并截断可变标签。

「统计信息」面板可滚动，宽屏分两列，窄屏合为单列。左列展示六项实时技术信息：`Player version`、`Video url`、`Video volume`、`Video time`、`Video duration`、`Video resolution`。其中 `Video url` 仅在内存中展示，不写入日志或 `--debug` JSON。右列展示五项业务信息：名称、站源、网盘、路径、文件。面板与设置互斥，页面隐藏或退出时关闭。

中央播放／暂停控件为 62pt。网盘与画质菜单随当前可选项更新；同集切换期间若旧流仍在播放，使用非阻塞通知提示切换，不以加载遮罩挡住旧画面。

首次输出画面前，播放器中央按实际阶段提示「加载片源…」「匹配片源…」「正在获取播放地址…」或「准备播放…」，不显示阶段进度条。已有画面输出时，缓冲仅显示 62pt 白色旋转弧环，不显示状态文字。失败时在播放器内直接显示精确本地化错误，不依赖可能被全屏页面遮挡的根容器通知条。无可用播放地址时禁用网盘、画质、换源与错源操作。退出播放器仅结束本次播放流，不销毁详情页会话，也不把取消类结果呈现为错误。

点按按[播放器偏好](film-settings.md#播放器设置)执行，默认单击显隐、双击暂停／恢复。滑动开始时锁定方向。横向滑动预览进度，正常结束才提交跳转，取消不跳转；双指捏合在 `.fit` 与 `.fill` 间切换并持久化 `videoScale`。普通横屏模式下，在屏幕左、右各三分之一区域纵向滑动分别调节亮度和音量。短视频竖屏模式下，控制 UI 常驻显示且不因点按或自动隐藏收起；时间只显示当前播放时长，倍速 `1.0x` 按钮位于收紧间距后的全宽进度条正上方。启用纵向滑动切集后，可在屏幕全宽范围内上下滑动切换上一集或下一集；全屏播放器支持左边缘右滑返回，拖动未完成不停止播放。三槽容器跟手滑切并回弹，上一集由 `MeowPlayback` `WarmSlot` 热暂停驻留。长按使用临时倍率，顶部显示「▶▶ 倍速中」，失活归还亮度与倍率。进度预览显示「松手跳转」，拖入取消区域后改为「松手取消」，松手不改变播放位置。

正常播放空闲 2.2 秒隐藏控制，暂停、缓冲、菜单、拖动、VoiceOver 等状态保持可操作。错源确认绑定当前 occurrence，屏蔽后先排空输出再换源。资料刷新由影视详情页的更多菜单及来源选择入口提供，不从浏览目录推断播放目标。

全屏播放器以无动画方式呈现和关闭。超宽画面控制贴近屏幕边缘，顶部与底部渐变覆盖全宽；无可用上下集时不显示对应控制。旋转与锁定控件分别位于左右侧边，锁定状态收敛其他控制与手势。设置面板不提供地址重试操作；失败恢复由播放状态及对应播放策略处理。


## 短视频缓存与邻集接入

`FilmShortVideoPagerView` 维护当前／前一／后一三槽，切换期间保留跟手位移与回弹；当前集缓冲完成后预取并预缓冲下一集，在下一槽驻留首帧。自然播完时先垂直滑切并在归位后开始下一集。短视频会话使用三槽热暂停解码器、已解析地址缓存及内存中的预取播放载荷，回滑上一集复用已准备结果，不创建独立字节缓存。`MeowPlayback` 的 `WarmSlot` 以 `volume = 0`、`rate = 0` 热暂停驻留，关闭或超出会话范围时释放。`FilmShortVideoNeighborProvider` 实现 `NeighborPreResolveProvider`，通过 `film.play.prefetch` 以非破坏方式按方向预解析下一集（及无驻留槽时的上一集）候选并交由 `ShortVideoPreloadCoordinator` 静默预热首帧（`volume = 0`、`rate = 0`），不改变当前播放意图、不中断当前流且不写观看历史；切集晋升时原位接管已预热槽并将退场集转为热暂停驻留槽，退出短视频或关闭会话时取消预取并释放超出 `[-1, 0, +1]` 窗口的热槽。

冷启动停留在默认音乐推荐页不会触发影视首页栏目请求；首次进入影视首页才准入栏目加载。

## 视频磁盘缓存与路由

视频缓存由影视能力持有，目录固定为 `<dataRoot>/resources-v1/film-video/` 并标记不纳入备份；按块滑窗读取、预取和 LRU 清理，路由与实体关系写入缓存库。明确直链直接交给播放内核，不进入 Node 回环代理；图片与视频容量上限独立设置。
