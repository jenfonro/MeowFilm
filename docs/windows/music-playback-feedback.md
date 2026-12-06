# Windows 原生播放反馈

共同语义见[真实播放反馈](../common/music/playback-feedback.md)。`MusicFeedbackService` 是当前 App 唯一的播放反馈协调服务，消费真实播放选择、Started 与进展观察，不创建播放或改变队列。

## 所有权

- `MusicPreferencesService` 通过 `MusicFeedbackSettingsStore` 读取与 CAS 保存三平台反馈开关，并发布 `FeedbackSettingsChanged`。
- `MusicFeedbackService` 拥有当前 occurrence 的听音计量、逐平台准入、协议调用、释放与关闭排空，直接借用账号会话来源和唯一 `MusicPlatformClient`。
- `NeteasePlaybackOutbox` 拥有网易安全待发记录、串行上传与持久防重状态；`NeteasePlaybackTransport` 经同一平台客户端执行资格核对及上传。
- 页面只显示已保存开关及操作结果；酷狗开关与网易、QQ 独立，位于音乐设置的“平台账号”对应平台行。

## 设置与存储

反馈设置使用永久库 `meowfilm-data.sqlite3` 的 `owner_revisions` 命名空间 `music.feedback.v1`，以及 `music_feedback_platforms(scope, platform, enabled, position)`。设备作用域为 `device`，平台固定为 `wy`、`tx`、`kg`。尚未保存时三个平台默认关闭，保存带当前 revision，不持久化 JSON 文档。

网易待发由 `NeteasePlaybackOutboxStore` 读写强类型表 `windows_music_feedback_outbox`。设置与待发使用 App 共享永久库，不建立第二份设置 owner 或文件队列。

## 真实播放准入与计量

`Select` 绑定规范歌曲、entry 和来源，开始新 occurrence；只有该 entry 的真实 `Started` 才开启观察。URL 解析、缓存命中、页面显示或播放命令受理不构成听音。

每个平台分别要求已启用开关、有效当前账号及可信录音映射。酷狗准入还要求已知正曲长。平台开始任务独立，不由最终媒体 URL 的交付方独占；同一遍可向多个平台上报。

计量使用播放器位置、曲长、真实播放状态、已知速率与单调时钟，区分实际听音秒数 `Listened` 和媒体进度 `MediaListened`。只有连续运行区间累计，位置进展分别受墙钟与速率约束；暂停、缓冲、seek 和换曲由播放器观察边界收束，不能补报跳过的媒体时间。输入位置与时长为有限非负值，速率为有限正值，不设任意曲长或倍速上限。

每个逐平台 attempt 保存准入前累计作为基线，结束时冻结准入后的累计及全遍累计、结束位置、速率、原因和发生时间。换 URL、quality 或交付方是否保留一遍由同一 occurrence 的播放事实决定，不通过页面重绘重建实例。歌曲资料更新通过 `UpdateSelection` 更新当前歌曲，不替换 entry。

## 来源事实

来源在选择 occurrence 时绑定；搜索保留真实关键词，集合保留平台、类型及 ID。后续映射或换交付方不将当前浏览页覆盖到已开始的一遍。

推荐来源只接受当前活跃协调器为对应 entry 提供的 `MusicRecommendationFeedback`，保留真实 context 与逐曲 metadata；持久队列标签不能制造活跃 proof。上游没有给出来源字段时不补造，最终平台编码归共同 Node 配方。

## 平台边界

所有反馈操作都经过同一 `MusicPlatformClient`，原生不保留平台 HTTP、QIMEI 或 NCBL 编码副本。

| 平台 | 当前协议 |
| --- | --- |
| 网易 | 本地持久准入到 `NeteasePlaybackOutbox`；上传前 `feedback.qualify` 核对原账号，`feedback.upload` 提交中性事件。 |
| QQ | `feedback.prepare` 取得 transient session；结束实际听音至少一秒时执行 `feedback.send`，最终 `feedback.release`。 |
| 酷狗 | 开始与结束均执行 `feedback.send` 并要求 `confirmed` 回执，最终 `feedback.release`；独立账号和开关决定准入。 |

平台失败保留固定错误码，不阻止正常听音，不转换为另一平台成功，不记录凭据、请求正文或响应正文。远端 confirmed 只表达对应协议回执，不证明个人排行刷新或统计次数。

## 结束与生命周期

自然结束、错误、用户切曲和中断分别形成当前结束原因。`Finish` 冻结该遍事实，等待原开始任务后，仅向已准入且账号、开关仍有效的平台发送结束；迟到回执只属于原 attempt。每个 QQ／酷狗 session 在结束或退休后释放。

账号变化、禁用开关和 `Invalidate` 退休对应 attempt，取消其工作并跟踪真实释放。网易授权变化同时取消上传并串行清除待发，不把旧账号事件转给新账号。

`DrainAsync` 等待已登记反馈任务并排空网易待发。`PrepareShutdownAsync` 先形成 `interrupt` 结束、停止新准入，再完成 drain 与 outbox 关闭准备；`DisposeAsync` 退订设置通知并释放资源。共享数据库由 App 排空后释放。最小化到托盘只隐藏窗口，继续观察实际播放。

## 网易安全待发

- 仅保存原账号身份、同意 revision、录音、配对 ID、发生时间及必要来源和事件字段，不保存 Cookie、token 或设备材料。
- 开始先耐久保存；结束更新同一配对。上传按 start、end 顺序，start 确认后才发送 end。
- 上传前完成账号资格核对，并先将事件耐久标记为 `inflight`。调用上传后失败或回执未知时删除整对，不重放可能已发送的事件；未进入发送边界的准备失败仍可保留安全未发记录。
- 初始化删除 `inflight`、空配对和超过七天的记录，再尝试 drain。原账号不匹配、开关关闭或同意 revision 不成立的记录被清除，不跨账号恢复。
- 启动、真实反馈事件及显式 drain 驱动发送，不建立业务重试定时器，不设事件数量或单遍资料配额。

收藏与歌单同步由独立 `MusicLibrarySyncService` 承担，见[曲库同步](music-library-sync.md)。
