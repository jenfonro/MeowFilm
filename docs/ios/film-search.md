# iOS 影视搜索

聚合与分页见[共同影视搜索契约](../common/film/search.md)，协议见[影视运行器](../runtime/film-playback.md)。iOS 只消费展示投影与准确选择，不执行 Swift 清洗、季集识别、评分或聚合程序。

## 装配与导航

`MeowfilmAssembly.filmSearch` 装配 `FilmSearchService`，借用 App runtime；`FilmSearchTransport` 固定所属连接。`MeowfilmSearchComposition` 把 `FilmSearchResultsContent` 注入既有 `MusicSearchViewController`／分页容器，`MeowUI.SearchTargetOption/SearchResultCategory/SearchResultContent` 保持中性契约。

`FilmSearchContext` 按当前卡片 id 的精确 UTF-8 解析最新选择，detail 只把 FilmEntry 海报／背景投影为初始展示。`MeowfilmCoordinator.showFilmSearchResult` 打开 `FilmPlaybackModel/FilmDetailViewController`，正式播放进入 `FilmPlayerViewController`。请求携带 entry 和有效 `searchReference:{sessionId,selectionId}`，交接语义见[共同契约](../common/film/search.md#搜索到播放详情的交接)。

## 会话与恢复

`FilmSearchSession` 持有 Node sessionId、attachmentId、FilmSearchSnapshot（含 `sourcesPending` 与 `sourcesFingerprint`）、订阅及消费者生命周期。只以 snapshot.sequence 排序，不解析未消费的 round；完整 `cards/rawCards` 直接来自 SSE。more 分页，切模式不请求；加载中可按快照提供的站点完成度可选展示 `x/y` 进度；成功空、失败及不可用分别呈现，后台或隐藏不显示取消错误。

`cancel()` 撤销旧 UI 发布、结束本地 loading 并串行发送 stop；停止回执只更新控制态，保留卡片。按归一后的 queryKey 和当前就绪来源配置签名（仅计入 `enabled && state == "ready" && generation > 0` 的猫源）复用，会话按 sessionId 与 queryKey 接收回执，展示词使用用户本次输入，打开在途时不重复申请。多个呈现消费者共享附着，最后一个隐藏才停止，返回后恢复。停止、恢复及释放均携带打开时取得的附着身份。未采纳的打开回执也在原连接释放附着。收到失效快照或 `STALE_SESSION`／`SESSION_NOT_FOUND` 时先释放原附着（`SESSION_NOT_FOUND` 或连接已撤销时无需释放），只要页面仍可见且未停止，在 100ms 可取消退避后自动重开，连续 `STALE_SESSION` 重开上限 6 次并在成功获得有效快照、取消或来源配置变更时清零，超限后如实暴露错误。Service 弱跟踪导航持有的会话，消费者关闭排空已接纳调用，不关闭共享 runtime。

SSE 断流保留成功显示并报告错误，显式重试读取同 session snapshot 并重订阅。运行器就绪时，可见内容通过 `runtimeDidBecomeAvailable` 排空旧订阅后恢复；仅仍持有查询的可见消费者在会话丢失、来源或刮削配置失效时重开。更换会话身份前先解除旧订阅；旧停止和释放回执不重开。`retainingDisplay/retainingLoadingDisplay` 在加载中与 `sourcesPending` 期间保留已有展示，新执行不改变未变卡片身份；执行恢复见[读取恢复](../runtime/film-playback.md#读取恢复)。

应用失活或进入后台不会因页面生命周期而取消搜索。后台配额到期时暂停本地 SSE 并结束结算等待；回前台后可见会话复用原 `allocatedID` 读取最新快照并重订阅，连接身份变化时同步替换附着连接，避免释放请求落在已退休连接上。

## UIKit 投影与资源

`FilmSearchResultsContent` 以卡片 id 的精确 UTF-8 作为 UICollectionViewDiffableDataSource 身份。字段未变不提交 diff，身份顺序未变只 reconfigure 变化项，选择引用仍更新到最新完整卡片；状态快照不重映射内容。原始／聚合模式各自保留独立的 `UICollectionView`、数据快照与滚动位置，切换时只显示当前模式。

结果复用 `PosterCatalogCell`，UICollectionView 按有效宽度确定三列并回收 cell。两个模式共享页面级 `ArtworkListImages`，强保留两个结果集当前海报候选的已解码图像；切换模式或滚回时可同步复用。未命中的海报首次可见时读取，隐藏停止新请求，在途自然完成；同卡换图保留原图直到新图解码完成。

搜索结果顶部分类 Tab 之间采用收紧间距。影视结果把「原始列表」标签与紧凑开关作为当前结果的随附控件挂在 Tab 行末尾，不再占用下方独立一行；切换 Tab 时随活跃结果内容显隐。分类高亮使用独立居中的 20×3 短横线。海报右上角橙色角标最大占宽 70%，下方来源／聚合／类型为浅底描边标签；长值单行省略，标题两行，搜索不显示评分。

## 元数据与图片通道

`FilmTMDBService` 经 FilmSettingsRepository 读写共享 SQLite 设置并通知运行器，搜索和详情内容均由 Node 获取，失败提示直接使用返回的具体错误信息而不拼接硬编码服务标签；成功保存影响下次显式查询，当前详情保留展示。上游请求形状与凭据见[元数据契约](../runtime/metadata-data.md)。

`RuntimeHTTPClient.metadataImageURL` 保留 `/v1/tmdb/images/...` 或 `/v1/douban/images/...` 相对身份，`filmImages` 以其作为 ArtworkImages 缓存键；真正读取才绑定 endpoint 和独立请求 ID。完整输入经 ImageIO 生成最长边 1024 缩略图，超过 4 MiB 可显示但不进入共享缓存；部分可解码图不缓存为成功。owner 关闭等待 URLSession task 的 didComplete 和 session 排空。普通外部图片走 FilmHTTP.readArtwork，不携带元数据 API 凭据。

搜索结果通过 `paginationHeld` 限制自动分页：用户开始拖动后才允许在拖动或减速触底时追加一次；发起后重新锁定，首屏布局、切换原始列表或恢复滚动位置不触发翻页，不提供常驻“加载更多”按钮。无结果且 `noSources && sourcesPending` 时居中展示加载指示器与「正在加载视频源…」，无结果且普通加载中时居中显示转圈指示器；已有结果追加时只在网格的 `UICollectionView.elementKindSectionFooter` 显示随内容滚动的转圈；仅在 `noSources && !sourcesPending` 时居中呈现终态「暂无可用视频源」，无结果与失败同样居中呈现。

作品 `groupKey` 规则见[影视搜索](../common/film/search.md)。流式回包改变排序时，稳定卡片身份通过无动画增量 diff 更新，不重建整页或重置滚动位置。
