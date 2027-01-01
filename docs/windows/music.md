# Windows 音乐

Windows 音乐由 WinUI 3 页面、原生领域服务和独立音频核心组成。共同规则分别见[智能播放](../common/music/smart-playback.md)、[歌单所有权](../common/music/playlist-ownership.md)、[播放来源与续播](../common/music/playback-sessions.md)和[展示资源](../common/music/presentation-resources.md)；本页说明当前 Windows 装配、数据与呈现。账号、同步及反馈见[账号与同步](music-accounts-sync.md)，选源与恢复见[音源与播放](music-sources-playback.md)，推荐见[持续推荐](music-recommendations.md)，解码与输出见[音乐核心](music-audio-core.md)。

## 装配与状态所有权

`MusicCapability` 持有 `MusicNativeApplication` 并装配页面、播放、歌词和推荐协调器。后者借用 App 永久库、缓存库及 `IRuntimeClient`，创建唯一 `MusicPlatformClient`；平台目录、官方音频、歌词、账号、同步与反馈共用此客户端。固定上游协议由共同 Node `music-platform` 执行，脚本由独立 `music.script.v3` 执行；原生拥有业务状态和输出生命周期。

| 服务或协调器 | Windows 职责 |
| --- | --- |
| `MusicSongService` | 歌曲身份、录音来源与资料采用 |
| `MusicCollectionService` | 收藏、自建歌单、网络引用与同步控制关系 |
| `MusicQueueService` | occurrence 队列、推荐状态与 checkpoint 的原子提交 |
| `MusicHistoryService` | 真实播放历史与归档歌单 |
| `MusicPreferencesService` | 音质、搜索、元数据、外观、设备及反馈等偏好 |
| `MusicExclusionService` | 持久音源／录音排除 |
| `MusicLocalLyricsService` | 永久本地歌词 |
| `MusicPlaybackCoordinator` | 强类型 `MusicPlayIntent`、当前媒体与播放状态 |
| `MusicLyricCoordinator` | 歌词需求、时间轴及多消费者呈现 |
| `MusicRecommendationCoordinator` | 当前推荐会话、批次、候选与反馈证明 |

服务直接使用数据库异步快照和串行写事务，不建立全局曲库门锁。`MusicPresentation` 懒建页面、设置、底栏、详情、队列与瞬态飞入动效协调器 `MusicQueueFlyAnimator`，借用 App 唯一 `ArtworkService`。`MusicView` 直接承载当前内容页面与 `BodyPages` 导航；搜索结果常驻独立 `MusicSearchResultsView`。`MusicPlayerView` 在底栏与完整播放器表面之间复用，高频位置由 `MusicPlaybackClock` 发布，低频元信息独立通知；底栏模式下对外暴露可见队列按钮作为入队视觉反馈落点并承载到达弹性反馈，完整播放器详情态下屏蔽该反馈。`MusicCapability` 通过 `AnimateQueueAdd` 将飞入动效回调显式注入歌曲行、批量添加、发现页与卡片上下文菜单等有效入队入口，在壳层中性覆盖层 `TransientOverlay` 中绘制弧线轨迹，遵守系统动画开关与高对比度设置，并在源／目标不可见、进入全屏详情态、卸载或模块关闭时即时清理。

## 平台目录、频道与个人内容

`MusicNativeCatalogOwner` 与 `MusicPlatformCatalog` 拥有首页、频道、集合／艺人详情及内容动作；`MusicHomeController`、`MusicExploreController`、`MusicPlaylistDetailController` 管理各自页面。当前首页／频道源可选网易 `wy` 与酷狗 `kg`，默认网易；该偏好不改变搜索、账号、音源启停或在播媒体，详情仍按路由所属平台读取。

