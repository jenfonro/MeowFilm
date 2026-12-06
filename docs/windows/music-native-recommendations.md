# 原生持续推荐消费边界

## 所有权

`MusicCapability` 装配 `MusicRecommendationCoordinator`，显式注入 `MusicPlatformCatalog`、`MusicQueueService`、`MusicSongService`、`IMusicPlayIntent`、账号会话来源与 App 数据库。协调器拥有当前推荐会话、批次、候选、播放观察和反馈证明；Node 只执行平台推荐配方。

完整会话及持久化边界见[原生持续推荐](music-recommendations.md)，来源行为见[播放来源、队列与自动续播](../common/music/playback-sessions.md)。

## 歌曲、队列与播放

平台回执先映射规范歌曲，再由 `MusicSongService.AdoptSongsAsync` 采用到唯一仓库。`MusicQueueService.SaveRecommendationStateAsync` 在当前队列 revision CAS 内提交 occurrence、来源、推荐会话和可选 checkpoint；失败不部分改变队列。

`IMusicPlayIntent` 是推荐与播放器之间的最小边界。初始批次提交成功后，只有请求要求播放时才选择已保存的 entry；候选选择通过该边界插入下一首并选择，不重复建立播放器。取得推荐歌曲不等于真实开播，实际播放器观察才更新已开播状态和反馈。

普通队列操作仍由同一个 `MusicQueueService` 提交。网络歌单收藏由 `MusicCollectionService` 保存引用，不读取全部成员或改变当前队列；播放另经目录内容操作进入播放意图。

## 读取与失效

- 每个推荐会话只有一个在途批次，重复继续读取加入该任务。
- 新会话替换、取消或账号失效将旧会话标记为不活跃，不强制取消已派发短请求。每次采用、队列提交与播放交接前按真实会话对象及活动状态检查归属。
- 初始队列提交核对启动时的队列 revision；后续批次要求队列来源仍属于当前推荐会话。
- `AdvanceAsync` 只在当前 entry 为有效推荐队列末项且续播启用、未耗尽时取得后续批次并推进；不能推进时返回普通队列路径。
- `InitializeAsync` 从 `MusicQueueService.ReadSnapshotAsync` 恢复已保存会话、队列与 checkpoint，不因此打开音频或请求推荐。

## 展示与反馈

页面只投影 `MusicRecommendationSnapshot`，发送开始、继续、选择、返回及取消意图。加载、空结果和错误来自当前协调器，错误经统一通知出口呈现。

逐 occurrence 的 `MusicRecommendationFeedback` 只属于活跃会话，保留平台、批次、entry 和上游来源资料；不能从持久队列标签推造反馈授权。实际计量及上报归 `MusicFeedbackService`，见[播放反馈](music-playback-feedback.md)。

## 关闭

`PrepareShutdownAsync` 封闭协调器并退休当前会话，等待已登记批次自然完成。`DisposeAsync` 复用该边界，不释放借用的队列、歌曲、账号或播放资源。普通页面离开不释放推荐领域状态。
