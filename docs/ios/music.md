# 音乐能力

共同规则见[歌曲资料与智能播放](../common/music/smart-playback.md)、[播放来源、循环与续播](../common/music/playback-sessions.md)、[歌单所有权与订阅关系](../common/music/playlist-ownership.md)、[页面数据请求](../common/pages/data-requests.md)、[平台客户端上下文](../common/music/platform-client-context.md)与[逐端自查](../common/music/self-check.md)；本文件记录 iOS 能力与实现差异。

## 范围

- 页面：推荐、频道、我的、搜索与结果、公开及本地歌单、设置、账号、完整播放器、歌词、队列和历史。
- 账号平台：网易云音乐、QQ 音乐、酷狗音乐（登录、资料、同步与账号播放）。
- 公开歌单搜索／详情、搜索与歌词平台：网易云音乐、QQ 音乐、酷狗音乐、酷我音乐、咪咕音乐；首页与频道来源为网易云或酷狗，由设置「数据源」选择。音乐首页左侧频道入口与频道页的频道选择器提供频道导航，不提供数据源快捷切换。酷我、咪咕不提供账号登录、资料、同步或账号播放；启用声明对应平台能力的 LX 脚本后可提供播放候选。
- 本地能力：当前原生歌曲仓库与脚本适配、安全凭据、播放队列和历史、[系统媒体会话、锁屏歌词与耳机控制](system-media.md)。
- 当前支持本地／网络导入第三方 LX 脚本音源；不提供猫源管理入口、音箱控制或局域网供流、用户音乐下载及离线库。

## 模块与状态所有权

`MeowMusicPlatform` 提供唯一 `MusicSong` 契约、平台请求、账号会话和播放缓存。`MeowMusicNativeService.MusicNativeApplication` 装配歌曲、偏好、曲库、同步、队列、历史、推荐、歌词与选源服务，各 Store 直接读写其拥有的 SQLite 表与聚合 revision，不保留全库快照或差分镜像。亚秒进度只更新内存，暂停、停止、自然结束、seek、切歌及关闭排空才保存耐久位置。

`MeowMusicFeature.MusicFeature` 管理产品生命周期；曲库、队列、来源会话、播放、元数据及纯呈现分别归窄控制器。页面消费对应 owner 的真实状态，封面、歌词和系统元数据由 `MusicMetadataController` 协调，时间采样与低频页面状态分别发布。

## 设置与平台账号