| 平台 | 当前消费范围 |
| --- | --- |
| 网易 | 首页／频道、搜索发现、歌曲／歌单／专辑／艺人、个人目录、每日推荐、FM／相似／心动／单曲推荐、官方音频、歌词、高潮、账号、同步及反馈 |
| QQ | 搜索、歌曲／集合、个人目录、官方音频、歌词、账号、同步及反馈 |
| 酷狗 | 首页、频道／榜单、搜索、歌曲／集合、个人目录、官方音频、歌词、高潮、账号、同步及反馈 |
| 酷我、咪咕 | 公共搜索、歌曲／歌单与歌词，不提供本端账号或官方音频入口 |

目录直接消费共同 `sections/layout`、卡片角色及真实 continuation，不在 WinUI 解析上游私有结构。频道页进入时自动复用同平台最近频道，否则自动打开首个可用频道；网易频道含精选、歌单广场、排行榜、歌手、VIP 等分区，频道导航为单行横向栏并提供更多频道浮层，「更多」按钮紧随最后主频道项之后并复用频道 Tab 样式；频道筛选标签与栏目内子 Tab 统一为全圆角胶囊并显示选择状态，频道标签组归属当前频道页，跨频道切换时立即切换或清空；VIP 内容以账号、乐签和活动三卡呈现，内容最大宽度为 1490 DIP。排行榜与非货架单曲采用双列卡片，专辑榜采用纵向列表，小型排行榜封面使用横向货架；歌单分区遵循外观偏好中的封面网格或封面列表。歌单广场、歌手筛选及分页保留各自真实游标。酷狗榜单使用独立榜单动作，分类标签来自平台目录。个人页读取当前账号的喜欢、本人歌单及订阅目录；本地曲库与远端个人目录保持各自身份和写权限。

`MusicCatalogSectionDisplayCollection` 保留栏目槽，卡片按 `Card.Key` 增量更新；未变控件和图片租约复用。`Shelf` 使用原生虚拟化容器，首页推荐单曲货架按原顺序每列三首；排行榜、搜索总览单曲和歌曲列表采用 400 DIP 起步、20 DIP 间距的双列卡片面板，榜单封面货架最小卡宽为 120 DIP。`MusicCatalogSectionView` 按栏目类型设置货架图片纵横比：歌单、入口与榜单封面 1.0，横幅 2.56，三行歌曲列 0.0。标题、预览、卡片封面与歌曲封面各消费自己的材料；未知或缺少可选字段只影响该材料。`MusicCatalogOptionalReadService` 按实际可见需求合并缺图、集合摘要与预览读取，页面隐藏后停止新派发。频道内存位置缓存保留筛选、分页和滚动，账号／来源失效时退休旧发布资格。

目录与搜索卡片共用无底罩透明播放按钮样式，悬停时仅做轻微缩放。`MusicCatalogPlaybackState` 归 `MusicCapability` 持有并经 `MusicCatalogContext` 分发到各布局卡片，衔接目录／推荐拉取准备态与 `MusicPlaybackCoordinator` 的打开／缓冲及播放状态：正在播放的卡片在未悬停时不常驻显示暂停按钮，悬停时播放按钮按当前状态下发播放／暂停图标；仅缓冲阶段固定显示旋转进度。与当前播放匹配的单曲、歌单／专辑、日推（区分默认与风格分支）及推荐会话（优先按来源键匹配，冷启动恢复时按平台、类型与模式参数匹配）卡片再次点击在原位切换暂停或恢复而不重拉重播。

## 首页展示快照

频道页面整体随内容滚动，不固定页头或频道导航；VIP 三卡 `VipCards` 使用 `MaxWidth="1490"`。搜索「综合」加载期间单曲区按当前可用宽度的列数（双列 214 DIP、单列 362 DIP）固定预留 5 首满排占位与网格最小高度，栏头通过固定最小高度宿主包裹圆形「添加到播放列表」图标按钮（空态下隐藏并禁用）以对齐「查看更多」按钮高度，加载完成后释放最小高度；歌单区空加载维持 180 DIP 居中进度，加载结束前不显示空结果文字。`PlaylistsList` 左对齐。歌曲行采用 `SelectionMode="None"` 的 `SharedSongRow`。暂停播放按钮与同组播放控制保持相同宽度。歌单详情标题提供铅笔编辑和垃圾桶删除图标，管理入口在侧栏项目右键菜单，不在页头右上角重复放置动作。当前歌词行使用强调色高亮。

