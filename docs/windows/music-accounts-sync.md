# Windows 音乐账号、同步与反馈

共同行为见[平台上下文](../common/music/platform-client-context.md)、[账号文件](../common/music/account-transfer.md)、[歌单所有权](../common/music/playlist-ownership.md)与[真实播放反馈](../common/music/playback-feedback.md)。本页记录 Windows 原生 owner、SQLite 关系及事务接线；音乐装配见[音乐总览](music.md)。

## 平台客户端上下文

`MusicNativeApplication` 借用 App 的 `IRuntimeClient`，创建唯一 `MusicPlatformClient`，注入目录、音频／歌词、账号协议、同步及反馈。客户端发送业务 operation 与参数，共同 Node 持有上游 HTTP、签名、加解密、QIMEI、匿名设备、prepare 与协议缓存。原生账号 owner 不另建匿名状态库。

`ReadAsync` 取得当前会话后进入 `RequestAsync`；账号 scope 撤销不打断正在播放的音乐；活动渐进 `.part` 流脱离后继续供流。`Publish` 串行执行 `music.platform.session.update` 并确认 `published:true`。账号凭据先持久提交，再发布 scope／userId／cookie。撤销取消旧 scope 的工作并等待 Node 失效回执，客户端跟踪 publication 与 active task；关闭停止准入并排空自身工作，不释放借用运行器。

## 账号 owner 与持久关系

`MusicAccountOwner` 是三平台账号的唯一原生 writer，`MusicAccountProtocol` 通过同一客户端执行 `account.verify/profile`、二维码及短信认证配方。`MusicAccountRepository` 直接读写永久库 `music_accounts`，每个平台 `wy/tx/kg` 一个槽位；凭据、scope、验证时间、资料与单调授权 `generation` 使用明文 typed columns 保存。登出保留 generation、置空凭据与资料，不使用 DPAPI 或第二凭据仓库。

写事务核对账号基线与 `StorageRevision` CAS，只修改所选平台。坏的实际消费字段报 `CORRUPT_STORAGE`，冲突报 `STORAGE_CONFLICT`，不迁移、重置或重放认证。凭据保存确认后发布会话，独立展示缓存失败不逆转凭据提交。`AcquireAsync`／`AcquireSettledAsync` 返回当前平台、用户、scope 与授权 generation 的借用会话；敏感请求及发布由同一 owner 的 `IsCurrent` 核对，`Revoke` 仅撤销传入的精确会话，不能误伤新登录。

`MusicAccountSettledReads.AcquireSettledAsync` 对已开始的物理读取及其同步通知等待结算后才响应取消，尚在 gate 外的等待可以取消。该边界不等待全局 owner 空闲，也不以重发读取制造 barrier。

## 登录、资料与文件交接

`MusicAccountsController` 管理稳定平台行、登录浮层和唯一扫码任务。二维码一次 poll 只消费一次真实状态，等待扫码／确认时按 `min(3s, remainingToExpiresAt)` 继续；认证、拒绝、过期即结束。更换登录、离页或关闭时，取消等待并经 owner 调用 `qr.cancel`，先完成实际轮询与取消收束，再创建后继 challenge。网易／酷狗提供服务支持的短信入口，QQ 使用扫码；页面不接触凭据。

`ReadDetailsAsync` 只读本地，`RefreshDetailsAsync(platform, expectedGeneration)` 是显式联网刷新。`AccountDetailsStore` 在缓存库保存 `windows_music_account_details` 与 `windows_music_account_audio_levels`，以 `account_scope/user_id` 绑定账号；同身份刷新单飞，迟到旧账号结果不得写入新账号。登录／校验结果附带权益观察写入缓存。已知会员通常缓存到到期前一天，最后一天取得的结果不超过实际到期；非会员或无可靠到期日最多 24 小时，更早产品边界优先。超过权益有效期后仅在 `rights_retry_at_ms` 到期时进行一次后台刷新；失败保留已知权益或记录未知状态并设置 6 小时冷却。缓存有效期内及冷却期间不自动请求；手动「刷新资料」不受冷却限制，失败仍显式反馈。离页保留已加载的展示快照，重新激活时仅按上述权益复检时点触发后台请求。`Vip=null` 与 `AudioLevels` 仅为展示，不授予播放权限。

独立账号文件与完整设置共用 `MusicAccountTransfer` 的 `[{platform,userId,credentials}]` 载荷。独立导入以 `MusicAccountTransferPlan` 捕获准备时账号及授权对象，冲突只选择一次跳过／覆盖／取消；待处理项真实认证成功后，重新核对 generation、scope、userId、对象身份和存储 CAS 才提交。导出仅读取未撤销已保存凭据，不联网。完整设置经 `ImportOfflineEntriesAsync` 离线恢复未验证态；相同凭据及本已退出的平台不重复提交，真正写入／登出的平台才更新状态。实际写入的平台完成后各触发一次后台资料与权益读取，失败保留已有资料／权益或写入未知状态，并复用 `rights_retry_at_ms` 进入 6 小时失败冷却；24 小时以上的有效权益缓存及冷却期内不自动请求。手动「刷新资料」始终即时请求且如实报告失败。文件格式和字段规则以[共同账号文件](../common/music/account-transfer.md)为准。

## 收藏与歌单同步