- App 设置首页列出通用、音乐、影视与小说四项入口，「通用」二级页承载偏好设置（配色设置）、「缓存管理」与「数据管理」；「数据管理」子页提供「导入全部数据」「导出全部数据」（明文 `meowfilm.settings` v1 全部设置、网络来源地址与凭据，导入容错按需识别已知字段）及同进程排空重建的「清除本机数据」。音乐页标题为「音乐设置」，内容不重复页面标题；平台登录与管理入口统一命名「平台账号」。「数据源」使用现有菜单 Picker 选择网易云音乐／酷狗音乐，读取失败或保存冲突走统一错误出口，保存失败后重读权威值；锁屏歌词直接放在音乐设置页。
- 偏好设置→配色设置，主题模式为灵动模式（持久值仍为 `song`）和固定颜色。固定预设采用名称与勾选列表，最后一项自定义颜色打开原生手机调色面板；预览不持久化，取消恢复原值，完成才保存。`PagePalette` 接收命名预设或不透明 `#RRGGBB` 基准色，派生可读的浅／深主题；偏好文档的命名预设编码不变，歌曲取色缓存仍仅存预设。App 主壳、设置、搜索与停靠播放条随系统浅色／深色外观动态适配，完整音乐播放器与 `MusicFMSettingsViewController` 同样随系统外观动态响应，背景、歌词、唱臂及盘面材质使用对应深浅色。
- 设置列表、账号浮卡和输入／主按钮遵循[设置语义配色](architecture.md#设置语义配色)，账号登录与详情复用中性 `MeowUI/Settings` 控件 `SettingsBadgeView`、`SettingsCapsuleView` 与 `SettingsActionButton`。更改歌曲或固定配色只改变其背景／页头，不改变设置操作蓝色；调色预览、取消与确认行为不变。
- 设置子页复用设置首页的 Body 主标签／操作、Subheadline 次要资料和常规字重，分组标题使用同体系常规字，卡片沿用公共几何。普通单行以首页的 44pt 为基准，Dynamic Type、多行资料和控件所需高度仍按内容增长。音乐设置首组不额外增加顶部空白；平台账号的导入／导出与平台名称使用同一主文字尺度。
- 搜索设置依次为「搜索歌曲同时搜索歌单」开关、「歌曲搜索平台设置／歌单搜索平台设置」两个浮窗入口，以及「歌曲搜索高级设置／歌单搜索高级设置」。平台浮窗继承纯 UIKit `FloatingCardDialogController`（`MusicSearchPlatformsViewController`），内嵌 `UITableViewDiffableDataSource` 排序列表，以共用设置行背景包住整组平台并显示行间分隔线，每行展示平台图标、名称、`SettingsSwitch` 与原生尾部拖拽排序柄。两类搜索分别保存顺序和启用状态。高级设置通过 `− | 数字 | +` 分隔胶囊调整单次请求页数、并发数和缓存分钟数，沿用既有数值约束。
- 歌单样式不放设置，在「我的」页 `+` 左侧用小封面列表／四宫格图标切换，图标表示目标布局；复用 `playlistView` 持久状态，切换保留顶部可见歌单的位置。搜索与歌词／封面平台行保留平台标识；歌词／封面、音质与空间音频保留优先级开关与排序。音源复用书源的 `ManagementListView`，保留整表圆角、紧凑行、搜索、勾选、启停、编辑／更多和底部批量栏，不套用设置分组卡片；脚本来源提供直接编辑，低频动作保留在更多菜单，删除通过勾选批量确认，不新增排序能力。编辑和网络地址输入复用 `ManagementDialog`，取消或页面失效后不执行迟到的保存／导入回调。
- 账号页固定网易云音乐、QQ 音乐、酷狗音乐，使用 App 资源目录中的官方原色 Logo；不显示平台／登录数量，不提供添加平台。资源来源和权属见 `LICENSES/NOTICE.md`。
- 未登录行显示「未登录」和「登录」，点击打开该平台登录浮窗。已登录行显示「昵称 · YYYY-MM-DD 到期」；明确非 VIP 或会员已过期显示红色「无VIP」。会员状态缺失显示「会员状态未知」，已知 VIP 但无期限显示「VIP · 到期时间未知」，不推断永久会员或播放权限。
- 登录浮窗（`MusicAccountLoginViewController`，继承 `FloatingCardDialogController`）居中覆盖账号页，使用 `SettingsCapsuleView` 承载输入，默认二维码；网易云和酷狗仅在现有服务支持时提供「验证码登录／扫码登录」切换，QQ 只有扫码。二维码图片不设业务字节配额，仍核对 challenge 身份、平台和非空内容；展示与保存沿用系统图片解码和分享。验证码方式用一行区号＋手机号（网易云可选大陆、香港、澳门、台湾；酷狗固定 +86）和一行验证码＋获取／重新获取／倒计时。登录确认且同平台状态重读完成后自动关闭；失效账号快照不能完成旧提交。扫码由单一可取消 `Task` 按 `min(3s, remainingToExpiresAt)` 节拍执行即时 `qr.poll`，不另设倒计时轮询或异常退避；刷新二维码或切换登录方式先等待在途 `qr.poll` 与 `qr.cancel` 排空，再创建新挑战。离页立即取消轮询任务并在后台完成物理排空，不阻塞浮窗退场。短信重发倒计时由服务端 `retryAt` 截止时间在可见期间计算。
- 网易云扫码、QQ 扫码、网易云／酷狗验证码的配方由 Node 执行，原生保留浮层、取消和安全提交 owner。挑战临时材料不持久保存为原生匿名客户端文档。
- 已登录或待验证账号打开详情浮窗（`MusicAccountDetailViewController`，继承 `FloatingCardDialogController`）：头像使用 `MusicArtworkView`，连同昵称、会员（无VIP红色、未知不推断）、会员有效期、收藏歌曲／歌单自动同步，以及「刷新资料」「退出登录」（二次确认）。进入浮窗即刻渲染以显示已缓存头像与资料；待验证状态（`validated_at_ms = NULL`）同样允许手动「刷新资料」，仅自动同步开关待验证通过后启用。验证与刷新会话、立即同步、播放上报及平台推荐收在标题栏「更多」菜单。账号详情浮窗与账号列表观察 `$displaySnapshots` 实时刷新资料与权益，不干扰消费 `$snapshots` 凭据栅栏的其他业务模块；操作每次按当前行重建账号目标身份和会话修订上下文，账号退出或访问失效时浮窗关闭。
- 平台账号列表不再显示正文分组标题，导航保留「平台账号」；列表底部提供「导入账号」「导出账号」。文件格式、字段和逐平台结算遵循[共同账号文件契约](../common/music/account-transfer.md)。账号与音源导入均以 `asCopy: true` 打开系统文件选择器，选择回调立即释放 picker 身份并启动 `ImportedFileReader` 读取与业务导入，不依赖模态关闭 completion 才启动；分块读取至 EOF，不限制总字节。独立账号导入只对当前批次选择一次跳过／覆盖／取消，联网验证后逐平台提交，最终统一汇总。
- 账号文件读取只消费当前格式、版本、平台、账号身份和许可凭据字段；根对象／账号行的额外字段不阻断导入，未选凭据字段不进入 Cookie。重复 JSON 成员、重复平台、必需凭据类型及 Cookie 分隔边界仍在导入处处理；联网验证与 replacement lease 确认真实目标后才替换账号。
- `MeowMusicPlatform.MusicAccountSessionService` 保存／撤销凭据、发布强类型 `MusicAccountChange`，并追踪授权请求与账号物理排空；`MusicAccountTransferService` 负责账号交换。平台配方由共同 Node provider 执行，确认保存后才发布会话。`MeowMusicNativeService.MusicFeedbackService` 拥有反馈事实与待发归属。
- `MusicAccountTransfer` 是独立账号文件与整机设置共用的编解码入口；整机 `meowfilm.settings` 的 `music.accounts` 使用 `[{ platform, userId, credentials }]` 数组，导入经 `importOfflineTransferEntries` 离线恢复：跳过凭据未变更的平台（不触发排空或清空资料），新增或变更凭据写入 `validated_at_ms = NULL` 后触发非阻塞后台资料与权益刷新（持久化至缓存库 `ios_music_account_details`／`ios_music_account_audio_levels`，资料 7 天、非 VIP 24 小时、VIP 按到期时间有效，失败写入 6 小时冷却降级）。独立账号文件仍使用批次冲突选择与在线验证后逐平台结算（校验 `userID` 一致性并将单平台失败计入回执 `failed`）。导出临时目录由装配根显式注入 `tempRoot`，不由 Feature 查询全局存储路径。
- 导出只读取未撤销的本地已保存凭据（包括待验证状态），不联网、不生成设备身份；经临时文件写入外部导出流程，再由系统导出选择最终文件位置。完成／取消／离页清理本次临时目录，用户目的文件不归应用删除；

## 音源管理

实现与边界见[音源管理与选源](music-sources.md)。

- 设置 → 音乐 →「音源管理」使用同一个列表：网易云、QQ、酷狗三个内置官方源及已安装脚本，每行独立启停，不设全局当前源，不拆两套管理页。支持多选检测/删除、名称/版本、类型、独立健康与五平台状态，以及检测/编辑/更新/删除；详情含来源地址与回退，删除需确认。
- 官方开关由原生音乐 owner 的 `MusicSettingsChange.officialSources`／`settingsRevision` CAS 持久化到 playback；新建文档显式写入三平台全开，已有文档必须包含该字段，空数组表示全关；读取不补值或迁移写入。关闭平台只阻止其官方音频自动候选、手动选择、直接取链、恢复与完整文件缓存复用，不改变账号、搜索、歌词、封面，亦不阻止同平台已启用脚本。
- 本地可多选 `.js`；网络接收用户输入的 HTTP(S) `.js` 地址，允许最多 5 次重定向（重定向目标同样按 `sourceURL` 校验），拒绝凭据 URL、fragment 及非 200。两者均检查严格 UTF-8（允许前导 BOM）及非空，不设源码总字节上限。网络来源由公共模块保存完整更新地址，列表仅暴露主机。
- `NativeMusicScriptService` 薄适配共享 `music.script.v3` 管理、完整源码 raw PUT、单档 resolve 与 lyric；不维护原生脚本目录、下载器或反向存储，不保留分片及旧信封。
  安装/源码/guest KV 落在运行器 dataRoot/music，旧原生音乐脚本库不读取、迁移或删除，运行器现存目录继续使用。导入保存停用安装，列表和 App 启动不执行脚本。
  管理地址、类型、平台声明和检测由公共模块持有；iOS 管理与选源见[音源管理与选源](music-sources.md)。
- 自动与手动调用继续核对 installation、generation、site 和录音；HTTP 音频升级 HTTPS，不新增 ATS 豁免，实测音质不由请求推断。
- `MusicLyricService` 通过共同平台 client 消费规范歌词；通用时间轴和呈现仍在原生，脚本 lyric 的既有回退继续经 `NativeMusicScriptService`。专有格式转换和平台 HTTP 不在 Swift 重复实现。
- App 内嵌 Node Mobile 18.20.4、`MeowScriptHost.framework`、`MeowStorageNative.framework` 与公共运行器；aggregate 的九模块和方法见[运行器装配](../runtime/music-platform.md)。原生官方平台业务借用同一个 runtime，第三方音乐脚本仍按实际调用／检测执行。
- 公共运行器启动失败会使平台联网请求及脚本不可用，但不改写原生曲库或凭据；仅显式关闭或物理 `node_start` 进程退出属于不可恢复终止；锁屏挂起回收回环端口时通过原地端口 `rebind` 恢复，单个运行器会话中断则经持久 `AF_UNIX` 监督通道重建会话。音乐脚本服务关闭只取消并排空自身调用，不向共享运行器重复发送模块关闭。App 退役时同时停止运行器与其借用者，运行器统一关闭模块、listener、工作线程及启动通道，并等待 `node_start` 返回；HTTP 成功回执本身不代表 Node 已退出。

## 曲库与网络歌单

所有权、内容动作、同步触发与排序规则以[共同契约](../common/music/playlist-ownership.md)为准，本端存储及请求如下。

- `MusicCollection.networkReference` 携带公开平台、真实远端 ID 和作者展示名；`canEdit` 区分内容管理资格，`remoteCollection` 为网络详情路由提供身份。“我的”曲库用「我的歌单／网络歌单」分组，网络行显示平台，打开已有公开详情；长按网络行提供取消收藏，不走 `removePlaylist`。
- 自管集合保存在 `music_collections` 及成员关系，歌曲实体在 `music_songs`／`music_song_sources`；独立 `networkReferences` 的本地 ID 为 `network:` 加 `[platform, remoteID]` 的 JSON。引用只保存名称、作者、封面、数量、revision、`present/pending` 和可选账号关系 `accountId/baseline/relationID`。酷狗 `relationID` 是当前账号的 `1:listid`，不是作者歌单 ID；酷我／咪咕不持有账号关系或待官方同步状态。
- 公开详情收藏直接调用 `MusicCollectionService.saveNetworkPlaylist`，不准备 playback source。`saveRemoteCollection` 的必要消费者也只验证显式公开歌单身份、来源授权与操作意图后保存引用；完整 source 读取仅用于播放和筛选。`MusicPublicBrowseViewModel` 每次重新打开歌单时调用 `refreshPublicCollection` 失效详情缓存，再按真实身份读取；专辑没有新增自动失效行为。
- `MusicSyncStore` 分开可写 `collections` 与零成员 `subscriptions`。仅由网络操作形成的自动轮次由持久 `relationshipPlatforms` 缩窄到所属平台，只调用 `readLibrarySubscriptions`；合并了自管编辑意图的轮次，以及显式设置／手动同步继续沿原自管同步流程。两者共用 `MusicLibrarySyncService` 的同步协调、账号会话检查、library CAS、持久 fence 和读回确认；本地引用保存结果与 `librarySyncState` 的官方同步结果分开。
- `MusicSyncAdapter` 与 `MusicLibrarySyncService` 直接调用 `MusicPlatformClient.request`，经 `sync.read/target/write` 消费规范目录、关系 locator 和真实写回执；平台 HTTP 与签名不在 Swift 重建。订阅专用读取及关系预检不取得无用成员，破坏性写仍保留实际 baseline、账号授权、持久 fence 与效果读回。
- 网易订阅／退订另通过 `sync.prepare` 取得短期 preparationId；token 留在 Node，由共同模块借用既有网易 token owner。原生在真实写准入后交回 preparationId，不保存、解析或记录 token，普通账号、播放和目录不因此请求 token。
- 写回执区分 `confirmed/notSent/rejected/unknown`：只有明确未发送／拒绝可按相应回执结算 fence，已发送未知不因页面取消变成回滚，也不自动重放。HTTP 成功不替代事务目标状态读回。

## 播放与音质

- 播放方式统一选择：单曲／列表／随机只播放现有队列，特殊模式按顺序续取；网易云私人 FM、相似艺人／歌曲、心动、搜索单曲候选及歌单主动推荐的入口、请求、续播、返回与资格见[推荐接入](music-recommendations.md)。
- 单曲循环在单曲队列中重复当前曲，列表循环在单曲队列中同样回到该曲，漫游与循环模式切换均保留当前活跃频道、不改变当前播放方式；队列非空时上一首／下一首始终可用（含单曲与两首列表），相邻唱片预载对应曲目。自然播完后的重播与循环沿用活跃音频会话，不重新搜索或重取播放地址；已确认可播放的顺序音频缓存下载不因切歌或播完而中止，继续完成并供后续复用。
- 完整播放器的星光唱片使用原生矢量绘制：玻璃与珍珠反光、10 条细环、340 个固定颗粒与 24 个独立星芒；九色材质作用于盘面底色和反射，真实封面不变色。封面直径为盘面的 54.8%，高光与星芒从径向渐变的 39%–40% 处渐显，径向长度按中心到角落计算。星芒以稀疏非对称节奏柔和闪烁：大部分周期停留在低微光／隐退，少量时间柔和亮起再回落，互质相位错峰确保任意时刻仅有少数几颗闪耀；星点与外光晕尺寸收紧并随盘面材质柔和调色，静止态亦按离散低亮分布。
- 星光材质由 `MusicRecordMaterials` 限定在唱片盘面及反射，不作为全局页面配色；深色模式从当前 `PagePalette` 派生材质。唱片视图使用实例级 `MusicRecordTextureCache` 复用玻璃环、默认盘芯和环形遮罩，默认盘芯缓存区分尺寸、显示倍率、深浅色与主题颜色，不持有全局静态图片缓存。
- 无封面时，盘芯采用浅主题色三段渐变、方向反光、分区细唱槽与小尺寸中心压纹/轴点，不使用大块纯色标签或全盘等距靶环。外盘保留主题玻璃底材与珠光，浅色内缘向页面主题色提亮、以亮珠光分隔，不叠封面内环投影。随九色主题切换，加载真实封面后不再叠加盘芯，透明图片直接合成，底材裁在封面外、外投影仅限盘外。盘面纹理、盘芯或封面、星芒位置共同旋转，星芒各自明暗与缩放；外层反光、底色和投影保持固定，唱臂仅执行落针／抬针。切主题或更新封面不重置转动相位，暂停与不可见时同时停住转子和星芒，恢复后续接。
- 唱臂使用原始 80×320 坐标中的矩形支座、珠光杆体和旋转 32° 的针头；整体绕 `(58,24)` 从暂停 0° 转至播放 10°。左右切歌时，抬落进度跟随圆盘距离页面中心的位移，取消时随圆盘返回；有效切歌播放意图下的加载不额外触发归位。纹理按尺寸重绘，32 秒一圈的转子与星芒使用 Core Animation，不逐帧生成颗粒。
- 唱片元素初始化为正向，播放启动现有旋转，暂停将可见姿态固定在模型层，隐藏／前后台往返不归正，继续直接续转。切歌完成后才复位离场唱片；入场、取消切歌、同曲换封面和主题不复位，也不保存跨歌曲角度历史。短屏和完整歌词页继续沿用既有布局与可见性规则。
- 全屏播放器、首页音乐卡片及页面背景首次赋色直接呈现；已有颜色因歌曲或封面主题变化时，用 300ms 渐变从当前可见颜色过渡。连续变化替换同一个颜色动画，不由旧完成回调写回；相同目标与普通布局／歌词刷新不重启动画，布局仅更新渐变几何。同步赋色清除旧颜色动画，遵循系统减少动态效果；颜色更新不重建唱片／歌词视图或改变旋转角度。
- 完整歌词初次布局以首句居中，但高亮仍以实际播放时间为准。手动滚动停止 5 秒后自动平滑回退并跟随当前播放行。行高按当前宽度、译文和 Dynamic Type 缓存，以实际常规字体度量原文和译文高度；播放暂停和换行高亮不重新计算滚动几何。换句及确认的 seek 在同一列表内连续滚向目标行，播放态与暂停态 seek 均按确认位置重新居中，不依赖下一次自然换行；首次打开直接定位。渐隐由固定视口持有，不随列表内容偏移。
- 普通 LRC 没有逐字时标时 `words` 为空，只整句高亮；真实逐字歌词保留原始起点、短词、零时长和负词 offset。下一真实标记或显式句尾可用于衔接，歌曲总长只补行级边界，不为末词编造持续时间。末词没有结束边界时在起点完成高亮并保持到退场。不保留 `timing` 标签或拆字、权重估时机制。
- 真实媒体样本校准歌词单调时基，词间动画按实际边界续接；布局和主题刷新只重建几何，不重新从旧样本开始。暂停冻结，确认的 seek 位置直接校准，复用／隐藏停止旧行的动画和边界调度。可恢复歌词归当前共享展示资源，按永久 songID／sourceKey 关联，不用内容指纹生成歌曲身份，也不读取历史显示缓存。
- 完整播放器音质按钮在匹配中禁用并显示「匹配中」；当存在当前曲目时（全屏形态）保持可见，未匹配或失败显示「暂无音源」（不再显示「未匹配」或「不可用」），已取得播放则显示平台确认或解码实测音质，冷启动恢复后保留已记录的实测音质；暂停态切换音质同样显示播放转圈。完整播放器的「更多」与「倍速」菜单使用 `PagePopupMenu` 呈现。
- 完整播放器的左右滑动切歌仅接收从可见圆形唱片内开始的触摸，盘外空白与矩形角落不触发；已开始的拖动可继续到盘外。进度条圆点及系统为它保留的触控范围（iOS 26 实测为圆点中心左右约 22pt）沿用系统拖动与松手惯性；轨道其他位置点按即跳到该处，按下后可继续拖动，进度跟随手指，期间不叠加系统拖动。完整播放器和展开的小播放器行为一致；松手通过原有播放身份校验提交一次跳转，取消、换曲、权限失效或页面不可见不提交旧操作。
- 收起的胶囊主体左拖下一首、右拖上一首：当前标题与只读相邻标题在裁剪视口内跟手平移，标题间隔 16pt；封面、外壳、播放和队列按钮不移动，拖动期间暂停标题跑马灯。原生单指横向拖动松手即提交一次既有导航命令，不另设半程或速度门槛；以 260ms 移入真实选中项，不等待音源搜索或播放准备。无可切换项／提交拒绝以 200ms 回弹，未知下一首只显示导航标签，不预选歌曲或推进随机历史。取消、身份／队列／推荐意图失效、大小改变、展开卡片、退后台或离窗清理旧过渡；减少动态效果保留跟手位移并跳过松手动画。主体点击等待拖动判定失败后才打开全屏，封面、播放、队列及展开态控件保留自己的触摸，不由主体手势接管。
- 胶囊与卡片各自持有封面、播放／暂停和队列按钮，共享同一封面图片、播放状态与动作；胶囊进度环不变形成卡片按钮。胶囊小封面、播放／暂停和队列按钮相对外壳下沿布局，展开／收起时保持原窗口位置并显隐；卡片大封面、歌手、进度／时间与控制区相对外壳上沿布局，共享标题保留两种布局间的形变。所有元素复用外壳同一动画曲线，不分别设置动画。封面保留各自固定尺寸与圆角，异步图片到达只替换内容，不附加缩放或图片过渡。非当前形态的控件不接收触摸或辅助功能访问，封面裁在外壳内。标题与卡片外壳保留原有形变及减少动态效果行为。
- 底部遮挡由页面根视图固定持有，不放在会形变的播放器 Dock 内：首页采用 58pt 固定渐隐及导航／安全区实心底板，搜索／结果等非根页面采用固定实心遮挡。播放器展开、收起、快速反向及内容布局变化均不改变遮挡范围；仅页面策略、窗口尺寸和安全区变化重新布局。
- 网易云标准音质不做本地会员拦截，以平台实际返回决定能否播放。
- 本地会员／权益状态仅供展示，不预先拦截高音质或标准音质请求；以平台实际返回、试听／受保护／加密及真实授权限制决定能否播放。
- 页面显示平台确认音质或 FFmpeg 解码器实时实测音质（并按需回填官方 URL 缓存 `actual_quality`），不用请求音质代替。
- 音质与空间音频的开关允许全部关闭并按原生设置事务持久化；界面不锁定最后一项。全关时实际选源返回 `.qualityDisabled`（「音质不可用」），不自动重开音质。
- 平台错误按实际原因分类，诊断信息不得包含凭据、完整签名 URL 或原始响应。
- 首页和共用远程歌单页的操作错误按失败操作消费；确认后返回或重绘不重放，相同错误的新操作仍可提示。遮挡期间未展示的错误保留，旧弹窗确认不能清除新失败。

## 页面数据请求

- 启动沿用应用内过渡页：`prepareLocalAccounts()`、首页来源和最近展示快照完成本地准备后才发布可交互首页，保留用户数据清除的冷启动屏障，不等待远端凭据验证、账号资料或首页 HTTP。启动读取失败走现有错误出口，不能作为游客就绪；本地准备与私有请求复用同一次异步读取，取消一个等待者不取消共享初始化，已就绪直接使用当前账号状态。
- `MusicPreferencesService.homeSourceSelection` 返回持久化来源、revision 与可选平台；`selectHomeSource(_:ifRevision:)` 以 revision CAS 保存，冲突返回 `staleRevision`。缺失记录默认网易云、revision 0，读取不写盘；可选项为网易云／酷狗与已启用平台的交集。选择当前来源不写盘、不失效内容；未实现或禁用来源返回 `unsupported`，不隐式回退。数据源不改变搜索偏好、播放候选开关、账号、队列或已交接的播放目标；存储失败不得变成默认平台请求。
- 首页由 `MusicCatalogService` 按当前来源与其 binding 组织真实栏目。`MusicPlatformCatalog` 固定消费 Node 的最终 `sections/layout` 和 Card 字段，在歌曲采用、FM 预览和图片绑定前使用 `display`／`available`，将 `requiresAccount` 传入原生展示；共同的栏目显示规则见[平台请求与上下文](../common/music/platform-client-context.md#普通请求与字段消费)。酷狗使用独立匿名 binding，不借用网易云账号，也不因网易云登录／退出清除或重读内容。关注艺人等原生补充读取仍遵循原有账号准入。
- 展示快照本身不证明登录状态：快照保存运行器声明的 `requiresAccount`，恢复时移除账号专属入口及原有私有标题导航，保留公开专辑、歌曲和匿名 FM；只有当前有效账号的真实读取才能重新发布私有入口。缺少当前展示所需声明的快照按普通缓存未命中处理。
- 酷狗首页读取推荐歌单、新歌和排行榜摘要；歌曲保留大写 hash，歌单保留 `global_collection_id`。频道目录为精选、歌单广场、排行榜、新歌及接口返回的有标签分类组（场景、主题、语种、风格、心情、年代），顺序随接口保留，组身份为 `category-{groupId}`。歌单广场默认「推荐」，分类组默认首个标签；标签来自酷狗接口，切换标签从第一页读取。榜单卡片以独立 `rank-{rankid}` 频道打开，`pageCode` 为 `rank_cid`，按当前 continuation 取得实际成员，不作为歌单 ID；没有前次名次的预览不显示「新」。
- 酷狗公共读取采用固定 HTTPS 协议与精确 JSON body 签名，不携带账号 Cookie／Authorization，匿名 `userid` 为数字 0。首页请求歌单 20、新歌 12、榜单最多展示 12，频道成员每页 30；推荐接口实际返回的额外歌单不截断，续页只读对应成员。目录读取不解析音频、不跨平台匹配、不自动播放或展开全部歌单。歌单预览歌曲暂不解析，空栏目不生成占位。
- 已登录首页首批缺少艺人栏目时读取关注艺人新作，有真实音乐内容才合入；继续首页分页不重复补入，也不借用艺人频道游标。补充读取沿用同一账号 binding，普通错误与取消向上传递；明确认证拒绝沿下述首页失效恢复处理。
- 关注艺人新作使用约 2.9:1 的紧凑横向卡片，随卡片宽度确定高度，头像位于栏目标题前。左侧方形区域只显示封面，无图或加载期间透明留空，不铺底色或圆形装饰；右侧标题、艺人、实际曲目数量和播放按钮使用封面取色的横向左深右浅渐变，无图时使用中性色渐变。有真实专辑 ID 的新作（包括单曲专辑）保留专辑身份，点击非播放区域打开歌单／专辑共用详情页；播放按钮独立进入既有播放链。摘要已有字段直接复用，不为卡片读取专辑成员；未知曲目数量不补造数量或新作类型角标。
- 目录固定消费[共同内容协议](../common/music/platform-client-context.md#固定内容协议)，保留缺少局部字段的卡片／栏目，不以歌曲采用、成员完整性、数量或全坏证明放行页面。`MusicPublicBrowsePage.consumed` 是提取进度，不是内容门禁；重复游标只停止后续请求，不否定已取得内容。
- 首页进入／刷新后连续沿真实 continuation 读取全部栏目摘要，不根据纵向滚动、横向末卡或视口高度懒加载栏目；过滤或去重后没有新增行也继续至真实末页。保留缓存先展示与刷新渐变，图片仍随可见卡片按需加载，不预读隐藏频道或歌单成员。已准入的完整短读取在遮挡、离页或访问／来源失效时仅停止后续派发并撤销旧 UI 发布资格，已在途短请求自然结算；读取失败保留成功内容，显式重试成功后继续加载剩余栏目。
- 首页及频道私人漫游卡片保留卡片内播放按钮，显式点击沿现有 FM／规则漫游播放链执行；可见缺图由 `MusicBrowseViewController` 请求稳定 `MusicCatalogService` 的 `fmPreview`，消费固定 FM 封面回包，规则见[共同缺图规则](../common/music/presentation-resources.md#缺少图片引用的按需读取)。显示卡片或读取封面预览不启动播放。
- 首页及频道的卡片播放、单曲和分组歌曲预览在现有播放操作获准后，按发起卡片或完整歌曲引用显示转圈，其他入口保持原样；准备完成、失败或取消后恢复。加载只投影当前页面动作，不另建请求或全局忙状态；卡片被替换、隐藏、离屏或复用时停止旧动画，重新显示时核对仍有效的动作来源。
- 缺图由 `MusicPublicBrowseViewModel` 根据可见卡片的 `coverRef`，经原生服务显式请求 `playlists` 摘要；UIKit 和 Swift 不构造网易 URL 或字段配方。去重、隐藏结算、退休、仅填空图及无图／错误终态遵循[共同缺图规则](../common/music/presentation-resources.md#缺少图片引用的按需读取)，不补标题、不读取成员来取图。
- `MusicPublicBrowseViewModel` 保存已加载页及 tab 选择；选择 tab 直接使用规范卡片，实际可见后提出缺图需求，结果回填当前快照及保留分页投影。
- 固定卡片解码、首页展示快照及重投影保留共同 `contextText/playCount`；iOS 首页继续使用既有 `title/subtitle` 文案与位置，不套用 Windows 的动态正文组合。
- `MusicSettingsViewController`（以及歌词／封面、错源管理、音源管理等音乐设置页）首载后驻留内存缓存，重访不无条件重读 SQLite／IPC 或闪烁忙碌置灰，仅在未初始化、实际写入失败回读或收到 `MusicPreferencesService.changes()`／`MusicExclusionService.changes()`／外部导入通知时刷新；保存继续使用持久 revision CAS，隐藏、关闭或账号目标身份改变退休页面结果，已提交保存仍按[设置回执](../common/music/settings-receipts.md)结算。
- 首页冷启动先显示来源相符的预读快照，再主动从第一页后台刷新并沿 continuation 续读；无快照沿用首次加载骨架。网络首批成功替换旧展示及其尾部，后续成功批按当前批次栏目与成员身份完整合并，刷新或分页失败保留最近成功内容。真实首批缓存命中不缩回已有展示，但新游标链仅以该首批为累计起点，后续网络成功只保存本链内容，不混入旧尾。首次首页成功或失败后才订阅 `homeChanges()`；该流返回 `MusicHomeChange`，区分 `.updated` 与 `.invalidated`；本地 display scope 仅用于比较账号观察状态，不授予展示或动作权限。
- 已显示的首页内容被替换或更新时，在原列表上以 0.25 秒淡入淡出交接，等待期间不清空缓存，也不禁用列表操作；同身份内容更新同样适用。首次加载、单纯追加分页及未变更内容不做该过渡；“减少动态效果”关闭过渡，页面隐藏或清空时移除旧过渡。
- 首页同来源账号通知退休旧读取并隔离迟到结果（已在途短请求自然完成）、按运行器声明撤下旧私有入口并标记需要刷新，保留公共行和公共动作；隐藏页收到通知也执行撤下，刷新失败不恢复旧私有入口。来源 selection 的平台或 revision 变化才清页并退休动作。读取目标身份独立于页面和动作寿命，普通后台刷新／追加不取消已捕获的公共播放意图；真正导航、来源变化、关闭和新播放意图仍按原契约退休。普通歌单打开和播放按资源自身 `platform/id` 新读；`.daily`／私有 `.action` 使用当前账号，旧展示中的批次不能授权私有请求，本地账号读取未完成时异步等待同一次准备。
- 公开歌单按共同 Node 完整集合结果取得本次实际成员，Swift 不按资源 ID、创建者、曲数或旧成员顺序复验，不证明性双读；真实账号 lease、播放选择与队列 CAS 保留。
- 明确认证失效仍由账号 owner 撤销失败租约，私有调用返回认证错误并走统一浮窗；首页以 owner 确认的 guest binding 读取一轮游客首页，成功才替换。相同 binding／来源目标身份的在途首批共享，页面取消只退出自己的等待；账号通知与 service fallback 交接同一轮游客结果，迟到通知不再重复读取，游客失败不循环重试，后续手动刷新仍请求网络。续页遇认证失效仍抛错，改由首批通知替换，不能把游客第一页追加到旧账号尾部。网络、限流、验证挑战、存储或资源权限错误不转游客。
- 频道有效页面在 1 小时缓存有效期内返回继续使用已有内容；首次加载、超过 1 小时到期、手动刷新、实际账号／来源失效时重新读取。切换数据源退休旧首页、频道目录、标签、内存最近频道及在途发布资格；请求游标仍绑定平台、目标、标签与来源 revision，首页另绑定真实账号 binding 和读取目标身份，拒绝混页。延迟的旧成功／失败不能回填新目标身份；跨平台搜索打开的详情始终按资源自身平台读取，不改写数据源偏好。
- 首页与频道将保留资源寿命和实际显示需求分开：隐藏期间首页同来源账号变化保留展示、标记待刷新，来源变化清页；频道仍退休其失效内容，但不新读展示数据或 FM 预览。已准入且仍有效的读取继续完成，非空视觉投影延迟至恢复显示；返回时先核对本地来源，补闭首次订阅前切源的间隙，只有平台或持久 revision 不同才清页退休再刷新，同来源不增加网络读取；再补执行待刷新，不停止后台播放 owner。
- `MusicPublicBrowseChannel.platform` 标识目录来源，`id` 保留平台频道代码，`identity` 用于页面复用、选择和恢复。恢复只匹配完整 identity，不接受裸 ID 或 pageCode；目录换平台时丢弃平台不符的内存选中项，没有有效匹配时只展示完整目录首项，不改写存量值，显式选择才保存。首页歌单／排行榜标题为整行频道入口，箭头紧邻标题；卡片仍打开自己的详情。首页歌曲标题不放独立播放按钮，歌曲行选曲使用该栏目完整已返回列表一次替换队列，横向三首分组仅影响布局；独立歌单详情的“播放全部”保留。
- 频道目录及顶部切换条使用服务端返回的顺序、身份与标题；首次无有效历史选择时，在完整目录加载后选择首项，有效历史仍优先恢复，不特殊优先排行榜，异步目录不覆盖本次已作出的选择。频道页页头无菜单：左侧为频道选择按钮，中央为频道标签，右侧为搜索按钮；首页和频道页均不再显示「推荐／频道」页面切换控件。App 底部为「首页／影视／小说／我的」，频道页高亮「首页」，点击返回推荐；频道通过首页页头入口进入；底部「首页」返回推荐。主页面入口、搜索路由与边缘返回由 App 外壳提供，见[UI 所有权](architecture.md#ui-所有权)。内容空白处由 UIKit 分页容器切换频道；分页、栏目和轮播的滚动都先等待外壳的左边缘返回失败，非边缘起手的横向滚动仍由各自容器处理。创建相邻页面不读取内容，页面首次实际出现时才读取，返回有效页面复用已有结果。频道及其浏览页的释放沿用 `PageViewController` 的同步 MainActor 清理，避免旧 runtime 的嵌套 isolated-deinit。频道目录面板贴屏幕顶部、随频道数量自适应高度并受 72%／620pt 上限约束，从上方滑入、向上收回；点击遮罩、关闭按钮或选中频道均关闭，滚动区底部以与底部留白相同的 24pt 渐隐收尾，内容不遮挡页面头部。
- 所有每日推荐入口统一使用 `MusicCollectionViewController` 的歌曲列表、播放全部、多选与单曲操作，保留真实 recommendation 来源身份，不创建可收藏的普通歌单。网易云默认／风格推荐分段控件位于 `PageHeaderView` 的 titleView；切换回到顶部并退休旧展示，不提交播放队列。风格当前选择胶囊位于播放全部下方、第一首歌曲上方，随列表滚动；点击打开动态分类／标签编辑面板，复用频道的 `FilterTagRows` 换行几何及胶囊样式。分类切换和勾选只改草稿，完成后提交并以真实回读更新歌曲及选择；回读与提交不一致保留面板并提示，取消不提交，账号失效清除草稿和旧回执。选择仅校验非空、唯一及同类目录成员，不按分类 ID 硬编码数量上限；实际服务拒绝仍通过统一错误呈现。
- 普通歌单信息直接排在页面背景上，保留封面、标题、作者、数量和操作，删除包裹信息的外层材质、边框、阴影、封面模糊与独立叠色。页面、页头与吸顶播放栏继续使用同一窗口坐标投影背景，不改变全应用渐变曲线。
- 普通频道复用首页的栏目、卡片及 VIP 表现；仅顶部轮播采用 16pt 页边距、`2.56:1` 比例与 14pt 圆角，图片使用 `.scaleAspectFill` 裁切满铺，底色消费 `theme.chip`，整张图片触发其资源动作，不附加卡片播放按钮。服务端标签多于一项时显示筛选条，筛选条和列表从页面头部下方开始；展开面板覆盖并遮罩下方内容，不移动列表或频道栏；选中、点击遮罩或页面隐藏时收起。无标签频道不预留筛选区域，轮播随页面可见性及标签面板状态启停。
- 搜索只按当前启用平台执行，不保留单平台／聚合模式；`MusicSearchFusion` 在本地分组、去重和排序，消费已有 ID、MID、hash 与 `sourceKey`，融合过程不调用平台详情接口。
- 歌曲与歌单分别使用启用平台、每轮请求页数、每平台并发和结果缓存设置。Swift 将真实 page／limit／continuation 交共同 Node 配方并消费 more，不以短页、预期总量或版本数量重新推断结束；平台实际游标和必要离散成员索引转换归共同实现。
- 搜索偏好按当前结构解码，`songs`、`playlists` 和 `searchPlaylists` 全部必填。整份偏好不存在时使用默认值；存量读取失败时保留最后有效的内存值并报告失败，不自动改写。用户明确保存完整新策略时按 revision CAS 覆盖，不预先解码被覆盖的旧策略。
- 一次提交是首轮：平台返回后即可融合显示；后续轮次等待该轮所有平台结束后再统一排序追加。已出现录音跨轮只补来源、不重复插入，失败平台不推进游标，后续轮次自动重试。
- 播放界面的稳定 owner 持有独立 `MusicSearchResultsCache`，同次 App 运行内新建结果页可复用成功页；查询、游标、取消和融合状态仍各页独立。缓存按类型、平台、关键词及请求 page／limit 区分，账号变化时替换并失效旧缓存实例，仅保存在内存；同 owner 共用用户设置的时长和 32 MiB 总预算，缓存满不拒绝当前结果。页数／并发仅影响调度，时长变更只作用于后续未命中的读取，不追溯改变已有到期时间。歌曲与歌单复用同一个顺序接收分页执行器，失败区间不跨越，已成功的推测页可在重试时复用。
- 搜索访问由 `MusicAccountSessionService` 的强类型 `accountChanges` 驱动，账号变化使旧结果和缓存发布资格失效，不改写播放生命周期，也不另存数字／UUID 搜索目标身份。结果页仅在 `isPageVisible` 时按原词重搜；隐藏时只清空旧账号结果，恢复可见后读取一次。运行器断连／重连保留已有结果，不触发重搜。
- `MusicRecordingIdentity` 提供共同契约对应的检索及五秒固定基准匹配，`MusicSearchFusion` 按已入库永久 songId 分组；`MusicSongService` 是原生唯一歌曲资料来源。
- 搜索、首页、浏览和集合中的实际歌曲统一采用进 `MusicSongService`；未收藏临时歌曲仅保留在进程内，不写永久 `music_songs`，需要收藏等持久归属时由歌曲 owner 提交永久记录。播放／追加／收藏消费同一歌曲身份与当前 occurrence。`MusicReference` 保留 library／queue 与临时展示 occurrence，普通操作不靠过期平台 handle 或源位置复验内容。
- 歌曲列表播放链不设 2000 条或页数上限：搜索“播放全部”、队列、展示队列、收藏队列、远程歌单来源、公开歌单详情、历史归档、相似模式队列、推荐列表与收藏整表保存均按真实游标／终止条件读取；保留游标循环检测与身份校验，不设置单页或累计业务字节配额。浏览歌曲列表不因条数自动改为仅展示下一页，歌单个数、收藏成员数量、历史归档和“上一首”的持久回退记录不设人为容量上限。同步账本的待确认操作和问题列表、待发送反馈队列同样不按数量截断；反馈时效、确认和撤销语义保留。
- `MusicSourceResolver` 在当前曲目实际需要来源时经共同 Node 搜索，并采用到同一仓库；`MusicSourceSession` 消费该资料和来源观察状态。补全不写回队列歌曲副本或推进 queue revision。自动／手动策略及媒体交接见[音源实现](music-sources.md)。
- 远程播放使用本次实际成员／索引与永久歌曲引用；不重读整份集合证明快照或比对旧主来源。标准档官方音频及高档握手由共同 Node 配方执行，Swift 只消费资源事实和授权。
- 来源页排除按永久 songId／sourceKey 保存，不删除仓库来源归属或改变队列 revision；实际播放该来源时先停错误输出，再由既有会话尝试替代。恢复决定不自动播放。
- 公开／账号歌单通过共同 Node 分页，Swift 传回完整 continuation，保留真实顺序与独立 occurrence；本地成员投影不成为内容证明。
- `MusicCollectionService` 保存引用及关系意图；收藏不读取无用完整成员，真正的完整播放只取得所需集合，不执行证明性双读。
- UIKit 音乐图片使用 `MusicArtworkHTTP` 的无凭据独立传输会话，由 `MeowfilmAssembly` 显式持有并注入 `MusicArtworkImages`（内部复用 `ArtworkImages` 与后台高斯模糊／推荐卡取色缓存 `MusicArtworkEffectsCache`，无全局 `.shared` 单例）；图片传输与其他业务 HTTP 分开。具体共享资源归属见下文缓存。
- `MusicArtworkURL` 保留完整查询参数。现有 NOS 超限缩略请求由共享 loader 发往实际 rendition URL，成功后仓库保存该实际引用，不把变体字节映射到原 URL。
- 播放器、胶囊、全屏与系统媒体读同一仓库封面选择；`MusicMetadataController` 和图片视图保留同曲已显示图至新资源就绪，仓库通知驱动当前资料投影。
- 酷我歌曲映射和可选封面转换在共同 Node provider；Swift 直接采用规范 musicInfo，不再持有第二份上游封面配方。
- 歌单详情仅在曲目／筛选输入变化时重建行投影；本地原位索引随真实曲目变化一次构建，筛选不逐行扫描原列表。播放高亮、收藏、权限与主题只更新可见行；菜单随歌曲、原位／筛选位置、动作目标身份和目标歌单变化重建，不因无关状态通知重新分配。非嵌入浏览页复用页头按钮和加载／空态控件，真实菜单输入变化才替换菜单，旧菜单不能跨页面目标身份执行。
- 浏览、搜索发现及结果列表使用 `MeowUI.IndexedDiffableProjection` 增量更新；搜索结果分类由 `RetainedPagesController` 保留已加载子页，以 `visibleIndices`／`setVisibleIndices(_:)` 调整分类可见性而不重建控制器。页面状态按领域的 `Equatable` 切片发布，控制器通过 `observeDistinct` 只消费实际变化。
- 首页、频道目录及内容、歌单详情、搜索发现与结果在首次空内容加载时使用复用的扫光骨架，已有内容的刷新／分页不覆盖内容。歌单骨架位于元信息之后；搜索歌曲／歌单分组独立显示并保留取消动作。骨架不触发业务读取，隐藏、后台、移出窗口及“减少动态效果”时停止扫光，恢复显示仅按当前加载状态恢复。
- 平台 API 传输层不设全局、每平台或每服务器并发槽，也不因本地请求次数直接返回限流；页面、搜索、登录和反馈各自维护有效意图、去重、取消与收尾，真实上游 429／验证错误仍如实呈现。
- 歌词缓存合并同录音在途读取，各队列 occurrence 独立取消并重绑定；页面／收藏读取、酷狗请求、FM source 和播放恢复不以活动任务数拒绝新有效意图。取消的旧执行仍追踪到实际完成，不能回写当前目标身份。
- 受控媒体读取不设总任务、每 host、每 asset 或本地 HLS 连接／listener 次数门槛；URLSession 沿用系统连接管理。非 HLS 音频统一经 `PlaybackHTTPStreamInput` 以单缓冲水位（256 KiB 暂停 / 128 KiB 恢复）回压，支持开放式与分块 `206` 及 `200 OK` 顺序流，支持局域网与标准重定向（最多 10 次）透传调用方请求头快照与 Basic userinfo，跳过传输自管头，按总长度核对表示一致性；分片和附属流不设全局字节或总长度配额。音频文件缓存保留实际磁盘字节预算和同 key 去重，不以 fill 数拒绝。
- 播放候选按已声明且启用的质量排序并去重，不设源数量或尝试次数截断；同一 provider 的当前质量请求串行，其他 provider 不受全局槽限制。登录单飞／短信发送冷却、播放 attempt 身份防重及同步未知提交围栏各有真实作用域，不充当网络额度；未知提交不能自动重发。
- 歌曲持久模型归 `MusicSongService`，保存永久 UUID songId、当前资料、选定封面及各平台 `sources/sourceKey/musicInfo`；结构化歌手资料保留至索引消费者。

## 当前持久数据与服务契约

`MusicNativeApplication` 装配的各领域服务与 Store 显式借用 App 的永久 `SQLiteDatabase`（Application Support 下 `meowfilm/storage-v1/meowfilm-data.sqlite3`），可重建缓存（首页快照、来源发现、展示资源、音频缓存、调色板、高潮缓存）使用物理分离的缓存库 `meowfilm/storage-v1/meowfilm-cache.sqlite3`。Swift（`MeowStorage`）与内嵌 Node 的 `MeowStorageNative.framework` 同时链接锁定的 `MeowSQLite.framework`；不使用系统 sqlite3。`music_songs` 保存类型化单曲资料及统一录音匹配键 `match_key`，`music_song_sources` 与子关系保存唯一 sourceKey、永久歌曲归属、原有顺序和来源 musicInfo，`music_play_contexts` 对队列、历史与相似推荐的播放上下文做内容寻址去重。已登记来源先查唯一来源索引，只有未知来源才按既定录音算法查候选；永久 UUID、酷狗变体、固定基准时长和来源不重绑规则不变。

library／queue／history／playback／feedback／fmSelections／catalogSource 控制状态分别保存在永久库的纯强类型关系中（全服务链路零 `MJ`、零整区文档翻译壳、零写入前整表回读 Diff；播放反馈设置、FM 选择、录音排除与译文/位置状态分别落至 `music_feedback_platforms`、`ios_music_fm_selections`、`music_source_exclusions`（`source_key` 定位录音）与 `ios_music_playback_state`），不存控制 JSON。歌曲、来源和实际变化的控制关系由各自聚合 revision CAS 进入短 SQLite WAL 事务。只读与重复采用不写行，不重建全库索引；K 条资料变化只读取／验证／维护相关记录。显式整库封面策略重选才枚举歌曲。候选只在本事务内可见，失败或提交前取消由 SQLite WAL 事务天然回滚。

队列条目持久为 `{id,songId,context_id}`，播放历史和集合也保存永久引用。`MusicSongService.readSongs(_:)` 与返回 `AsyncStream<Set<String>>` 的 `songChanges()` 供当前播放器、历史、集合、浏览和搜索按当前引用的交集更新；单批缓冲合并未消费 ID，不遗漏较早更新。歌曲通知与订阅结束在 observer 锁外执行，关闭后建立的订阅立即结束。`MusicCollectionService` 只读取集合引用并以捕获的 revision 提交成员增删，收藏状态不持有完整歌曲资料。实际事务提交后才发布变化，资料更新不修改 queue revision 或媒体位置。文件和 WAL 由 SQLite 管理，永久库采用 WAL / FULL synchronous / foreign_keys，缓存库采用 WAL / NORMAL synchronous / foreign_keys；音乐 owner 排空后释放借用，App 在全部 owner 和 Node 排空后关闭双库。

歌曲、偏好、排除、首页快照与高潮缓存的非 actor 公开存储入口通过 SQLite 异步读写队列执行，主线程只等待结果。领域 actor 内部通过同一连接级实现的同步入口维持短事务期间的原子流程。官方音频 URL 缓存仅在 package 内开放同步存储入口，由 `MusicOfficialAudioClient` 私有持有并在 actor 隔离下调用。队列控制器持有按 songId 索引的只读歌曲投影，并随队列回执与歌曲变化增量更新；同步展示属性只消费该投影。播放反馈开关由 `MusicFeedbackService` 协调偏好提交、反馈 worker 排空与远端会话释放。

控制状态加载只核对数据库结构与提交身份，不验证未消费 area。实际集合、队列、同步及设置读取／操作在对应边界校验；普通事务只对新增关系查询真实歌曲，保留未消费字段。

仅保存公开图片 URL 与来源选择信息，图片字节／解码资源仍由独立 URL 图片缓存拥有，不写入永久歌曲数据库。图片原始字节仍使用文件，图片索引、在线歌词与高潮缓存统一接入缓存库 `meowfilm-cache.sqlite3`（`cached_images`、`cached_music_lyrics*`、`cached_music_chorus`）。新库只接受当前 `user_version = 1` SQLite schema，未知／损坏库失败，旧 JSON 不探测、读取、转换、回退或自动删除。

冷读不遍历证明所有歌曲源、队列、同步 fence、历史和设置；局部写入保留未消费记录及扩展字段。集合列表按可展示的独立行读取；真正打开或编辑时核对所选唯一身份、revision、歌曲引用和排序成员集。歌曲登记对实际采用的来源确认唯一永久 owner，不能由重复 sourceKey 选首项覆盖。UI 不重复校验整批数量或 count 镜像，页面绑定、编辑 ticket 和实际提交回执继续约束迟到结果。局部集合编辑只更新自动同步意图所需字段，不解码或重写无关 fence。

歌曲、来源及 musicInfo 的合法扩展字段按记录保留，精确数字不经 Double 舍入；采用新观察时仍按现行 primary／authoritative 规则更新，不改变永久 ID、来源归属或固定时长基准。凭据和瞬态播放字段继续由既有 durable 清理排除，不属于可持久扩展数据。

原生账号推荐、分页及队列交接直接使用 `RuntimeValue`／`RuntimeJSON`；音乐原生服务全链路采用纯强类型 Swift 领域模型（`MusicSong`、`MusicQueueState` 与各领域值类型）与定点 SQL Store，仅在外部平台/脚本 `musicInfo` wire 边界由 `MusicWireCodec` 与 `SQLiteTreeValue` 互转。不再经 `JSONValue`／`Double` 中转未消费材料，不可精确表示的数字保留原始数值 token，成员键保留 UTF-8 身份。真实 count／位置只接纳可表示的数值，可选展示 count 无法消费时为未知；媒体期限无法消费时不能退成无限期地址。

同步 ledger 采用强类型 `MusicSyncLedger`，由 `MusicSyncStore` 按增量变更写入对应 `ios_music_sync_*` 表行；仍保留的 fence 按 mutation ID、选择项按平台更新，不因删除前项而把扩展移到另一目标。纯排序同步在实际派发前核对绑定账号、唯一目标、远端成员和消费的 occurrence→歌曲映射。

当前首页文档为 `music.home.display.v1`（存于缓存库 `ios_music_home_*`）；歌曲／榜单预览保存永久引用，恢复不把旧展示资料写回仓库。当前来源观察使用 `music.source-checks.v1`（存于缓存库 `ios_music_source_discovery*`，无跨库外键），只保存查询状态／sourceKeys／observations，不持久另一份歌曲。全新空数据启动，当前格式正常保存重载，不扫描、迁移、兼容或自动删除旧数据。

目录以固定 `sections/layout` 投影当前 items 与 tabs，不依据成员重新分类。缺少卡片身份、count、预览等字段只影响对应材料；歌曲无法采用不删除父卡，section 错误与已返回内容分别保留，不以根结构或非空全坏条件拒绝普通内容。详情 sourcePositions 只转换实际歌曲对应位置，未使用尾项不参与判断。非法 JSON、通信、账号与实际存储失败仍明确报告。

`MusicNativeApplication` 显式装配领域 owner：`MusicSongService` 管理歌曲，`MusicPreferencesService` 管理播放／搜索／元数据偏好，`MusicCollectionService` 管理曲库，`MusicLibrarySyncService` 管理同步，`MusicQueueService` 与 `MusicHistoryService` 分别管理队列和历史，`MusicRecommendationService` 管理推荐会话。`MusicCatalogService` 编排目录与搜索，`MusicSourceResolver` 管理选源，`MusicLyricService` 管理歌词，`MusicOfficialAudioClient` 管理官方音频及副歌访问，`MusicFeedbackService` 管理真实反馈。界面通过 `MusicFeature` 的窄控制器消费这些服务，媒体输出归 `MeowPlayback.MusicPlaybackCoordinator`，封面与呈现元数据归 `MusicMetadataController`。

## 原生播放反馈事实与生命周期

双端共同语义见[真实播放反馈](../common/music/playback-feedback.md)。

`MusicPlaybackController.onPlayback(_:)` 在原生 owner、resource、native attempt、录音时长及文件／账号授权核对后，把不可变 `PlaybackEvent` 交给 `MusicPlaybackFeedbackConsumer`。事件携带原生捕获的单调观测时间、Unix 发生时间、实际 rate 和连续性边界；URL 解析、预加载、恢复位置、展示快照及本地历史记账都不是远端播放开始。

`MusicFeedbackService` 对同一听音 occurrence 只计算一次连续媒体区间，再向符合可靠录音映射、独立开关和有效账号的平台分发。`listened` 是实际听音秒数，`mediaListened` 是媒体进展秒数；暂停、缓冲、seek 和不可信采样不补时间，倍速分别计量。无固定采样间隔或累计听音截断。账号准入前的进展不倒补，准入后的真实进展不会因等待 start ACK 丢失；未知曲长不阻断不要求曲长的平台。酷狗既有正曲长／最低 rate 要求仍属于其平台边界。

同 occurrence、可信录音的成功 URL／脚本／音质交接保留 instance、累计与重复防护，只打断原生连续区间；准备失败不退休旧听音。真正切歌、同曲的不同队列项及自然结束后的重播建立新 instance。已知错源立即停止输出并调用 `MusicFeedbackService.rejectPlaybackFeedback(attemptID:)`，不将其累计交给替代音频。可恢复媒体失败标记为不可用，只有最终耗尽才结束为 `exception`。

反馈准入在前序本地事实之后，本次本地记账在本次反馈准入之后，两者都不等待网络回执。普通结束冻结最后真实事实；已 dispatch 的 start 获明确成功后可配对冻结 end，不能更新新遍；未知结果不自动重放。`MusicFeedbackService.finishCurrent(reason:)` 结束当前听音，结束原因保留 `playend`／`interrupt`／`exception`／`ui`。

普通切歌先保留已准入旧遍的排队事实，排空后冻结旧 end，再准入新遍；退休期间不再为旧遍新增平台准入，未准入的 queued start 丢弃。错源、账号／访问撤销仍立即拒绝，不等待排队事实，也不借新队列身份结算旧遍。

正常关闭先同步调用模型 `prepareForClose()`，封住新播放操作与反馈物理发送，在原 owner／candidate 下停止并排空音频输出后再释放播放所有权，避免残留尾音；`close()` 的并发调用共享同一本地 drain，排空已接收事实并冻结 `interrupt`（用户主动切歌为 `ui`），再退休队列及来源 grant。App shutdown 等 `MusicFeature.close()` 排空事实及界面拥有的资源后，再关闭 `MusicNativeApplication`、账号客户端和其余资源；服务只等待本地账号准入／持久登记，网易安全未发交给账号 owner 保留，不等待网络 ACK。已发送但结果未知的事件及依赖它的 end 丢弃，不被普通 lease 释放恢复或转交新账号。

来源 proof 只负责准入时的 occurrence／录音／来源真实性。准入后由独立 `MusicQueueAuthorization` 围栏原账号及设置目标身份，正常关闭推荐读取 lease 不抹掉已捕获来源；账号退出／切换、访问撤销及设置 CAS 撤销仍取消旧反馈，不能转交新账号。lease 释放一次，取消的物理 worker 仍追踪到实际完成。QQ 的 `registered` 仍是本地登记，不冒充远端 start ACK；酷狗由 Node 执行现有固定配方及真实回执，原生保留授权与 session 释放。

共同 Node 配方负责最终 wire 与平台确认，原生 adapter／outbox 负责授权交接及待发归属；共用事实层不存凭据或持久待发，不推断网易字段、设备或页面环境。事实与请求成功不代表云端排行刷新、听歌次数或推荐模型已经生效。

### 网易协议与有限待发

平台编码、传输及精确文件 ACK 由共同 Node `feedback.upload` 与 `playback-log.mjs` 执行，规则见[真实播放反馈](../common/music/playback-feedback.md)。`MusicFeedbackService` 直接调用 `MusicPlatformClient.request` 提交中性 events，不保留 Swift NCBL／Zstd／平台 HTTP 实现。只有真实 confirmed 回执算确认；notSent、rejected 和 unknown 分别处理，不从页面取消或普通网络异常推断回滚。

`MusicFeedbackService` 持有 `MusicNeteaseFeedbackOutbox`，借用 App 永久 SQLite 数据库并独占 `ios_music_feedback_outbox` 关系。该安全待发与 URL／展示缓存分库，只读写当前格式，不读取或导入历史队列。不按事件数量截断；继续保留 7 天时效，并清除没有起始确认或待发起始事件的结束事件。

持久项存于 `ios_music_feedback_outbox`，只保存必要事实、原时间与原账号 scope，不保存 Cookie、token、媒体 URL 或 live proof。发送前先写 inflight，start 确认后才发 end；未知 start 及依赖 end 不重放。只有 Node 明确 notSent 才恢复安全 pending，坏 ACK、取消及已发送未知不自动重试。

设置撤销、登出和换号取消并清相应授权；正常关闭保留安全未发，真实物理 cleanup 仍由账号／反馈 owner 收束。

## 平台客户端上下文

`MeowfilmResources`／`MeowfilmAssembly` 注入一个 actor `MusicPlatformClient`。客户端经 `.musicPlatform` 调共同 `request/session.update`，请求使用当前已发布的 scope／userId／cookie 会话，原生账号安全保存后发布。旧 Swift 分平台 HTTP、Clients／Transport、客户端设备文档和专有 crypto 已由共同 Node 配方替代。

Node 保管匿名设备及 prepare；Swift 账号 owner 保留明文 SQLite typed fields、credential lease 与最终撤销。候选认证和外部文件经当前 Node account ports 交接。实际 publication／close 仍等待物理工作，不把页面取消当作写回滚。

## 设置保存与本地持久化

外观、音乐搜索偏好、音质、官方源、metadata、首页来源、播放反馈、自动同步选择与账号凭据均由对应原生 owner 保存在共享 SQLite typed rows/relations 中，具体保护见[本地存储](storage.md)。这些存储入口为进程内 SQLite 事务，不通过运行器，本地设置保存回执不等待歌词读取、账号绑定或后续同步。账号资料补全和真实同步仍是各自 owner 的在线业务；音乐脚本的安装、来源及执行仍归运行器，不迁入这份原生设置。配置与执行的共同边界见[设置存储契约](../common/settings-storage.md)。

已提交的保存请求不因离页取消，关闭页面只撤销页面发布资格。离页后以未知结果或异常结算时，经注入的 `PageNoticeHost` 向全局顶栏 `PageNoticeBannerView` 发布 `PageNoticeItem(..., persistent: true)`，使用稳定 key `music.settings.<item>`（如 `quality`、`metadata`、`homeSource`、`search`、`sources`、`exclusions`、`lockLyric`）。提示持续显示，不自动收起，直到用户手动关闭，或同项后续明确保存成功调用 `clearNotice(key:)` 清除对应提示。打开页面、普通读取或其他设置保存成功不清除它；未知结果不自动重试。共同 `COMMIT_UNKNOWN` 语义见[设置保存回执](../common/music/settings-receipts.md)。

播放偏好由 `MusicPreferencesService` 提交，`MusicQueueController` 回读已提交状态；`MusicMetadataController` 负责活跃歌曲的歌词与封面刷新，设置保存不等待在线资料读取。禁用歌词使旧结果失效；歌词读取、缓存及关闭时的取消／实际排空仍由元数据 owner 管理。

`saveAutomaticLibrarySync` 在原生 CAS 后返回 `MusicAutomaticLibrarySyncSaveResult`：已提交的 `preferences` 与独立的 `synchronization: Task<Result<MusicLibrarySyncState, MusicServiceError>, Never>`。`MusicLibrarySyncViewModel` 的设置回执与 `busy` 只随本地提交结算，另行观察同步句柄；仅当前页面目标身份与偏好 revision 仍匹配时发布业务状态／错误并调用原 `onLibraryChanged`。页面离开只停止该观察，不取消已接受的同步，也不向失效页面发布迟到错误。

`MusicLibrarySyncService` 持有已接受同步动作的授权，仍立即调度账号绑定和一轮真实同步；同步失败不撤销已保存偏好。新保存撤销旧工作，其业务阶段等待旧工作实际排空后再按当前授权及 revision 执行，不执行被替代的旧意图，也不新增离线重试队列。`close` 及显式取消同步句柄立即撤销业务授权；服务负责实际排空，包括尚在账号绑定、尚未建立同步 engine run 的工作，完成后才清理授权与任务登记。

## 缓存

共同归属、清理和换图规则见[共享图片与展示资源](../common/music/presentation-resources.md)。三域图片（影视、音乐、小说）统一由 `MeowStorage.SQLiteArtworkByteCache` 持有：图片原始字节保存在应用数据根单层 `resources-v1/artwork/`（经 `RawResourceDirectory` 管理），索引保存在缓存库 `meowfilm-cache.sqlite3` 的共享强类型表 `cached_images`；`MusicNativePresentationCache` 仅负责在线歌词缓存（`cached_music_lyrics`、`cached_music_lyric_lines` 含共享音译列 `romanization` 与 `cached_music_lyric_words`，保留 `source_key`，不包含图片）；不探测、迁移或自动删除旧缓存。

首用写盘时按当前 SQLite 索引执行一次孤立文件恢复，清扫未引用或中断的临时文件。在线歌词保留 30 天 TTL（单条歌词上限 `1 MiB`，取消图文混合 `128 MiB` 预算）；`SQLiteArtworkByteCache` 不设固定 30 天 TTL，默认 `0`（不限制），支持通过「通用 → 缓存管理」配置的字节上限对 `cached_images` 执行全局 LRU 淘汰（单图落盘上限 `4 MiB`）。普通显示读取不续期，实际播放仅刷新当前歌曲歌词 `updated_at_ms`，同值或更早的播放时间不写库。单条丢失／损坏自动自愈并视为本条未命中，临时存储失败仍可恢复；图片写盘失败不逆转已成功解码的网络结果。

图片磁盘文件读写、原子替换与清理均在 SQLite 事务外执行；普通图片传输与编码输入解码不设该总字节配额，较大完整图片仍可显示但不进入内存图片缓存或磁盘字节缓存；图片内存仍为 24 MiB／128 项，ImageIO 缩略与完整容器尾部校验（PNG/JPEG/GIF/WebP）生效，坏缓存字节自动剔除并回源。定向清理在等待 actor I/O 前撤销对应 revision，显式清空向调用方传播真实失败；歌词实际读取和写入受 `MusicQueueAuthorization.perform` 保护。普通业务文档的 CAS／fsync 不因此改变。

`SingleFlightImageStore` 与 `ArtworkImages` 不设客户端 4 并发排队槽限制，仅保留同资源键单飞合并。离页、滚出或切换 URL 时仅解绑本地 UI 等待者，不取消已在途的上游图片下载，让其完成解码并写入内存与 `SQLiteArtworkByteCache`；仅显式清空缓存、重置或关闭实例时物理取消并等待在途任务排空。同键继任不与退役执行重叠，已显示图片与页面内容数量不受执行槽限制。

`MusicNativeAccountURLCache` 是可重建的地址缓存：单条不可解码或过期只导致该项未命中，健康兄弟继续可读；坏文档不把后续健康写入永久禁用。磁盘读写失败仍不冒充持久成功，缓存内当前可用地址可继续服务播放。账号 scope、实际媒体 URL、期限与迟到失败不能淘汰新地址的判断保持在各自消费处。

`NativeMusicAudioFileCache.preparePlayback` 继续提供从起点增长的顺序文件，受控音频字节输入的读取／seek 不改变下载位置，并通过 Active Read Lease 在播放持有期间延后回收删除，确保在播音频不被淘汰或清理打断。未完结的 `.part` 下载属于流式媒体长连接：暂停保持下载，仅切歌／换源／视频抢占／应用退出重置立即关闭并清理未完成流；账号登录／退出／刷新、设置导入、脚本启停／删除与用户清缓存不打断正在播放的音乐，进行中的活动 `.part` 流从待提交索引脱离并保留临时文件继续供流至读取方结束，不再写入 SQLite 索引。音频本身沿原 256 MiB／30 天预算，由 `MeowfilmAssembly` 独占关闭生命周期；账号切换／登出同步清理官方音频索引、URL、高潮与首页快照缓存。实际播放调用展示资源续期；单音频淘汰不删共享图／健康歌词，显式音乐缓存清理覆盖在线歌词、音频等可重建音乐缓存，保留全局图片字节、索引与三域内存图片缓存。音乐业务文档不设人为字节配额，CAS 保留。

播放与缓存完整解码共用[独立音乐核心](music-audio-core.md)。`NativeMusicAudioCacheInspector` 保留源结构、AudioFile 元数据及每个编码包的完整性核对，再通过注入的 `MeowContracts.AudioFileValidating` 消耗全部 PCM 至实际 EOF。装配根提供 `MeowAudio.AudioFileValidator`，内部使用 `AudioDecoder.validateToEOF()`；`MeowMusicPlatform` 不依赖 `MeowAudio`。`AudioFileValidationResult` 的真实 `decodedSourceFrames` 保存为 `ios_music_audio_files.decoded_frames`，损坏或截断文件拒绝转正为 `.audio`。校验不创建输出，不把重采样后的 float 精度冒充源位深。

音频文件缓存与统一图片目录均位于应用数据根 `resources-v1/` 下（音频为 `resources-v1/music-audio`，统一图片为 `resources-v1/artwork`），目录与缓存文件均设置 `isExcludedFromBackup = true`（不进 iCloud 备份），采用同目录临时文件写入 `fsync` 后原子 `rename` 发布，启动时自动清扫未完成临时文件与孤立残留；HTTP 缓存传输接受合法 HTTP／HTTPS 媒体地址并在重定向中保留调用方请求头（不硬编码窄域名白名单或强制 HTTPS），同时保留单文件 256 MiB 上限与真实 EOF 核对。

清理先撤销资源 revision，晚在途不回填；正常重绑不续期。

## 搜索发现

- 全局搜索复用本页和结果分页外壳；App 通过中性 `SearchResultCategory` 注入影视／小说独立分类并装配音乐／影视／小说三个目标，入口、路由及分类联动遵守[共同搜索契约](../common/film/search.md)。音乐提交进入在线综合，不受进入前曲库或旧结果分类影响；音乐三个分类不触发附加业务取数，普通渲染不覆盖手选目标，切目标保留输入且不自动提交。端侧类型及接通边界见[影视](film-search.md)与[小说](novel.md)，歌曲／歌单算法不依赖附加业务。
- 本地历史按完整 UTF-8 关键词身份去重置顶，不按数量截断，重新打开保留全部关键词。历史胶囊默认折叠一行，按实际宽度显示展开控件；猜你喜欢最多两列三行，只轮换已加载热词，不读取默认搜索词或个性化推荐。
- `MusicCatalogService` 通过共同 Node searchDiscovery 请求取得所选 hot／charts 目标；Swift 只投影热词、真实 needPlay、榜单摘要和目标级失败。
- 词池／目录的 API 结果缓存归 Node，原生页面 owner 仅保留本端展示和访问目标身份，不保存第二份平台可信上下文。
- 每张音乐卡的成员区域与横纵滚动及安全区后的真实可用视口相交，才准入缺少的成员读取。只有标题露出不读成员；页面至多串行执行一个成员页读取。布局、主题和本地操作不刷新成功内容，失败也不因布局或返回自动重试。
- 成员复用 `MusicCatalogService.publicDetail` 的首页，返回 `MusicSong` 的原生 ID、已知时的绝对零基源位置和可操作歌曲。原生 owner 保留整页；搜索的排名投影与紧凑播放队列下标分离，不补造缺失的源位置。
- 已取得榜单成员直接采用入库；必要缺项补读和拆批由 Node 执行，Swift 不要求 head／完整队列快照一致。
- 上游 JSON、长整数和只消费字段的转换在共同 Node 完成；Swift 的自有文档与通用 RuntimeValue 解码不重新遍历未消费的上游对象。
- 成员播放直接消费当前已知歌曲和本次实际索引，不注册证明性旧 handle 或比较旧快照／来源数组。
- 热搜榜播放按钮依规范 needPlay 和现有能力显示；显式点击交共同 hot playback 配方，原生消费本次实际歌曲，不要求与旧关键词逐位置等量。
- 被结果页覆盖时保留内容及横滑／历史状态，不取消已准入展示读取，但停止新屏外需求。隐藏期间范围变化立即清空并撤销发布资格，不重读；再次可见只加载当前所需。移出导航栈后取消等待，迟到结果不能恢复内容或播放意图。
- 展示只读取当前目标所需词池／摘要和可见榜单成员，明确热搜播放另走对应操作；缓存／在途命中不重复物理读取。

## 来源与许可

第三方改编来源、许可与必要声明见[许可来源说明](../../LICENSES/NOTICE.md)。源码中的 SPDX 与作者声明随对应实现保留。

- 全屏歌词使用独立语义颜色，按实际浅色渐变、24% 封面及选中表面合成边界保证普通歌词／译文对比至少 4.5:1，当前行／真实逐字用更强前景；主题渐变不重建列表或时基。
- iOS 显式继续播放在系统中断没有 ended 通知时也提交真实音频会话激活；激活成功才解除中断，失败保留同媒体、位置与可重试暂停状态。系统自动恢复仍依赖 shouldResume，迟到 ended 不撤销新用户请求。App 正常执行或系统允许后台运行期间，暂停不主动停止当前下载；不承诺系统挂起／终止后持续下载。

## 首页、搜索与播放状态

音乐首页页头左侧频道图标进入频道页，初始频道为“精选”，并保存最近选择；频道页页头按频道选择器、频道标签、搜索入口排列。Library 的三个子页均以固定齿轮按钮进入设置。网易云游客态通过匿名 `MUSIC_A` 会话读取首页；首页显式刷新结果传播到首页展示。MGC 歌单卡片标题及封面与详情使用同一歌单身份和展示资料。

非 FM 播放队列与历史歌曲持久化，恢复时清除已无歌曲实体的队列孤儿；FM 漫游队列不作冷启动恢复。队列歌曲行展示封面、暗色遮罩与共享 `PlayingBarsView` 动态播放指示，并在进入或切换曲目时自动滚动居中当前在播行，队列面板底部不设播放模式按钮。FM 在后台预取队尾，当前失败或试听曲不阻断可继续的队列推进。搜索滚动到底部自动分页，不显示“加载更多”或“取消”按钮；搜索结果文本移除上游 HTML 高亮标签。按平台搜索与解析限流施加短冷却，目录未提供时从实际解码结果回填时长。渐进音频缓存可消费 HTTP 206 Range 响应以支持随机 seek。

首页入口卡采用单行标题与单行副标题；排行榜小卡的播放按钮按卡片尺寸等比缩放。进入搜索发现页即加载榜单，不依赖滚动触发；搜索域切换器以图标、当前范围和 chevron 组成统一锚点控件。搜索结果使用下划线标签栏、收紧的 Tab 间距与圆形全部播放操作；搜索空结果加载中在内容区居中显示转圈，不呈现底部「加载中」文字，已有结果继续加载时仅在列表尾部显示转圈。播放中的结果在标题后显示共享动态竖条指示，不另显示尾随播放按钮。

歌单详情封面叠加共享播放竖条指示，全部播放使用主题强调色圆形按钮。匹配与取源期间的播放提交及切换保持非阻塞，不禁用页面其他曲目操作。胶囊、卡片及完整播放器在准备中使用转圈状态；切换媒体时进度时钟归零，直到新媒体状态到达。首页卡片的播放展开绑定具体 `occurrenceID`，不同播放实例不会沿用旧展开状态。

星光唱片在盘面绘制发光白色星点，并以玻璃环衬托盘面；材质仅作用于唱片外观，不改变封面身份或应用整体配色。
