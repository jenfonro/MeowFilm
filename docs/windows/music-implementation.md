# Windows 音乐能力实现

## 产品范围

Windows 当前交付一个原生 meowfilm App，并接入音乐相关能力。

- 不是独立 Music 产品。
- 不装配下载管理。
- 不用网页或 Node 代替 WinUI、原生业务 owner 和原生播放链。
- 不为其他平台预设兼容层。

## 主要职责

| 目录 | 责任 |
| --- | --- |
| `Composition` | 唯一音乐装配、导航、生命周期和公开 seam |
| `Accounts` | 三平台授权、登录交接和账号详情 |
| `Platforms` | 借用共同 Node 模块的 `MusicPlatformClient`、规范 DTO 和目录／音频等原生适配 |
| `Catalog` | 平台目录、个人内容和歌单读取／提交 |
| `Search` | 歌曲／歌单搜索、策略和活跃查询 |
| `Recommendations` | 每日推荐、持续推荐和唯一 queue lane |
| `Library` | 歌曲、集合、队列、历史、偏好及错源的聚焦异步服务 |
| `Sync` | 网易云／QQ／酷狗收藏和歌单同步 |
| `Playback` | 统一音源候选、录音选择、授权、取链、恢复和播放状态 |
| `PlaybackCache` | 可淘汰播放候选、高潮、在线歌词和完整音频文件缓存 |
| `Lyrics` | 消费共同歌词结果、原生选择和展示；平台私有解密在 Node |
| `Scripting` | 原始 LX 音源脚本管理和必要 Node 调用 |
| `Feedback` | 播放上报与网易反馈出站箱 |
| `Settings` / `Presentation` | 原生即时设置投影和 WinUI 视图 |

依赖方向保持：

```text
Windows App
  -> MusicCapability / MusicNativeApplication
  -> 各能力 owner
  -> Platform / Media / Storage / Core
```

基础层不反向依赖能力或 App。

## WinUI 呈现边界

