# iOS 影视搜索

## 装配与类型

业务规则、分页和数据交接的唯一契约见[共同影视搜索契约](../common/film/search.md)，Node 整合程序见[共享搜索程序](../../packages/film-search/README.md)。本端没有 Swift 清洗、季集识别、评分或聚合算法，也不装载客户端 JS 引擎。

- `MeowfilmAssembly.filmSearch` 装配 `FilmSearchService`，借用既有 `FilmSourceService` 与 App runtime；`FilmSearchTransport` 固定同一个 runtime epoch。`film.search.open` 只传 `{query}`，运行器内部通过 `film.video-sources` 与 `cat.sources` 原生设置块解析启用且允许搜索的站点、排序与聚合封面选项。只切换聚合图片来源时，运行器在当前会话重算卡片封面并保留已得结果；来源换代、禁用、搜索资格、排序或其他来源配置变化撤销旧会话的 UI 发布资格，不擅自重搜。
- `FilmSearchSession` 只持有 Node 身份、`FilmSearchSnapshot` 展示与控制状态、订阅及消费者生命周期。分页游标、成功页、TMDB 回退、规则快照、两模式顺序和成员关系全由 Node 管理；原生不复制或解析未消费的 `round`。快照仅以 `snapshot.sequence` 排序，不提供重复 revision 字段，沿 `/v1/film/events/{sessionId}` 接收完整 `cards`／`rawCards`；不从原始页重算卡片。`search.command more` 分页，切换模式不请求。成功空、通道失败、不可用和取消分别展示；SSE 断开保留已得卡片并显示错误，不自动退避重连；显式重试用同 session 的 `search.snapshot` 和新订阅，不重发 `open`。
- `cancel()` 同步撤销旧 SSE／在途回执的 UI 发布资格、结束本地 loading，再串行发送 `stop`；不取消 Node 已接纳的内容 producer。stop 回执只接纳 sequence、通道、loading、hasMore 等控制状态，保留已有聚合与原始卡片展示；即使 open 或 SSE 晚到后 stop 返回了新卡，也要等明确 resume 才重新发布。保留真实 session ID 供停止、恢复和释放。同词按精确 UTF-8 查询复用当前或调用方持有的会话，只发 `resume`，不重取已成功页。新词停止旧会话；Service 弱跟踪仍由导航持有的会话，消费者释放时排空已接纳 open 并向其真实 ID 发送 `release`。搜索关闭不关闭共享 runtime。
- 元数据搜索、详情缓存、原时间、revision 与完整度统一由 Node `film.playback.v1` 在进程内管理；`FilmTMDBService` 仅读写原生 SQLite TMDB 设置并经 `RuntimeHTTPClient` 读取相对元数据图片引用，不直接调度上游元数据查询。`FilmSearchContext` 按所选卡片 `id` 的精确 UTF-8 在当前 `snapshot` 中解析最新 `FilmSearchCard`，`FilmSearchContext.detail` 直接将卡片轻量 `FilmEntry` 的 `poster` 与 `backdrop` 投影为初始详情展示，不发起额外请求。
- `MeowfilmSearchComposition` 在应用层协调两个业务，将影视 `FilmSearchResultsContent` 注入既有 `MusicSearchViewController`／结果分页容器。`MeowUI.SearchTargetOption`、`SearchResultCategory`、`SearchResultContent` 只定义中性输入和内容生命周期；音乐算法不导入影视。页头、历史和四分类沿用既有搜索页。影视结果只是无页头的内容控制器，复用 `MeowUI.PosterCatalogCell`，搜索补文本角标和来源／聚合／类型标签；首页默认配置和评分语义不变。
- `MeowfilmCoordinator.showFilmSearchResult` 将 `FilmSearchContext` 交给 `FilmPlaybackModel` 和 `FilmDetailViewController`，正式播放进入 `FilmPlayerViewController`，不旁路到裸 URL 播放器。`FilmSearchCard` 携带稳定 `id` 与轻量 `FilmEntry`（`targetId = "work:<sessionKey>"`、`keyword` 及可选 `tmdb`／`douban`／`siteEntry`／`seasonHint`）；`FilmSearchContext.playbackRequest()` 直接提交最新卡片 `entry` 与可选活跃 `searchReference: {sessionId, selectionId}`，由运行器内部完成同词游标、组成员及跨词附加展示衔接。共同身份与交接规则见[影视搜索契约](../common/film/search.md#搜索到播放详情的交接)。

原始列表为工具行右侧开关，TMDB 加载／失败／不可用状态在其左边；手机沿现有窄屏工具行布局，不把所有音乐分页标签挤到一行。切换只改同一 session 的展示模式和独立滚动位置；TMDB 失败可用“重试”继续原会话。

`FilmSearchResultsContent` 将卡片稳定 `id` 的精确 UTF-8 作为 `UICollectionViewDiffableDataSource` 条目身份，不以代表项或规范等价字符串合并作品，且不启用差异过渡动画：展示字段不变不提交 diff，身份顺序不变时仅 `reconfigure` 实际变化项；选择引用仍更新到当前完整卡片。完整卡片未变的状态快照不重新映射展示内容，内容变化时复用未变项的投影；错误通知只更新状态，成功快照不会重复发布已为空的错误。`UICollectionView` 按容器有效宽度直接确定三列网格尺寸并管理 cell 回收；海报仅对已实现可见单元发起读取，滑出后保留当前页面资源，页面隐藏停止新请求，已在途图片自然完成并写入缓存，恢复可见时复用已取得资源，`PosterCatalogCell` 在同一卡片稳定身份更换封面地址时保留已显示图像直至新图解码就绪后替换。

`FilmSearchSession` 保留已取得快照，`retainingDisplay`／`retainingLoadingDisplay`
使停止及恢复加载／失败状态不清空已有卡片。App runtime 就绪后，
当前可见内容通过 `runtimeDidBecomeAvailable` 排空旧订阅并重新绑定读取；同一存活会话的
SSE 重连仍走 snapshot／观察，旧会话失效才新建搜索执行。新执行不改变未变卡片业务身份，
旧 reference 不跨 epoch 复活；展示／执行共同边界见[页面契约](../common/pages/data-requests.md#展示与执行生命周期)。

分类高亮沿用分页滑动插值，使用文字下方独立居中的 20×3 短横线，不改变按钮和文字布局。搜索卡片直接显示 Node 的 `textBadge`／`siteLabel`：海报右上角为橙色白字圆角角标，内缩 8、最大海报宽度 70%；标题下的来源／聚合／电影／剧集为居中浅底描边标签，深色模式沿服务器配色调整。两者长值单行省略、空值隐藏，标题仍保留 iOS 两行及原按压效果，搜索不显示评分；首页三张加第四张边缘及仅标题展示不变。

## 真实 TMDB 接线

HTTP／设置／图片的唯一协议见[元数据运行器](../runtime/metadata-data.md)，本端不复制其上游路由规则。`apps/ios/runtime/entries/aggregate.mjs` 保留现有 dataRoot 和 Cat 目录布局，显式装配 music／cat／source／pan／tmdb／douban／film／netease／music-platform 九模块。`RuntimePayload` 校验载荷身份和入口，App launcher 通过真实 describe 按 ID 核对所依赖模块的唯一身份、版本和 contract，见[公共 HTTP 契约](../runtime/runtime-bridge.md)；运行器由正式 entry 构造九模块。

TMDB 的 `/3/search/multi`（`page=1`、`w500`）与 `/3/{movie|tv}/{id}`（`original`、`append_to_response=credits,similar,images`，与智能播放完整详情同键）请求及查询回退均由运行器 `film.playback.v1` 从当前配置补全语言／地区／成人选项后执行，不请求 configuration。空凭据允许代理端认证，错误按运行器回执保留。`FilmTMDBService` 直接经 `FilmSettingsRepository` 读写原生 SQLite 类型行并通知当前运行器；只有成功保存使旧查询及 Node 详情缓存失效，下次显式同词创建新会话，已打开详情保留原展示数据。

`RuntimeHTTPClient.metadataImageURL` 保留合法 `/v1/tmdb/images/...` 或 `/v1/douban/images/...` 相对 URL；`MeowfilmAssembly.filmImages` 以该 URL 作为既有 `ArtworkImages` 的唯一缓存键，读时才通过 `readMetadataImage` 加入当前 endpoint／独立 request ID，不需要会话访问凭据，并按准确 provider 核对回执。编码数据不设传输／解码输入字节配额，完整结束后再交给 ImageIO 生成最长边不超过 1024 的缩略图；超过 4 MiB 的图片可显示但不进入共享图片缓存；这不等同于独立的原图像素或解码峰值内存上限。解码后容器和指定图片状态都必须完整，部分可解码图也不缓存。相对图片引用协议拒绝绝对、网络路径、穿越及 redirect，不限制运行器 endpoint 的域名或地址。502 模块错误、断流、错 ID、取消／关闭不能返回成功图片；离页、滚动回收或换图不取消已发出的图片短请求；owner 关闭时等待真实 URLSession task 以 didComplete 结算并排空 session。普通外部图片仍由 `FilmHTTP.readArtwork` 的独立通道读取，上游 metadata API 凭据不会进入该通道。

## 验证边界

搜索会话、SSE 推送、跨查询详情缓存、TMDB 设置与图片加载以及关闭排空均通过真实 App `--debug` 模式验证（详见[Debug 模式](debug-mode.md)）；静态边界、Swift 编译、Simulator 构建与签名校验使用 `bash scripts/verify-native.sh`。构建、本地 `--debug` 观察与真实公网账号／代理及播放验收应分别记录，不能互相替代；智能匹配、正式媒体与后台／PiP 契约另见[影视会话](../runtime/film-playback.md)。