`MusicLibrarySyncService` 是网易、QQ、酷狗收藏及歌单同步的唯一协调器，借用 `MusicCollectionService`、`MusicSongService`、`MusicExclusionService`、账号来源及平台客户端。`MusicSyncAdapter` 调 Node `sync.read/target/prepare/write` 配方，不持有平台 HTTP 或 token。每个平台独立保存 `favorites/playlists/accountId` 开关与绑定，设置页直接 CAS 保存并触发同一服务的一轮同步。

本地同步状态、集合、绑定、意图、pending journal 与确认在永久库同一 SQL 事务保存，checkpoint 不复制歌曲。成员采用通过集合服务同步事务写入唯一歌曲仓库，映射方向为真实远端成员 key 到永久 `songId`。本人可写集合与订阅分开读取：订阅只取元信息，不为收藏引用获取整份成员；本地文件歌曲按实际来源及足够元数据匹配，单首未映射不否定其他歌曲。

同步一轮的事务边界为：

1. 捕获当前账号租约、设置 revision 和本地基线，只读取已启用平台及类型；每次只有一个 round。
2. 合并远端目录及本地意图；远端已偏离 baseline 时保留 `REMOTE_CHANGED`，破坏性删除等操作取得对应确认 token。
3. 先耐久保存 pending fence，再结束本地事务，随后执行真实远端写。网易订阅准备得到短期 `preparationId`，token 留在 Node。
4. 分别处理 `confirmed/notSent/rejected/unknown`。未知保留围栏，不自动重放；只读核对目标效果，观测到 desired 状态才清 fence。仍为 before 状态不能排除迟到写，保留围栏并返回 `WRITE_UNCONFIRMED`。
5. 本地 CAS、账号和证据仍当前时提交结果。确认只批准当前 token，证据变化后旧确认失效。

网络引用保存／取消在本地 CAS 退出 gate 后调用定向订阅轮次，只访问所属平台，不触发自管成员融合或其他平台写入；本地结果与官方同步结果分别返回。`ResetAccountAsync` 清除该平台授权绑定、baseline、intent 与围栏，保留本地歌曲、自管集合和可见网络引用，不访问远端。

初始化不联网，首次计划轮最早五分钟后；本地编辑立即进入同一协调器；已有 round 或控制操作时合并为待处理轮次，结束后立即调度，显式设置、确认或手动同步也直接调度。`blocked`、确认及 pending 不形成后台重试环。账号变化和关闭退休旧 round；页面隐藏只停 UI 观察。关闭取消 scheduler 并等待已登记 round、控制操作和事务物理结束，不另设整轮四分钟截止。

## 真实播放反馈与 Outbox

账号用户名与 VIP 信息旁提供显式刷新入口。歌单下载是单向「下载歌单」操作，不与同步推送混为一体。`Favorites` 与 `Playlists` 分别读取／写回其远端目录；启用同步时空目录直接合并，非空目录要求确认合并或覆盖远端，分别以 `overwrite_favorites` 与 `overwrite_playlists` 记录策略。账号二维码由 `AccountQrBox` 承载，悬停触发刷新提示，不提供二维码保存。同步开关操作不阻塞页面交互。匹配按需由实际歌曲请求触发，不执行周期性全曲库回填。

`MusicFeedbackService` 消费当前选择、真实 `Started` 与进度事实，拥有 occurrence 的计量、逐平台准入及释放。反馈设置由 `MusicPreferencesService`／`MusicFeedbackSettingsStore` 保存在永久库 `music_feedback_platforms`，owner namespace 为 `music.feedback.v1`、scope 为 `device`，三平台默认关闭。平台账号行各自控制反馈开关，同步与反馈互不代替。

平台准入要求当前有效账号、已启用同意和可信录音映射；酷狗另要求正曲长。同一听音可独立交给多个平台，不由最终 URL 交付方独占。连续区间使用真实位置、曲长、播放状态、已知速率及单调时钟分别累计 `Listened` 与 `MediaListened`；暂停、缓冲、seek 不补跳过的时间，账号准入前累计不倒补。来源在 occurrence 选择时固定，推荐须有当前活会话的 `MusicRecommendationFeedback`，持久条目标签不制造 live proof。

| 平台 | Windows 消费 |
| --- | --- |
| 网易 | `NeteasePlaybackOutbox` 耐久准入，`feedback.qualify` 核对原账号，`feedback.upload` 上传中性事件 |
| QQ | `feedback.prepare` 建 transient session，结束时实际听音至少一秒才 `feedback.send`，最终 release |
| 酷狗 | 开始／结束各自 `feedback.send` 并消费 confirmed，最终 release |

`NeteasePlaybackOutboxStore` 直接读写 `windows_music_feedback_outbox`，只保存原账号身份、同意 revision、录音、配对及必要事件来源，不保存凭据。start 先持久化，确认后才发送对应 end；发送前耐久标记 inflight。上传已调用后失败或未知删除整对，避免重放可能已发送事件；准备阶段安全未发仍可保留。初始化清理 inflight、不成对及超过七天的记录，不跨账号恢复；启动、事实事件及显式 drain 驱动发送，不建重试 timer。

`Finish` 冻结旧遍，等待原 start 后仅对仍有准入的平台结束；迟到结果不更新新遍。账号变化或关闭开关退休相应 attempt，释放 QQ／酷狗 session，网易同步取消上传及清理待发。`DrainAsync` 排空已登记工作，`PrepareShutdownAsync` 形成 interrupt 结束并封闭准入，再排空 outbox；App 最后统一释放共享数据库及运行器。反馈失败不阻止听音，confirmed 只说明协议确认，不推断云端排行刷新。