- 保持现有视觉样式、内容和操作方式，使用 WinUI 3 原生控件与合成，不增加浏览器运行时。`MusicPresentation` 拥有懒创建的页面、设置、底栏、详情和队列视图，以及跨页面的播放器画刷；`SearchResultsPage` 常驻独立 `MusicSearchResultsView`，不重挂首页。初始化业务、接收异步结果和应用外观设置不再要求先构建内容页。UI 调度器属于呈现会话，不从某个页面获取。
- 领域服务的异步读取与写入在数据库通道完成，取色、预加载及播放采样在后台执行；UI 只消费变化的显示字段与已解码图片，不在 Dispatcher 上处理音频喂流、缓存解码或整库资料投影。
- 官方账号通知撤销旧账号的授权资格；回执核对真实账号租约、歌曲与来源身份。预载、候选和活动媒体只清理确已撤权的资源，迟到通知不能撤销新账号或有效脚本播放。
- `MusicContentPage` 是当前内容区域唯一的呈现身份；`MusicPagePresenter` 只挂载对应的目录、发现、归档、本地／目录歌曲表或搜索歌曲页，未显示页面退出布局、输入与 Loaded 生命周期，原实例保留以恢复页面状态。本地／目录与在线搜索保留各自的歌曲集合、表格和选择，搜索骨架属于搜索歌曲页。新增内容页在呈现路由中注册自身，不增加一组互相叠放的 Visibility 模式。目录内的过滤、搜索选项和详情状态仍由对应业务 owner 维护。
- `MusicCapability` 显式装配聚焦服务：歌曲、集合、队列、历史、偏好、错源和本地歌词分别归 `MusicSongService`、`MusicCollectionService`、`MusicQueueService`、`MusicHistoryService`、`MusicPreferencesService`、`MusicExclusionService`、`MusicLocalLyricsService`。播放、歌词与目录状态分别由 `MusicPlaybackCoordinator`、`MusicLyricCoordinator`、`MusicHomeController`、`MusicExploreController`、`MusicPlaylistDetailController` 持有；设置为 `MusicSettingsPageController`，账号、发现、搜索与本地曲库绑定各自控制器。`MusicPresentation` 显式注入具体依赖，所有域共用 App 的唯一 `ArtworkService`。
- 播放由 `MusicPlayIntent` 的强类型意图进入 `MusicPlaybackCoordinator`，选源由 `MusicSourceResolver`／`MusicSourceSession` 管理，恢复为 `MusicPlaybackRecovery`，预载为 `MusicPreloadCacheObserver`，高潮为 `MusicChorusClient`，封面配色为 `MusicPlayerAppearance`，队列投影为 `MusicQueueProjection`。新意图替换目标时停止后续派发，已在途取链短请求正常完成，不阻塞新意图、不使用数字票据。
- 后台采样只将变化的真实位置、时间与缓冲发布到 `MusicPlaybackClock`；低频播放元信息独立通知，不刷新账号、设置或目录。歌词行索引按时间轴选择，相同行不重复发布。
- **Compositor 连续时间轴歌词引擎**：`MusicLyricList` 持有单个 WinUI Compositor `CompositionPropertySet`（`Position` 标量）并以 `ScalarKeyFrameAnimation` 连续推进时间轴，`MusicLyricWordView` 通过 `InsetClip` 与 `ExpressionAnimation` 绑定同一时间轴，将逐字高亮推进下沉至合成线程而无需逐帧 UI 线程布局或重绘；暂停、拖动、换歌、隐藏与卸载时即时停止、校准或释放动画。
- **独立唱片 / SeekBar / SMTC 节流**：
  - 底栏 `desktop:SeekBar` 的悬停轨道由 2 DIP 平滑展开至 8 DIP，白色播放头直径 14 DIP 并带轻边缘；上方 40 DIP 单色渐变由透明连续过渡至约 14% 不透明度，激活时同属进度条命中区域。渐变仅在悬停或 seek 过程中显示，鼠标移出且操作结束即淡出；残留键盘焦点只保留轨道与播放头反馈，高对比不显示装饰渐变。白底深字时间胶囊跟随同一个原生播放头动画，鼠标横坐标不改变悬停时间；拖动才显示目标并在释放时提交。文案只在秒数或总时长变化时更新，不增加计时器。`SeekBar` 用独立 Composition 视觉动画推进轨道与播放头位置，不修改 `Slider.Value`、真实媒体时间或业务通知频率；只使用当前输入已接受的倍速。暂停、跳转、换歌、手势、隐藏和卸载校准／停止动画，未知倍速不外推。hover／拖动时，完整扩大轨道、播放头和 40 DIP 遮罩属于同一个 seek 命中面，按 x 提交；未激活或仅键盘焦点时不截获上方页面。
  - `MusicRecordView` 的底栏与详情均绑定当前队列条目＋歌曲身份；播放请求重试代次不作为曲目身份。旋转由独立 Compositor `ScalarKeyFrameAnimation`（`RotationAngleInDegrees`）连续驱动，不触发 XAML 布局或业务属性通知。封面地址／主题变化、暂停与隐藏往返保留当前姿态；手势切歌在旧盘滑出后才提交，曲目身份变化复位该控件的离场姿态，不跨歌恢复历史角度，取消手势不复位。内部 `retainedAngle` 只保存本控件当前姿态。使用共享图片的 Mipmap 缩采样与抗锯齿圆形裁剪，不绘制密集同心圆纹路。`MusicRecordView` 位于 `Music/Playback/Presentation/`，不依赖目录页面。
  - 系统媒体传输控制（`WindowsSystemMediaBackend`）对 SMTC 时间轴发布应用 `1.0s` 节流窗口（首次发布与切歌立即同步），避免高频进度更新冲击系统媒体会话。
- 底栏与详情复用单一 `MusicPlayerView`，所在表面决定 Light／Dark 主题和左封面按钮显隐；同一播放状态无需双实例同步。`MusicPlayerDetailView` 保留独立详情内容，高对比使用系统颜色。
- 播放器背景按渐变色标的目标基值去重，同目标更新不替换背景或重启 300ms 渐变；不同目标从当前可见色续接，固定配色下仍保留最新封面取样供切回歌曲配色使用。
- 导航加载保留内容编辑的 Busy 门禁，但不禁用已归属当前媒体的播放进度控制；业务写入仍保持原命令顺序、身份和取消语义，暂停的原生先行准入不变。
- 歌词动画与虚拟化细节见[歌词应用链](music-lyric-application.md)，窗口／页头边界见[桌面外壳](desktop-shell.md)。
- 普通文字使用系统常规字体，由 WinUI 负责文字渲染；透明遮罩区域按合成需求单独处理。文字质量仍以物理显示器上的真实运行与 `--debug` 截图核对为准。

## 原生与 Node

`MusicNativeApplication` 装配唯一 `MusicPlatformClient`。网易云、QQ、酷狗及既有酷我／咪咕请求的固定配方、私有字段转换、签名／加密、匿名状态和 API 缓存由共同 `packages/music-platform` 执行。原生 owner 保留账号安全提交、歌曲仓库、队列／历史、同步和反馈事务、设置、共享展示缓存及播放生命周期。共同规则见[平台请求](../common/music/platform-client-context.md)。

Node 通过平台中性的共用 script-host／LX／QuickJS 核心执行原始 JavaScript；Windows 负责私密启动、HTTP 接入与打包，原生脚本入口为：

