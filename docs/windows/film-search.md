# Windows 影视搜索

聚合、分页、身份与交接以[共同搜索契约](../common/film/search.md)为唯一来源。本文件描述 WinUI 消费者与装配；播放页面见[影视播放页](film-playback.md)。

## 类型与装配

App 只有一个 `SearchResultsPage`，承载音乐与影视分类。`FilmSearchService` 固定借用一个 `RuntimeConnection`，调用 `film.search.open/snapshot/command/release` 并订阅 `/v1/film/events/{sessionId}`。运行器从 `film.video-sources/cat.sources` 读取来源与封面选项；原生不传 sources、安装代次或缓存 seed，也不执行 JS／正则或重新排序。

正式 entry 装配九模块，影视消费者使用 `film.playback.v1`，运行器缺失／方法缺失明确失败。`FilmMetadataService` 读写原生 TMDB／豆瓣设置并通知运行器；内容及完整度归 [film data owner](../runtime/film-playback.md#数据与目录读取)，相对图片经 `IRuntimeImageClient` 和 `ArtworkService` 读取。

## 快照与生命周期

`FilmSearchSession` 持有 Node 身份、完整快照和借用连接。后台映射展示并计算身份级变化，注入的 `OwnerDispatcher` 只提交当前 session/query/sequence 的必要字段与集合操作。`FilmSearchCardItem` 按稳定 Id 保留对象，同身份只通知变化字段；`FilmCard` 将该 Id 用作 DisplayIdentity 和 ArtworkItemsScope 身份。

聚合／原始两种集合分别持有并保留滚动位置；切换只选已有集合。状态快照不重映射卡片，事件以容量一合并最新状态。未知展示状态投影 Unknown，不冒充完成；无法消费的独立卡局部隔离，缺少有效列表或非空全坏列表报告格式错误。

同词返回复用有效 session；普通离开发 stop 并立即停止旧 UI 发布，迟到 open 只绑定真实 ID 供 stop/release。返回经 snapshot/resume 续读；旧连接撤权后 `RebindAsync` 排空旧执行再 open，保留成功展示。事件失败保留卡片并报告错误、发送 stop；SSE 不自动退避重连。关闭消费者排空已接纳 open、command、handoff、release 和订阅，不关闭共享运行器。

## 网格与图片

原始列表开关位于分类行最右侧，TMDB 状态在左侧；分类溢出独立横滚。选中分类以文字下方独立短横线表示，字重保持 Regular。

WinUI `GridView/ItemsWrapGrid` 配合 `ArtworkItemsScope` 和 `Shelf.MeasureCards` 虚拟化容器。最小列宽 180 DIP，横纵间距 36 DIP，海报 2:3，各列等分视口；`FilmCard.MeasureHeight` 根据比例、标签和布局取整计算行高。尺寸变化仅更新几何，不读取业务。

备注／年份／更新进度为海报右上橙色角标，标题下显示来源／聚合／电影／剧集标签，长值单行省略、空值隐藏。搜索不显示评分。首次可见读取图片，页面持有资源供滚回复用，隐藏停止新请求，在途短请求自然完成。

## 导航交接

`FilmSearchContext.PlaybackRequest` 携带当前卡片 FilmEntry 和有效 `searchReference:{sessionId,selectionId}`，`ReceiveSearchPlaybackAsync` 经 Shell 进入正式播放会话。共享身份与原始拆分卡定位见[搜索到播放交接](../common/film/search.md#搜索到播放详情的交接)。

Shell 保留不透明模块位置、公共页 PageId 和输入草稿，搜索与后续播放沿同一历史顺序恢复；`IDesktopNavigationRetention` 保留可达播放页，不保活搜索执行。运行器恢复见[读取恢复](../runtime/film-playback.md#读取恢复)。派生文本可按 FilmRuleText 使用 UInt16 数组，显示转换不改变原 JSON 选择身份。
