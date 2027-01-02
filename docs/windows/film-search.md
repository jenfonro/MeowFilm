# Windows 影视搜索

聚合、分页、身份与交接以[共同搜索契约](../common/film/search.md)为唯一来源。本文件描述 WinUI 消费者与装配；播放页面见[影视播放页](film-playback.md)。

## 类型与装配

App 只有一个 `SearchResultsPage`，承载音乐、影视和小说分类。`FilmSearchService` 固定借用一个 `RuntimeConnection`，调用 `film.search.open/snapshot/command/release` 并订阅 `/v1/film/events/{sessionId}`。运行器从 `film.video-sources/cat.sources` 读取来源与封面选项；原生不传 sources、安装代次或缓存 seed，也不执行 JS／正则或重新排序。

正式 entry 装配九模块，影视消费者使用 `film.playback.v1`，运行器缺失／方法缺失明确失败。`FilmMetadataService` 读写原生 TMDB／豆瓣设置并通知运行器；内容及完整度归 [film data owner](../runtime/film-playback.md#数据与目录读取)，相对图片经 `IRuntimeImageClient` 和 `ArtworkService` 读取。

## 快照与生命周期

`FilmSearchSession` 持有 Node 返回的 `sessionId`、`queryKey` 与 `attachmentId`、完整快照和借用连接。展示保留本次输入的 `Query`，不拿展示拼写判断会话归属。后台映射展示并计算身份级变化，注入的 `OwnerDispatcher` 只提交当前 sessionId/queryKey/sequence 的必要字段与集合操作。`FilmSearchCardItem` 按稳定 Id 保留对象，同身份只通知变化字段；`CatalogCard` 将该 Id 用作 DisplayIdentity 和 ArtworkItemsScope 身份。

聚合／原始两种集合分别持有并保留滚动位置；切换只选已有集合。状态快照不重映射卡片，事件以容量一合并最新状态。未知展示状态投影 Unknown，不冒充完成；无法消费的独立卡局部隔离，缺少有效列表或非空全坏列表报告格式错误。

同词返回复用有效 session；stop、resume、release 均携带本次 open 的 attachmentId，过期持有者不干预新订阅。快照同步解码 `sourcesPending` 与 `sourcesFingerprint`：当 `noSources` 且 `sourcesPending` 为真时保持 `Loading` 而不提前落入 `NoSources`，重开期间在 `loading`、`sourcesPending` 或双路不可用时保留既有展示卡片防闪白。仅可见且仍持有查询时，遇 `SESSION_NOT_FOUND` 或配置失效 `STALE_SESSION`（含 `invalidated` 快照）保留展示并在可取消 100ms 退避后自动重开，连续重开上限 6 次，成功采纳新会话或主动重试／恢复时清零计数，超过上限则如实报告错误；资源 `NOT_FOUND` 不重建；普通离开发 stop 并立即停止旧 UI 发布，未采纳的 open（包括迟到、绑定或展示映射失败）按响应中的两项 ID 释放。收到 invalidated 快照或同连接的 `STALE_SESSION` 时先释放原附着再重绑；会话不存在或旧连接已撤销时不再向其发释放请求。返回经 snapshot/resume 续读；旧连接撤权后 `RebindAsync` 排空旧执行再 open，保留成功展示。事件失败保留卡片并报告错误、发送 stop；SSE 不自动退避重连。关闭消费者排空已接纳 open、command、handoff、release 和订阅，不关闭共享运行器。

## 网格与图片

站源进度以 `站源 x/y` 显示在「原始列表」开关左侧，数字采用 Tabular 对齐；TMDB 状态另行显示在左侧，按网络、超时、认证与响应格式错误分类，不暴露豆瓣 Cookie 文本。分类溢出独立横滚。选中分类的底部短横线由 `Capability.UnderlineTab` 模板内置，字重保持 Regular。

WinUI `GridView/ItemsWrapGrid` 配合 `ArtworkItemsScope` 和 `MeasuredGridView.MeasureCentered` 虚拟化容器。影视与小说结果均按 `CatalogCardMetrics.Portrait`（最大卡宽 188 DIP、横纵间距 16 DIP、海报 2:3）在 1490 DIP 最大内容宽度内以 `Ceiling` 计算列数并等分可用宽度，避免任意分辨率下出现空白死区；左内边距随视口在 40 DIP 与 1490 DIP 内容区居中之间按 `RasterizationScale` 向下取整，右内边距在扣除卡片间距 16 DIP 的基础上预留 1 物理像素避免 WinRT 布局舍入导致末列折行，列距按缩放比向下取整并同步 `ItemsWrapGrid.MaximumRowsOrColumns`；`FilmItems` 与 `NovelBooks` 均在视图构造时绑定 `MeasuredGridView.BeforeMeasureWidth`，在单次测量中更新卡片尺寸、行高与内边距；角标宽度由海报网格的 70% 列约束，不依赖尺寸变化回调。尺寸变化仅更新几何，不读取业务。搜索页根内容占满窗口，顶部分类栏自持 `40,12,40,14` 边距并以 1490 DIP 最大宽度居中，与下方音乐、影视和小说内容区左基线对齐；影视与小说结果列表占满剩余区域，滚动条贴齐窗口右缘。

所有搜索页均不提供「加载更多」按钮：滚动触底哨兵仅在当前结果数大于 0 且 `CanLoadMore` 为真时自动分页。影视加载态只显示单个 `ProgressRing`：空列表加载在内容区居中，已有卡片加载更多时置底，不显示「加载中」文字。影视搜索取消时保留已有有效结果，不显示取消提示。列表为空时，无可用来源显示「无可用搜索来源」，运行器／搜索服务自身异常显示错误文案，其余上游站源失败或空结果统一显示「暂无结果」。

备注／年份／更新进度为海报右上橙色角标，标题下显示来源／聚合／电影／剧集标签，长值单行省略、空值隐藏。`CatalogCard` 标题固定单行显示；小说不显示书名悬停提示，影视仅在明确截断片名场景保留提示。搜索不显示评分。首次可见读取图片，页面持有资源供滚回复用，隐藏停止新请求，在途短请求自然完成。

聚合卡片封面依次优先采用 `searchCoverSite` 偏好站的有效封面、会话已锁定封面、按站源排序的首个有效封面。站源与已配置的 TMDB 并发查询，任一路先返回有效结果即展示卡片。后续回执按会话快照动态归并同片结果并调整排序，首屏不等待元数据映射。

卡片列表按稳定身份采用基于最长递增子序列（LIS）的最小 `Move` 增量更新，保留项就地更新字段，仅移动不在 LIS 中的保留项，新卡按目标索引插入。卡片交互层与 `ArtworkImage` 像素层解耦，同一身份容器重绑保留指针悬停态，同一资源的在途图片请求不取消重发，换图与增量插入不打断鼠标悬停态。

展示顺序固定为三级：TMDB 卡在前、站点聚合卡居中、普通单站卡在后，同级内再按相关度、TMDB 原始排名、站点顺序等比较。卡片集合动态重排时禁用容器过渡，改由 GPU Composition 的 `Translation` 关键帧动画做 260ms FLIP 位移归零；换词、切原始列表模式或网格度量变化时取消挂起动画并重置已动画容器的位移，容器回收时清除其残留位移。

## 导航交接

`FilmSearchContext.PlaybackRequest` 携带当前卡片 FilmEntry 和有效 `searchReference:{sessionId,selectionId}`，`ReceiveSearchPlaybackAsync` 经 Shell 进入正式播放会话。共享身份与原始拆分卡定位见[搜索到播放交接](../common/film/search.md#搜索到播放详情的交接)。

Shell 保留不透明模块位置、公共页 PageId 和输入草稿，搜索与后续播放沿同一历史顺序恢复；`IDesktopNavigationRetention` 保留可达播放页，不保活搜索执行。运行器恢复见[读取恢复](../runtime/film-playback.md#读取恢复)。派生文本可按 FilmRuleText 使用 UInt16 数组，显示转换不改变原 JSON 选择身份。

## 网格对齐

影视结果使用 `CatalogCardMetrics.Portrait`。`ItemsWrapGrid` 左对齐，水平内边距由 `MeasuredGridView.MeasureCentered` 计算（左内边距按 1490 DIP 内容区居中，右内边距扣除单卡尾隙 16 DIP 并预留 1 物理像素）并同步 `MaximumRowsOrColumns` 与渲染列数；仅对当前已实现（realized）的卡片在排名变化时应用 `Translation` 位移动画，未实现项不创建动画或触发布局读取。