```text
music.sources.*
music.online.describe
music.online.resolve
music.online.lyrics
```

公共运行器随 App 启动，官方请求和脚本使用不同模块；官方请求不执行用户脚本，但依赖共同运行器。脚本 guest 没有通用文档访问、任意文件、进程、账号凭据或 App 内部状态能力。

## 脚本源生命周期

`MusicScriptOwner` 是公共 `music.script.v3` 的薄适配。安装、源码、网络地址、声明、检测与 guest KV 由公共音乐模块持有；
原生拥有文件选择、歌曲匹配、质量策略和播放会话。App 显式启动唯一宿主，但启动不执行脚本。请求存储只经 `context.storage`，无原生反向存储接口。
详见[脚本接入](music-script-runtime.md)与[统一选源](music-official-selection.md)。

- 安装输入来自原生已选择文件的只读字节快照或 HTTPS 下载；两种获取方式进入同一检查、传输与安装流程。
- 设置页允许一次明确选择多份 `.js`；导入只持久当前源元数据并保持停用，不连接音源服务器、不执行脚本。
- 本地 `.js` 快照通过 `ImportSourceAsync` 完整 raw PUT，installationId/sourceRevision 精确绑定安装候选；公共模块验证严格 UTF-8 与脚本格式，不设源码字节配额，无业务传输分片或摘要。
- 每个 installation、platform、recording 和 quality 都显式指定，结果绑定实际安装及来源身份。
- 启用状态决定实例是否可参与候选；应用启动和列出候选不激活全部脚本，实际需要时才按顺序请求并激活实例。
- `MusicScriptOwner` 不设 25 秒硬超时，只适配脚本取链与歌词调用；普通在途短请求不因切歌或候选成功而取消，停用、撤权及关闭按真实边界排空。
- 更新由公共模块验证候选并原子发布安装事实，失败不让未提交候选成为持久安装；guest startup 无存储权限。
- source rollback 只是在当前安装实例的 `current`／`previous` 之间切换当前脚本版本，不解释或转换旧数据格式。
- 迟到脚本回调不能覆盖当前安装实例。
- 音源不再维护域名／私网授权名单；`validateURL` 只检查 HTTP(S) 语法，网络可以访问已开放服务。文件／进程隔离不是网络隔离，官方业务的授权规则保持独立。

## 曲库、队列和播放

- `MusicQueueService` 负责队列与推荐提交，`MusicSongService` 负责歌曲仓库，集合、历史与设置各由对应聚焦服务管理；写入直接进入数据库单写通道，以 revision CAS 原子完成。
- `MusicSongService` 的 `music_songs`／`music_song_sources` 是唯一永久歌曲仓库；队列、收藏与历史只存 songId 引用和独立 occurrence，不存歌曲副本、短期 URL 或凭据。见[共同歌曲仓库](../common/music/smart-playback.md)。
- 内置源与网络源是类型区别，已启用源均可按需参与统一选择。关闭内置平台只关闭该平台的官方音频能力，不限制已启用脚本提供同平台录音；禁用脚本不参与。
- 按设置从首选档向后，逐档缓存优先并穷尽所有可参与来源；候选耗尽才一次补搜缺失映射。已有低档缓存不抢过高档来源。详见[统一选源](music-official-selection.md)。
- 官方取链须完成当前账号、质量和媒体授权；LX 每次取链必须指定 installation、platform、song/sourceKey 和 quality。统一选择由能力层协调，脚本按声明交集并发最多三个尝试；任一合格结果只停止后续探测，已在途短请求自然完成。存储损坏、未知提交和授权变化保留真实错误语义。
- 手动选择只限定当前歌曲的录音，由符合质量与权限的已启用源提供，不指定全局类型。当前播放仍保留真实来源的 installation、platform 和 sourceKey，队列歌曲身份不变。
- 自动恢复先一次精确刷新，再排除失败候选后从本会话继续；候选去重形成终止条件，不额外限制四次。操作仍有期限与取消，手动换档只尝试同档并准备好再交接。
- 只有真实播放器 `Started` 事件记录播放历史并开始反馈。

## 缓存

缓存与用户下载完全分离：

- 候选缓存保存当前官方候选和授权相关公开信息。
- 高潮缓存保存有限的播放高潮结果。
- 音频文件缓存保存官方或脚本完整已开始播放的字节；官方文件保留账号作用域与录音准入，不做会员推断的离线许可或命中后在线授权；脚本历史独立于官方账号。
- 混合启用及当前由网络源播放都不阻止下一曲可用的官方预加载。预加载只准备官方音频；已实际播放的脚本音频可完整缓存为独立历史，启停/删除不撤销其有效文件，统一使用现有容量与淘汰机制；完整文件与 prepared 缓存通过当前音质、身份和授权检查后直接复用，不再请求脚本比较质量。
- 普通可淘汰缓存不可用、索引或字节损坏时按未命中处理，当前源重新准入后可重建；不回退读取旧格式或跳过真实资源授权。

