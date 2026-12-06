# 原生多平台搜索契约

## 所有权

`MusicSearchCoordinator` 拥有歌曲／歌单查询、轮次、分页、融合、内存页缓存与通知。`MusicPlatformCatalog` 经唯一 `MusicPlatformClient` 执行共同 Node 搜索；歌曲结果经 `MusicSongService` 采用到唯一仓库。`MusicPreferencesService` 拥有搜索策略及历史。

`SearchResultsPage` 挂载独立 `MusicSearchResultsView`，由 `MusicSearchController` 管理综合、单曲和歌单投影；不复用音乐首页可视树。页面只调用领域入口，不直接联网或建立另一套融合与缓存。

## 搜索偏好与准入

字段及保存语义见[搜索设置与历史](music-search-preferences.md)。歌曲和歌单分别保存 `Order`、`Enabled`、`Pages`、`Concurrency` 和 `CacheMinutes`；当前执行平台顺序取 `Enabled`，其成员与顺序独立于 `Order`。

`MusicSearchController` 读取当前偏好及账号 scope／userId，组成实际派发签名，再调用 `StartAdmittedAsync`。同一关键词、类型及签名只登记一个启动任务。策略或账号变化刷新当前可见查询，不通过关闭准备阻塞新查询。

## 查询命令与替换

- `StartAdmittedAsync` 接受关键词、`songs`／`playlists`、平台顺序、每轮页数、并发数、刷新意图和签名。关键词须非空，页数和并发数为正整数。
- 同词、同类型、同派发身份且未退休的查询可直接复用。刷新创建新查询并绕过已完成页缓存；同一页的在途请求仍共享。
- 同词的歌曲与歌单查询独立；换词退休两个旧查询，同类型替换退休该类型旧查询。退休立即停止后续分页，新查询无需等待旧短请求完成。
- `GetAsync` 返回当前快照；`NextAsync` 在未退休且本轮未加载时启动下一轮；`CancelAsync` 退休查询并立即返回快照。
- 已发出短请求继续完成及采用歌曲，账号仍当前时正常写入缓存；旧查询只更新自己的状态，不覆盖新查询。

## 轮次、分页与并发

每轮对仍有 `More` 的平台请求至多当前设置的 `Pages` 页，按 `MusicSearchPaging` 的页长和单次覆盖页数分批派发，每个平台并发受 `Concurrency` 控制。歌曲与歌单分别调度，不设累计候选或总页数额度。

平台页只消费规范 `items`、`more`、真实 continuation 与排名。`More` 为真时游标必须前进，否则报 `PAGINATION_STALLED`；不按短页或可见空页推断结束。并发回执按页序提交连续前缀，候选按稳定身份去重，失败平台保留独立错误及未提交游标，下一轮仍可请求。

咪咕分组与平台原生定位在共同结果中保留，不替代永久 songId。平台失败不清空健康平台结果，也不伪装为成功空页。

## 缓存

内存页缓存及在途键包含关键词、类型、平台、起始页、覆盖页数、页长、派发签名和实际账号身份。当前 coordinator 的已完成页缓存固定保留五分钟；保存的 `CacheMinutes` 仍属于偏好记录，当前页缓存不以该值计时。

刷新绕过已完成缓存，仍复用同语义在途请求。`Invalidate(platform?)` 退休受影响查询并删除对应页缓存；迟到结果只有在捕获账号仍当前时才可缓存。进程释放清空缓存，不写入永久库，不设另一份页面 TTL。

## 结果融合

歌曲按永久 songId 融合，身份和来源合并归[原生仓库](music-native-library.md#统一歌曲与录音分组)；歌单只按平台与原生 ID 合并。`MusicRankFusion` 使用 Reciprocal Rank Fusion：

```text
score = Σ 1 / (5 + 该平台最佳 rank)
```

同平台只贡献最佳 rank，平台优先级来自派发顺序，同分使用稳定身份及哈希，不依赖响应到达顺序。首轮每批回执可重新融合并发布；第二轮起保留已显示分组的位置并追加新项，不重写仓库资料。

## Snapshot

`MusicSearchSnapshot` 包含 `Id`、`Revision`、`Keyword`、`Kind`、`Round`、`Songs`、`Playlists`、`More`、`Loading`、`Partial`、`Code`、`Cancelled`、`Platforms` 和 `Observations`。`ItemCount` 按类型计算。

平台状态为 `Platform`、`Page`、`Count`、`More`、`Loading`、`Error` 和 `CheckedAt`。观察字段见[搜索观察者](music-search-observers.md)。内容 `Revision` 在发布时递增；查询 ID、关键词和类型决定回执归属，不使用额外过期票据。

退休查询的 `Cancelled` 为真、`More` 为假，`Loading` 保留到已发出轮次结束。平台错误独立保留，`Partial` 表示有平台错误，不否定其他结果。

## UI 请求纪律

综合同时请求歌曲和歌单，分别显示加载状态；单类入口只请求对应类型。“查看更多”切换单类投影，滚动到底由真实加载意图调用 `NextAsync`，布局与集合通知不触发分页。

`MusicSearchController` 按当前关键词、类型、查询 ID 和已有 `Revision` 接收 Dispatcher 回调，增量更新 `SongRow` 与目录分区，并按卡片稳定身份保留未变化的资源。页面离开退休查询，旧短请求仍由 coordinator 跟踪；页面不轮询 `GetAsync`。

直接播放保留搜索关键词和 `search` 来源上下文，通过内容操作及 `IMusicPlayIntent` 进入唯一播放路径。搜索历史经 `MusicPreferencesService.RecordSearchHistoryAsync` 保存；唯一“清空搜索历史”按钮位于音乐设置的“搜索与元数据”，读取或清空历史不启动平台搜索。

## 关闭

`PrepareShutdownAsync` 停止准入并等待已登记轮次，最终 `DisposeAsync` 清除查询及缓存。释放时不关闭借用的目录、账号或数据库。普通查询替换与取消不使用关闭准备作为准入门锁，生命周期见[搜索观察者](music-search-observers.md)。
