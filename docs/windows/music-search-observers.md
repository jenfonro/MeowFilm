# 搜索观察者与关闭生命周期

## 所有权

`MusicSearchCoordinator` 拥有歌曲／歌单查询、平台分页、融合、页缓存和快照发布。`MusicSearchController` 拥有搜索结果页的展示、启动去重与当前查询选择；搜索策略和历史由 `MusicPreferencesService` 持有。

每个查询保存实际关键词、类型、平台顺序、派发设置、当前账号身份和独立查询 ID。各平台持有游标、候选、加载状态和错误。展示消费者按关键词、类型、查询 ID 及内容 `Revision` 接收快照。

## 请求与状态

- 同一语义平台页共享在途任务；键包含关键词、类型、平台、页码、页数、页长、设置签名和账号 scope／userId。
- 同词、同类型、同设置的当前查询可复用；刷新创建新查询。换词或替换查询立即退休旧查询，停止未发送分页，新查询无需等待旧短请求排空。
- 已发出的短请求自然完成，歌曲资料仍可采用，账号仍当前时写入页缓存。旧查询的回执不进入新查询集合。
- `NextAsync` 只在查询未退休且当前轮未加载时开启下一轮。平台失败保留独立错误和未提交游标，不清空健康平台结果。
- `CancelAsync` 标记查询退休并立即返回快照；已发出任务继续由 coordinator 跟踪，`Loading` 随原轮次真实结束而结束。

## 观察者发布

`Changed` 发布 `MusicSearchSnapshot`，每次发布推进查询内容 `Revision`。它是结果版本，不是异步过期票据。页面通过 Dispatcher 接收快照，再按当前查询身份和已有 revision 过滤旧回调。

## 匹配观察

`MusicSearchObservation` 包含 `Platform`、`Page`、`Pages`、`Limit`、`CheckedAt`、`Order`、`Cached`、`Error` 和 `Songs`。`Order` 表示查询内观察顺序；观察记录不携带 `Generation`。

内部 `MatchingObserved` 在歌曲查询一轮结束后发布其快照，不另发请求。匹配消费者按实际查询范围、账号、失败与退休状态决定是否采用证据；宽泛搜索某页缺席不构成精确查空。匹配状态边界见[按需匹配](music-official-selection.md#按需匹配与匹配状态)。

## 准备关闭与释放

`PrepareShutdownAsync` 停止新查询、退休已有查询，并等待全部已登记轮次。`CancelShutdownPreparationAsync` 重新开放未释放的 coordinator 并清除活动查询引用，不复活退休查询。`DisposeAsync` 完成排空后清除查询及页缓存，不释放借用的平台目录或数据库。

普通换词、切换标签和离页只停止后续调度；账号失效按账号授权边界处理，最终模块释放仍等待真实任务结算。