在线展示歌词由 `MusicLyricsCache` 独立管理（30 天 TTL、单条 1 MiB），图片归全局 `ArtworkService`，音频归 `MusicAudioFileCache`。暂停保留 `.part` producer；切歌或换源立即释放未完结媒体长流。清空播放缓存不清全局图片。

## 设置

设置由实际 owner 直接持久化并立即生效：

- `MusicSettingsView` 单页直展平台账号、音源管理、音质与播放、搜索与元数据、歌词与外观、错源管理六区；音乐首页目录源属于音质与播放，优先列表行内上移／下移，错源使用行内添加栏，搜索清空只有一个入口。
- 平台账号、播放上报、收藏同步、歌单同步各只有一个控制位置；`MusicAccountTransfer` 统一账号数组格式，整机恢复离线未验证态，独立文件导入保留冲突询问与验证。
- 歌曲搜索和歌单搜索使用独立当前策略。
- 音质、外观、歌词／封面平台顺序和播放设备设置分别由其 owner 保存。
- 音源页直接管理导入、独立启停、更新、回退和删除；管理条目选择不保存全局播放目标，内置／网络可同时启用。
- CAS 失败时 UI 读取当前权威结果用于恢复显示，不重放用户操作；本地 SQLite WAL 事务原子提交或回滚，页面关闭不取消已进入 owner 的真实提交，详见[设置呈现](music-settings-presentation.md)。

## 请求生命周期

共同请求规则以[页面数据请求](../common/pages/data-requests.md)为准；下列清单说明 Windows owner 需要明确的实现边界，平台初始化见[客户端上下文](music-platform-client-context.md)：

```text
owner
触发入口
请求身份与参数
当前会话、目标和账号身份
在途去重
停止后续派发与资源释放条件
分页终止
缓存语义
失败范围
刷新条件
```

规则：

- 启动只获取恢复当前 App 和首个可见页面所需的数据。
- 页面、栏目、详情、更多面板和分页按进入／可见／操作再获取。
- 布局、绑定和集合变化不得无条件再次触发同一请求。
- 同一语义键合并在途请求；离页、切词、换源及并发候选已满足只停发后续短请求，已在途请求正常结算并写入所属缓存。
- 旧请求结果不能覆盖新页面、筛选、账号、歌曲或脚本实例。
- 鉴权、协议、格式和权限错误不得自动重试。

## 数据与协议

数据与协议的持久化行为：

- App 产品身份保持 `aggregate`；音乐 owner 使用各自唯一当前 namespace，不复用旧内部数据路径。
- 当前格式变化时同时修改 producer、consumer 与契约文档。
- 仅从空数据建立和重载当前格式，不识别、迁移或兼容旧数据；未经授权不扫描、删除、清空或改写历史用户数据。

### 风格偏好装配

`MusicNativeApplication` 直接从同一 `MusicNativeCatalogOwner` 转发每日推荐风格偏好操作，目录 owner 使用现有 `MusicPlatformCatalog` 的账号绑定实现；不建立第二份平台／账号 owner。UI 将打开时取得的 `MusicDailyStyleEditor(AccountScope, AccountGeneration, UserId, Categories)` 直接传回保存，平台在写入前复核该身份，不能凭当前平台字符串将旧草稿写给新账号。两层转发纳入现有待完成操作计数与关闭排空；UI 打开编辑器时核对编辑代次和账号观察值；确认前取消不写，确认准入时独立捕获保存账号并要求真实读取，之后仅关闭浮层不取消写入，也不因编辑代次变化丢弃结算。写入开始和结算均退休该账号的风格 UI 快照，包括保存期间导航产生的快照。结算时若同账号已回到风格页，先退休当前加载及旧成员，再安全发布真实 Readback；缺少回读则清除返回期间的旧选择并要求重新读取。结算不发布到其他页面或账号；离页时风格快照仍失效，返回后重新读取。Unknown 或 Confirmed 缺少回读时，关闭并重开编辑器仍不能再次写入，须显式读取核对。平台保存退休保存前风格读取，真实回读是歌曲与选择的唯一结果来源。

音乐播放执行、PCM/DSP 边界、原生依赖和 WASAPI 生命周期见[独立音乐核心](music-audio-core.md)；音乐业务直接消费 `NativeAudioPlayback`，不依赖视频轨道模型。