`MusicHomeSnapshotStore` 在缓存库维护唯一 `music.home.v1` 展示快照，覆盖最近成功的 `wy` 或 `kg` 首页，不按账号另建仓库。持久关系为 `windows_music_home_state`、`windows_music_home_pages`、`windows_music_home_locators`、`windows_music_home_actions`、`windows_music_home_action_items`、`windows_music_home_sections`、`windows_music_home_tabs`、`windows_music_home_cards` 和 `windows_music_home_card_previews`。

启动准备在窗口显示前读取本地账号、首页来源及最近快照，不等待远端验证、资料或首页 HTTP。快照恢复在后台投影；首次可见先显示来源相符的内容，再以当前账号从第一页更新并沿 continuation 续读。首批成功替换旧轮内容，后续批按当前栏目身份合并；失败保留最近成功展示。

快照只保存展示及动作定位、前三项预览与歌曲引用，不保存图片字节、凭据、当前运行游标或执行授权。`MusicHomeSnapshotStore` 写入内存成功快照后安排受管理落盘，缓存失败不逆转网络成功；恢复动作重新取得当前账号资格。图片归全局 `ArtworkService`，展示缓存归属见[共同资源契约](../common/music/presentation-resources.md)。

## 搜索、融合与观察者

`MusicSearchCoordinator` 管理歌曲／歌单独立查询、平台页、轮次、持久化查询缓存及通知。`MusicSearchController` 以关键词、类型、查询 ID、偏好签名与账号 scope／userId 接收结果；`Changed` 推进内容 `Revision`，不建立额外过期票据。`NativeMusicSearchDiscovery` 经 `wy/searchDiscovery` 读取热词、建议、歌曲及榜单；同账号共享在途读取，`Rotate()` 仅本地轮换至多六个已有建议。

歌曲和歌单分别保存 `Order/Enabled/Pages/Concurrency/CacheMinutes`。实际派发按 `Order` 中启用的平台顺序。每轮按 `Pages`、平台页长和 `Concurrency` 读取，提交连续页前缀；`More` 为真而游标不前进报 `PAGINATION_STALLED`，不按短页猜结束。平台错误独立保留，不清空其他结果。

搜索单曲只接收具有有效在线录音来源的候选。纯展示行不参与融合、缓存与入队，也不改变上游排名和分页游标。歌曲以 `songId` 融合，歌单以平台与远端 ID 融合。`MusicRankFusion` 使用 `score = Σ 1 / (5 + 平台最佳 rank)`，同平台只贡献最佳名次；同分以平台优先次序和稳定身份决胜。各轮均按来源回执增量融合，首轮可以重排，第二轮起保留已有分组位置、追加新项。「综合」单曲区与「单曲」页可将已加载且未入队的歌曲按序追加。`MusicSearchObservation` 保留平台、页范围、原检查时间、查询内顺序、缓存标记、错误及歌曲；`MatchingObserved` 发布已完成歌曲轮次的观察，不额外请求，也不把宽泛页缺席当精确查空。

`MusicSearchCoordinator` 按已保存的 `CacheMinutes`（1–1440 分钟）管理缓存库查询快照。缓存键包含查询、类型、派发签名和账号身份；冷命中恢复平台进度、排名、录音来源、附加字段与有序歌手，再临时采用歌曲映射当前 songId。冷读时单条缺失来源的歌曲被剔除，同平台后续条目的位置保持连续，已有融合排名和分页进度不变。开库、读取、写入清过期，写事务按最近使用限制 64 条、16 MiB。平台连续页各自提交游标、候选及融合排名，失败不删除已成功的页。离开结果页暂停新派发，保留查询和已有卡片；同键返回仅续跑未完成平台的缺页。刷新绕过已完成缓存，仍共享在途任务；切词等导致退休的查询停止新分页，已派发短请求自然结算，账号仍当前时可缓存，旧查询不覆盖新集合。最终关闭等待已登记轮次。

