# Windows 音乐推荐

首页目录由 `MusicHomeController`、`MusicNativeCatalogOwner` 与 `MusicHomeSnapshotStore` 管理，展示快照和平台范围见[音乐总览](music.md#首页展示快照)。每日推荐是有限批次；FM、相似、心动与单曲推荐则由下面的持续会话协调。

## 每日推荐与风格标签

`MusicPlaylistDetailController` 使用既有歌曲表呈现默认／风格日推，复用播放全部、所选歌曲、下一首及批次保存入口；浏览与切换分支不改播放队列。默认与风格分支保留各自页面快照，风格分支在播放区下显示服务确认的标签，原生 Flyout 展开动态分类与草稿。

分类、标签及顺序来自平台，不猜测标签数量限制。`MusicNativeApplication` 经同一目录 owner 转发 `OpenDailyStyleEditorAsync/SaveDailyStyleAsync`；编辑器捕获 `AccountScope/AccountGeneration/UserId`，保存前复核真实账号。确认前关闭不写，确认准入后冻结草稿并提交一次，关闭浮层不取消已准入写入。

`dailyStyle.save` 写入后仅失效 `['daily', 'style']` 单条缓存并返回 `{ status, errorCode }`（不再附带 `readback`）。收到 `Confirmed` 后由当前风格日推页单次 `RefreshAsync()` 刷新歌曲及已选标签；`Unknown` 时置待核对状态并提示错误，不自动重试。账号／页面变化退休旧草稿和发布资格，不声称已提交写回滚；默认推荐快照不被风格保存清除。

## 所有权

产品语义以[播放来源、队列与自动续播](../common/music/playback-sessions.md)为准。Windows 推荐由以下组件协作：

| 组件 | 责任 |
| --- | --- |
| `MusicRecommendationCoordinator` | 推荐读取、当前会话、续取条件及队列提交 |
| `MusicRecommendationSession` | 固定种子、候选、游标、返回点与活跃来源状态，以及播放器 FM 模式／场景 |
| `MusicQueueService` | 唯一队列持久化、revision CAS、推荐状态与 checkpoint 的原子事务 |
| `MusicSongService` | 推荐歌曲的临时／永久身份归并与资料采用 |
| `IMusicPlayIntent` | 已选歌曲的播放意图，不暴露播放内核给目录页 |
| `MusicQueueProjection` | 队列与推荐候选的呈现投影 |

`MusicCapability` 将 `MusicPlatformCatalog`、队列、歌曲、账号与 App 数据库显式注入协调器。平台回执由 `MusicSongService.AdoptSongsAsync` 以进程内临时歌曲采用，持久化晋升与队列／检查点过滤边界见[曲库与持久化](music.md#曲库歌单与歌曲持久化)。`IMusicPlayIntent` 只交接已选 occurrence，不向目录暴露内核。Node 不持有原生队列、推荐活会话或播放器。

## 来源与请求

音源请求跨 origin 重定向时剥离凭据，并使用有界连接恢复，避免无限重连。

| 来源 | 请求材料与行为 |
| --- | --- |
| 私人 FM | 明确模式、场景或 `ruleId/tabTagId`；新配置成功取得批次后替换队列，不创建返回点 |
| 相似 | 真实艺人／歌曲种子与 `sourceType`；是否耐久保存返回点由入口的 `Restore` 决定 |
| 心动 | 同账号真实喜欢歌单、进入种子和入口，保存平台续取上下文与返回点 |
| 单曲推荐 | 固定请求种子；`Restore` 为假时初批先作为候选展示，为真时可直接提交推荐队列 |

当前推荐平台为网易 `wy`。已有歌曲资料中的有效网易定位可用，不为菜单展示另行补搜。平台账号要求由本次真实操作决定；旧卡片、收藏标记或本地集合 ID 不证明远端喜欢身份。

当前命令提供 `start/get/choose/continue/return/cancel`。快照包含会话身份、来源类型、加载状态、候选、游标、是否耗尽、续播与返回资格、队列版本及当前选择。快照不提供推荐重试能力字段；队列不设置内联重试按钮或独立推荐状态文本，真实失败通过统一通知报告。

## 候选、队列与续取

- `StartAsync` 建立新会话后立即读取首批，不以真实 Started 为首批请求门禁；首批失败撤销待启动会话，不授予返回资格。首批提交完成后再按种子是否仍为当前项决定接管队列或选择新项，选择与接管不发生在批次读取内部。单曲推荐在关闭续播或初批不要求 `Restore` 时只发布候选，不改队列。
- `ChooseAsync` 将所选一首以「下一首」插入队列，选择当前优先队列的首项，再清除候选；它不把整批候选一次性转入队列。
- 每个会话合并一个在途批次。`AdvanceAsync(entryId, allowBeforeTail)` 只在当前 entry 属于该来源且允许续播、未耗尽时读取下一批，并返回首条新追加的 entry，不自行切换播放；普通顺序步进要求当前 entry 为队尾，自动跳过受限歌曲时允许在队尾之前推进。`IsRecommendationContinueActive(queueSourceId)` 供播放协调器判断当前队列来源是否为持续推荐会话。
- 单次批次去重后为空不立即永久耗尽：连续两次空批或上游明确 `hasMore` 为假才置 `Exhausted`。预取窗口遵循共同续播契约，同一当前项只触发一次。续批回执仅在原会话仍活跃、续播开启且为列表循环时追加；切回普通模式后的回执只保留为候选。队尾消费本地候选时整批提交并保留各条目的批次、上下文和反馈来源。
- 队列变更通过 `MusicQueueService` 的单写通道按 `expectedVersion`／revision CAS 原子提交。歌曲先由歌曲服务采用，推荐队列、checkpoint 及会话状态再由同一队列事务保存，不持久化重复实体。替换、追加与下一首均按歌曲身份去重，替换时按去重前目标歌曲重映射位置。退出推荐时保留在播条目及其 occurrence，去掉原队列同歌旧项，并清理无效优先项与历史引用。
- 网络歌单收藏归 `MusicCollectionService`，只保存远端引用，不预读成员、不替换队列。
- 返回要求当前队列来源匹配活跃会话且存在返回点。恢复后仍选中现播条目；若该条目不在原队列，则插入原选择之后。以整队列交接保持播放位置，清除推荐会话与检查点。

## 页面与播放器

底栏和完整播放器共用单一 `MusicPlayerView` 与统一播放方式入口。模式图标、选中项和返回资格反映实际来源；只有漫游显示「切换频道」，不重复来源标题、续播按钮或「重试取歌」。

FM 模式／场景由 `MusicRecommendationSession` 持有，播放器不依赖 Catalog。当前面板使用该类型的固定模式和场景列表，场景按 `scene/submode` 传递；目录入口还可携带 `ruleId/tabTagId`。频道浮层在同一窗口内容树中呈现，外侧点击关闭并消费，不穿透到播放器；Escape 关闭最上层，失效或卸载释放焦点及菜单关系。

原生 `MenuFlyout` 的动作核对当前会话、歌曲及账号身份。`PlayerMenuInput` 使用当前按钮判断菜单有效性，不递增数字票据；迟到的音质或模式回执不能重开旧菜单。

## 持久化与生命周期

`MusicFmPreferences` 在取得当前网易账号时按 `UserId` 保存模式、场景与规则选择至 `windows_music_fm_preferences`，不存凭据或活队列、不参与曲库同步。无账号时不读写游客偏好行。显式模式在读取推荐批次之前保存，因此批次失败不撤销已保存的模式选择。

`MusicRecommendationStore` 通过 `windows_music_recommendation_checkpoints`、`windows_music_recommendation_checkpoint_entries`、`windows_music_recommendation_checkpoint_lists`、`windows_music_recommendation_sessions` 和 `windows_music_recommendation_session_lists` 五张强类型表保存可恢复来源、成员引用和 checkpoint。`MusicQueueService.SaveRecommendationStateAsync` 在同一队列 revision CAS 事务提交这些关系；`InitializeAsync` 恢复已保存队列及会话，不因此打开音频或请求推荐。`MusicQueueStore` 不保存 FM 队列成员，也不保留 FM 返回点；逐曲反馈 proof 和在途请求只属于当前进程，不由持久条目复活。

`MusicRecommendationFeedback` 绑定当前活会话、批次、entry 及上游来源，交给[播放反馈服务](music-accounts-sync.md#真实播放反馈与-outbox)计量；持久队列标签不能恢复新的 live 资格。协调器同一会话只持有一个在途批次，重复继续加入它；初始提交核对启动队列 revision，续批核对当前来源仍属该会话。`AdvanceAsync` 只对允许续播的实际队尾 entry 推进，否则返回普通队列路径。

一个协调器只有一个当前活跃会话。`StartAsync` 在读取新批次前将旧会话置为不活跃，新批次成功提交之前队列仍保留；`CancelAsync`、账号失效及关闭也撤销相应会话资格，已在途短请求自然完成。普通换曲或页面隐藏没有直接结束已提交推荐来源的接线。批次通过真实会话对象核对发布资格，已准入本地事务按真实结果结算。

账号撤销、同进程重置和模块关闭先封闭入口，再排空已接纳读取、队列事务与媒体回调，最后释放借用服务；普通浏览隐藏不结束已提交来源。正常进程退出使用 App 的退出路径，见[App 生命周期](app-runtime.md)。

播放新队列或清空队列会在同一持久化事务中清除推荐会话及其检查点；常规播放模式切回时先关闭推荐续播。下一首优先消费插队项，其次处理单曲循环，再扩展推荐续播队列。以当前正在播放的歌曲作为推荐种子时，队列被接管但保持该曲的播放位置。

遇到 `TRIAL_ONLY`／`PLAYBACK_RESTRICTED` 时播放协调器在本次播放内维护已失败条目集合并自动顺延：先消费插队项，再按队列顺序扫描；当前来源为持续推荐会话时按顺序扫描并调用 `AdvanceAsync(..., allowBeforeTail: true)` 续拉下一批（不按静态列表长度熔断），否则按当前播放模式（随机、列表循环或单曲循环）强制跳过已失败条目。全部条目都失败后停止并置失败状态、报告一次错误；手动换档、选源与报告错源不触发自动跳曲，已替换队列的旧曲迟到错误不泄漏到新曲。

队列面板关闭时不扫描队列行，底栏仍接收来源、播放方式和可用操作的变化。