搜索历史统一由壳层 `IDesktopSearchHistory`／`AppSearchHistory` 持有，三域共用表 `windows_app_search_history`，关键词去重置顶、不按数量截断；音乐发现页复用全局历史且不提供清空或取消操作，音乐设置页不保留独立的「清空搜索历史」按钮。布局、控件重绑及歌单卡重排不启动搜索，滚动只在明确分页需求时调用 `NextAsync`。

搜索结果由 `MusicSearchResultsView` 呈现。单曲／歌单滚动视口占满内容宽度，滚动条贴右边缘，内部边距维持 1490 DIP 内容宽度；增量结果与分页回执不恢复滚动位置，仅首次挂载、切换标签或关键词变化时恢复对应偏移。「综合」单曲区与「单曲」页栏头「添加到播放列表」按钮统一复用单曲行同款圆形 `MeowFilm.GhostButton` 与 `DesktopIcon Kind="Add"` 样式。歌单网格按可用宽度计算列数、间距与行高，末列不折行。空结果加载态在歌曲、歌单与综合三个标签下统一显示唯一居中 `ProgressRing`，综合空加载时折叠空栏目标题，空态文字只在加载结束后出现；分页中仅在底部显示「加载中」，不以按钮触发分页。单曲列表移除默认选中底纹，歌曲操作列图标常态可见；右键菜单开启期间目标行持续保持高亮，其余行仍独立响应鼠标悬停高亮；在播行以强调色标题与三竖条动态音柱标识，暂停时音柱静止，双击当前在播行切换暂停／继续。搜索、目录卡片、歌单详情行与音源选择的右键菜单均以实际指针坐标作为 `FlyoutShowOptions.Position` 唤出。

## 曲库、歌单与歌曲持久化

`MusicSongStore` 读写 `music_songs`、`music_song_artists`、`music_song_sources` 及来源资料子关系，本地授权定位位于 `windows_music_song_local_files`。`MusicSongService` 按来源键、永久 ID 和固定基线索引采用歌曲，资料变化发布受影响 ID。集合使用 `music_collections` 及成员／绑定关系；队列、历史通过 `songId` 和独立 occurrence 引用歌曲，播放上下文由 `music_play_contexts` 与 `windows_music_play_context_extras` 去重保存。

目录、搜索、推荐与匹配采用的未收藏歌曲由 `MusicSongService` 在进程内保存，并与永久库共用来源归属及身份归并。活跃队列、推荐检查点与历史在内存保留全部歌曲；SQLite 投影只保存已持久歌曲，并同步过滤当前条目、优先项与历史引用，FM 队列条目不落盘。收藏、加入自建歌单、本地音频及导入本地歌词在同一事务内晋升歌曲；集合或本地歌词提交后刷新队列与历史的持久投影，关闭时再次刷入。身份与[共同持久化边界](../common/music/smart-playback.md#歌曲持久化边界)一致。

自管列表拥有本地成员编辑权；网络歌单保存 `network:<platform>:<remoteId>` 引用、元信息与独立订阅意图，不读取全部成员、不允许本地改写远端内容。收藏网络歌单不替换队列，播放另走目录内容操作。公开详情每次重新进入显式刷新，普通库编辑入口对网络集合返回 `READ_ONLY`。同步的账号绑定、journal 与效果读回见[账号与同步](music-accounts-sync.md#收藏与歌单同步)。

队列批量插入由唯一写通道核对版本，一次事务创建独立 occurrence；资料补全不改队列版本。历史只由真实 `Started` 形成，归档与日分组不按数量截断。业务内部数据按[共享 SQLite 契约](../common/settings-storage.md)保存在强类型关系，owner revision 与实际变更同事务提交。

## 歌词、元数据与桌面窗口

`MusicLyricApplication` 优先读取当前歌的本地歌词，在线自动选词仅使用已有录音映射，受控并发读取官方与脚本歌词。Node 负责平台正文、专有格式解密与附属轨错误；原生负责通用时间轴与 WinUI 呈现。图片优先级与歌词选词顺序独立。选词默认依次比较逐字、翻译、音译、原平台；原平台排首位时先读在播来源平台，命中即止。全屏与桌面共享主、译、音三轨偏好，初始显示主轨和翻译。仅三轨齐全时允许隐藏主轨；切歌不改写偏好。`MusicLocalLyricsService` 保存永久歌曲关联的本地歌词；显式导入 `.lrc/.qrc/.yrc/.txt` 读取严格 UTF-8 或带 BOM UTF-16，确认后才关联当前歌曲，不保存路径。

`MusicLyricsCache`／`LyricsCacheStore` 使用缓存库 `cached_music_lyrics`、`cached_music_lyric_lines`、`cached_music_lyric_words` 与 `windows_cached_music_lyric_word_extras`，单条 1 MiB，未关联音频时保留 30 天，按最近使用限制 1024 条、32 MiB。全局图片仍由 `SQLiteArtworkDiskStore` 管理 `cached_images` 与 `resources-v1/artwork/`；音乐清缓存保留全局图片。

底栏音质按钮仅在无当前歌曲时隐藏：匹配音源中显示「匹配中」；在线曲目的音质按钮可按需打开音质／音源菜单，已得实测音质显示实测档位，冷启动优先恢复已持久化的确认音质指针，无记录时显示「匹配中」并异步匹配；无可用音源显示「暂无音源」，本地曲目显示「本地」；播放按钮使用主题半透明圆面与单一居中图标位；匹配／缓冲期间显示单弧加载转圈并禁用，`CanTogglePlayback` 随之关闭而切歌保持可用。完整播放器的 `MusicLyricList` 绑定校正后 `Position`、`IsPlaying`、已接受的 `PlaybackRate` 和 occurrence `PresentationKey`。单一 Composition 时间轴驱动 `MusicLyricWordView` 普通／高亮层互补 `RectangleClip`：活跃行裁剪上下保留 4 DIP 字形余量，底部绑定实时行高并保留 RTL 镜像；非活跃行移除裁剪并隐藏高亮层，全部非活跃行使用统一文字颜色。只有实际逐字时间才启用逐字高亮，不从普通 LRC 估算词。列表虚拟化、当前行跟随与手动预览由同一呈现 owner 管理；滚行动画由 `CompositionTarget.Rendering` 驱动 240ms 三次缓出，逐帧以 `disableAnimation` 写入 `ChangeView`，长跨度跳转仍保持平滑，用户手滚或卸载立即停止；目标行最多提前 0.16 秒切换，且不早于上一句末字结束。手动滚动五秒后恢复跟随，预览框不阻断滚轮输入；校正每次 0.5 秒，漂移阈值 0.06 秒，不永久保存每首偏移。播放位置高频采样在完整播放器或桌面歌词消费时开启，关闭后复位。歌词加载期间完整播放器以当前句样式显示「加载中」，不叠加独立旋转进度。视口遮罩以中心对称：上缘 0→0.16→0.33 渐隐，0.33–0.67 核心三行无衰减，下缘 0.67→0.84→1 镜像渐隐。隐藏／卸载停动画，恢复用最新真实样本；媒体欠载未提供独立歌词缓冲信号时，呈现外推到后续真实样本再校准。

`DesktopLyricsController` 持有至多一个置顶、无任务栏、不激活的无边框窗口。桌面歌词窗口通过 `EnableTransparentClientGlass` 与 `DwmExtendFrameIntoClientArea` 实现客户区透明，并由 `InputNonClientPointerSource` 提供四边缩放、标题拖动及工具栏穿透；关闭流程调用 `CloseForShutdown()`；锁定以 `WS_EX_TRANSPARENT` 穿透，独立解锁按钮水平居中并保持可操作，锁定期间不显示悬停工具栏。主窗口最小化不隐藏歌词，唤醒通过 Shell 原有恢复入口。歌词与完整播放器共用同一集合、实际媒体位置及译文开关，桌面不跟随完整播放器手动预览。桌面歌词无「前奏」文案：未在播放、歌词已关闭、加载中（显示「加载中」）与暂无歌词分别给出对应状态，有歌词即直接显示首句（含首句时间戳前与纯音乐）。

桌面行由 Win2D `CanvasTextLayout`／`CanvasGeometry.CreateText` 绘制描边与填充，几何双槽缓存随文字、字体、尺寸与设备变化，颜色和高亮复用；Composition 裁剪推进逐字高亮。桌面歌词工具栏与完整播放器共用 `MusicPlaybackIcon`：歌词提前／延后使用 `lyric-delay`／`lyric-advance`（24 DIP 视口，20 DIP 显示），译文开关使用 `lyric-translation`（24 DIP 视口，20 DIP 显示）；提前／延后图标的数字 5 位于圆弧中心。完整播放器歌词侧栏按钮外圈为 32 DIP 圆形点击区，按钮间距为 10 DIP。单双行、两种配色和窗口几何由偏好 owner CAS 保存，几何在 `WM_EXITSIZEMOVE` 与关窗提交，不逐帧写库。译文显隐、打开及锁定不跨重启保存。最后一个歌词消费者关闭只停发后续读取，已在途短请求结算到所属缓存。

## 设置呈现与保存

`MusicSettingsView` 的前四个页签（账号与平台、搜索、音质、歌词与封面）共用纵向滚动宿主并支持锚点跳转；仅音源切换为独立整页管理视图。设置内容采用 `SettingsLayout.Mode="Pair"` 双列布局，通用外观与缓存由通用设置承载。`SeekBar` 的缓冲进度表示整曲缓存／下载比例。

| 页签 | 内容 |
| --- | --- |
| 账号与平台 | 账号文件、平台登录／详情、收藏与歌单同步 |
| 搜索 | 搜索平台与高级设置 |
| 播放音质 | 音乐首页目录源、起播音质、按歌曲分组的错源管理及音质／空间类别排序 |
| 歌词与封面 | 图片平台顺序、歌词特征顺序 |
| 音源 | 内置与脚本音源的启停、检测、编辑、更新与删除；内置平台行平台列留空，外部脚本导入时不执行脚本，启用或检测后仅显示实际支持或已检测的平台；检测状态使用语义状态胶囊（正常、部分、检测中、异常、未检测），网络源添加与编辑保存使用按钮内嵌转圈 |

错源管理由 `MusicExclusionsView` 提供歌曲筛选、按歌分组及右侧来源明细；`MusicExclusionAddDialog` 支持在线搜歌、队列与本地曲库候选、多选禁用音源及单曲快捷添加。批量添加与整首恢复各使用单次存储事务。

`MusicSettingsPageController` 消费领域服务，账号和音源分别由专门控制器处理；视图不保存第二份偏好。`SettingsPriorityList` 以独立开关和单个拖拽手柄提交顺序，支持拖动及 Alt+Up／Alt+Down 键盘排序，补全可选行只影响显示。颜色、登录、源编辑和来源选择使用共享模态宿主；普通文字为系统常规字重。

完整设置的 Music 载荷由各权威服务导出和容错导入，`MusicCapability` 编排账号、偏好、来源排除、同步与网络脚本；在线歌词固定使用 `music.online.lyricsEnabled`。脚本导出直接消费列表的网络 URL，不追加逐项详情读取。导入完成后按新偏好刷新外观、音量与播放模式，不中断当前正在播放的音频。

设置修改直接提交 SQLite CAS，成功后安装权威值；冲突读取权威状态，不重放写入。已发出保存不因关页取消，未知或离页后失败经捕获窗口根的 `NoticeOutlet.PostPersistent` 发布，同项后续成功清除；迟到回执不更新退休控件。共同语义见[设置回执](../common/music/settings-receipts.md)。通用主题与图片缓存仍归 Desktop，音乐缓存入口管理歌词和音频等音乐资源。

验证码登录使用共享胶囊分段与原生比例的手机号、验证码和登录按钮布局；发送验证码与提交登录分别使用独立忙碌态并各自在按钮内嵌转圈。二维码与验证码页签切换只暂停二维码轮询，不取消会话、不清除未过期二维码与已输入表单；切回二维码页签时直接复用未过期二维码并恢复轮询，仅在尚未获取、已过期、显式刷新或关闭重开时重新拉取。二维码加载转圈居中叠放在二维码框内。账号表操作按钮使用胶囊样式：登录用强调胶囊，刷新资料用主色胶囊并在按钮内嵌转圈，退出登录用危险胶囊；状态与账号副文本统一采用既有字号 Token。账号切换会释放旧频道页面及其图片引用。

## 播放与推荐

音乐输出仅由用户播放／队列替换、视频抢占或应用退出／数据重置停止；账号变更、音源管理、缓存清理与设置导入均不打断当前在播音频（详见[音源与播放](music-sources-playback.md#播放中断隔离边界)）。`MusicPlaylistDetailController` 以 `SelectionKey` 唯一维护歌单批量选择；`MusicView` 单曲列表固定 `SelectionMode=None`，正常模式键盘聚焦同步当前歌曲供 Enter 播放与右键菜单读取，多选时复用行首 36 DIP 留白显示表头全选与圆形复选框，封面／歌曲列起点保持不动。单项选择只更新对应已实现行，模式与全选更新受影响的已实现行；离开或切换歌单时清空选择。歌单与本地歌单头、歌曲数、多选工具、列标题和歌曲行共同位于原生虚拟化 `SongsList` 视口内，导航保存／恢复该列表的实际滚动位置。歌单简介与目标副标题分开：歌单正文在右栏单行省略，只有实际截断时提供「详情」，完整正文在同栏可关闭面板中换行／滚动显示，不触发第二次读取。歌曲主表和搜索操作列常显，键盘与点击操作不依赖悬停；右键菜单绑定到实际行容器，菜单打开时持续保留目标行高亮，其他行的悬停状态独立。收藏按钮与菜单文案按当前收藏索引呈现并订阅收藏变更，菜单动作仍调用同一收藏切换。批量「添加到播放列表」「添加到歌单」位于「歌曲 <数量>」行并追加到当前队列末尾（`next=false`），空选不提交。播放模式菜单与底栏复用 `MusicPlaybackIcon` 的圆角弧线与描边箭头图标，单曲循环数字 1 居中。云端歌单播放上下文保存 `HeartbeatPlaylistId`；播放模式切换与心动模式沿用推荐会话生命周期。桌面歌词锁定后，解锁按钮只在歌词文字区域唤出，指针离开整个歌词窗口后隐藏。


歌曲列表与播放队列的封面均使用统一暗色遮罩，并在当前播放项封面中央显示 `MusicEqualizerBars`。

搜索离开音乐标签时立即停用音乐搜索会话；新查询、写入分页结果及读取缓存统计时清除过期搜索缓存。异步单曲与歌单点播按最新用户意图提交，搜索直点网易单曲后在后台准备推荐候选。

## 音乐设置导入与脚本状态

网络音源导入保留用户自定义名称，新装与更新均按最终 `enabled` 意图提交；显式停用不会先加载候选脚本。局部同步按字段存在性合并，省略字段保留现值，离线账号可独立写入；单个平台坏凭据只在回执中标记未采用，不拒绝其他平台。

## 播放短路径与歌词选择

自动回播先尝试按歌曲 `song_id` 查找有效本地音频或在途文件，命中后直接起播且不显示「匹配中」；手选音源或音质明确绕过该路径。默认音质为 `auto`，按等级从高到低逐档选源。全屏播放器「更多」提供「更换歌词」，当前项与候选标注逐字／逐行、翻译、音译及官方平台图标。手动搜索从已启用平台各取首屏至多五首，再限并发取词；选中后按当前歌曲直接保存歌词与来源，不改写录音映射，迟到的自动结果不能覆盖。

综合搜索的单曲与歌单预览各最多 5 条；结果超过 5 条或存在续页时显示「查看更多」，流式结果从 5 增至 6 条会更新按钮。
