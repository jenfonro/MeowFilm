# 本地存储

双库角色、固定格式、owner 与事务共同规则见[共享 SQLite 存储契约](../common/settings-storage.md)，资源退役模型见[架构与工程设计理念](../common/design-philosophy.md)。本页记录 iOS 驱动、装配和文件归属。

iOS App 的内部业务数据和结构化缓存物理分离为 Application Support 下 `meowfilm/storage-v1/` 内的两个 SQLite 数据库（格式版本均固定为 `user_version = 1`）：

- **永久数据与运行态库 `meowfilm/storage-v1/meowfilm-data.sqlite3`**（`application_id = 0x4D464442`、`synchronous = FULL`）
- **可重建缓存库 `meowfilm/storage-v1/meowfilm-cache.sqlite3`**（`application_id = 0x4D464348`、`synchronous = NORMAL`）

启动时，`MeowfilmResources.openValidatedDatabases(dataRootOverride:)` 分别校验两个角色，仅在全部成功时交付 `ValidatedStorageBundle`。任一库失败都先关闭已打开的句柄，再通过 `StorageStartupDiagnosis` 分别报告永久库与缓存库的错误，不创建业务 owner。双库通过后，`MeowfilmResources` 将对应角色的 `SQLiteDatabase` 显式交给各原生 owner。受信 Node runtime 经 `startRuntimeOnChannel` 构造 `createStorageHost({ target: 'ios', driver: createNativeStorageDriver })`，通过 App 私密启动描述符和原生异步 SQLite binding（`packages/storage/native/sqlite-storage.cc`）打开同一对路径；Node 侧经 `@meowfilm/storage/native` 的 iOS 驱动加载 `MeowStorageNative.framework`。两端使用各自的平台 SQLite driver，但共享同一对 iOS schema SQL、identity 和数据根。

## 数据模型与 owner

iOS 专属双库关系模式按数据库角色与职责分层位于 `packages/storage/schema/{data,cache}/`，由共享 schema 生成器合并并镜像至 `native/MeowKit/Sources/MeowStorage/Resources/`：

- `packages/storage/generated/schema-data-ios.sql` → `storage-data-schema.sql`（120 张 `STRICT` 表、54 个索引，含部分唯一索引、列级 `NOT NULL`／值域与 `CHECK` 约束）
- `packages/storage/generated/schema-cache-ios.sql` → `storage-cache-schema.sql`（28 张 `STRICT` 表、21 个索引，含缓存过期／淘汰与查询索引）

两份产物均不包含 `windows_*` 表。原生仓储以手写强类型 SQL 映射 Swift 模型，通过位置式 `SQLiteCursor` 解码；仅第三方开放定义和扩展使用 `SQLiteValueTree`，共同的数据模型边界见共享存储契约。

目录职责划分：
- `native/MeowKit/Sources/MeowStorage/`：`Engine/`（`SQLiteDatabase.swift`，支持 `.data` / `.cache` 双角色、零分配 `SQLiteCursor`、纯整数 `owner_revisions` CAS 与 `epochMillis` / `dateFromMillis` 辅助）、`Schema/`（`SQLiteSchema.swift`）、`Files/`（原始资源、文件读取与 `SQLiteArtworkByteCache`）、`Values/`（`SQLiteValueTree.swift`）、`Debug/`（`SQLiteDebugQuery.swift`）。图片字节契约 `ArtworkBytes`／`ArtworkByteCaching` 归 `MeowContracts`，`MeowUI` 仅消费契约，不依赖存储实现。
- `native/MeowKit/Sources/MeowMusicPlatform/`：`Contracts/` 提供唯一歌曲、队列、账号与播放值及 wire 编解码；`Platforms/` 负责平台传输与目录解码；`Accounts/` 的 `MusicAccountSessionService` 拥有 `music_accounts` 的凭据、授权与排空，`MusicAccountTransferService` 负责交换；`PlaybackCache/` 直接查询缓存索引，不维护全表内存镜像。
- `native/MeowKit/Sources/MeowMusicNativeService/`：`Application/MusicNativeApplication` 统一装配领域 owner；`Songs/`、`Preferences/`、`Library/`、`Sync/`、`Queue/`、`History/`、`Search/` 与 `Catalog/` 按实体及聚合提供服务和 Store，直接提交手写强类型 SQL。歌曲由 `MusicSongService` 管理，临时歌曲仅驻内存，收藏后晋升持久化；队列、历史与相似上下文落盘只引用已持久歌曲，FM 活队列不落盘。各聚合按自身 revision 执行 CAS，不使用全库快照 diff 或全局曲库锁。`Feedback/` 拥有反馈出站箱；`Playback/`、`Recommendations/`、`Lyrics/` 与 `Scripting/` 负责各自会话和外部能力。音乐播放位置仅驻内存。音乐和小说搜索使用可重建缓存库中的分层关系表，开库及访问时清理过期记录，写入事务按最近使用顺序淘汰，不设轮询。
- 各业务模块数据仓库独立收敛至强类型 `*Repository.swift` / `*Store.swift`（`FilmSettingsRepository`、`FilmFavoriteRepository`、`FilmSourceRepository`、`FilmPlayerPreferencesRepository`、`MusicAppearanceRepository`（外观设置入 `data` 库、歌曲调色板入 `cache` 库）、`MusicChannelSelectionRepository`、`MusicPreferencesService`、`NovelLibraryRepository`、`PlaybackVolumeRepository`），ViewModel / Store 不内联原始 SQL。搜索历史的 `SearchHistoryEntry`、`SearchHistoryStore` 与 `SearchHistoryRepository` 位于 `MeowMusicFeature/Search/`，读写永久库 `ios_search_history`。

| 数据 | 目标库 | 唯一 owner 与存储 |
| --- | --- | --- |
| UI 外观、音量、搜索、播放器与影视偏好 | `data` | 对应原生设置 owner 写永久库共享表（`music_appearance` / `ios_music_appearance_extras`、`playback_volume`、`music_search_*`、`ios_film_player_preferences`）；不使用 UserDefaults JSON 持久化 |
| 影视规则、猫源设置、TMDB／豆瓣设置、网盘账号 | `data` | `MeowfilmResources` 直接持有 `FilmSettingsRepository`，提交 typed rows 与 revision；Node 直接读取相同 SQLite 关系，在线网盘登录／刷新以 provider revision CAS 回写同一账号行 |
| 小说书架、进度、变量、阅读设置、净化规则与影视收藏／影视源 | `data` | iOS 原生业务 owner 写永久库共享关系表（`novel_*`、`film_favorites`、`film_source_deletions`、`film_video_*`） |
| 小说来源配置与开放定义 | `data` | `NovelSourceConfiguration` 是原生书源配置与 SQLite 读写的唯一 owner，写共享 `novel_sources`／`novel_source_definition_nodes`，配置与 `owner_revisions('novel.sources')` CAS 同事务提交；Node 只直读与按源懒解码 |
| 音乐账号、歌曲、来源、上下文、队列、历史、播放反馈设置与出站箱 | `data` | 音乐原生 owner 写永久库音乐关系表（`music_accounts`、`music_songs`、`music_play_contexts`、`music_feedback_platforms`、`music_source_exclusions`、`ios_music_*`）；未收藏临时歌曲仅归 `MusicSongService` 进程内存，不写永久 `music_songs`；Node 执行外部配方，不持久化第二份账号或歌曲事实 |
| 账号详情/权益缓存、歌曲调色板、图片索引、在线歌词、高潮缓存、音频文件/URL 缓存、来源发现与首页快照 | `cache` | 对应缓存 owner 写缓存库（`ios_music_account_details`、`ios_music_account_audio_levels`、`cached_images`、`cached_music_lyrics*`（共享 `cached_music_lyric_lines` 含 `romanization` 列）、`cached_music_chorus`、`ios_music_song_palettes`、`ios_music_audio_*`、`ios_music_source_discovery*`、`ios_music_home_*`） |
| Cat/music 脚本安装事实、source 执行私有状态、私有 KV、来源 Cookie 与影视播放历史/匹配/屏蔽 | `data` | 对应 Node owner 写永久库专属关系表；App 注入原生设置时，Node 不另存该配置 |
| TMDB／豆瓣元数据缓存 | `cache` | Node metadata cache owner 写缓存库 `metadata_cache_*` |
| 真实脚本源码、原始图片／音频等大文件 | 文件目录 | 保留各自 owner 的原始文件或流式资源目录；SQLite 只保存索引、身份和状态 |
| 用户主动导入／导出的交换文件 | 外部文件 | 由用户选择的文件流程处理；JSON 是允许的外部交换格式，不是内部数据库 payload |
| 第三方脚本私有卷 | 外部文件 | 由脚本及宿主现有文件 capability 管理；格式由第三方决定，应用不扫描或禁止其自管 JSON |

原生设置提交和运行器应用是两个独立结果。普通设置保存成功不等待网络或脚本装载；需要同步猫源状态的操作在本地提交后等待单次通知发布屏障；正在运行的 owner 收到不携带值的变更通知后，重新读取永久库中的最新行。SQLite WAL 事务串行化物理写入并天然保证原子性；业务 stale-write 通过纯整数 `owner_revisions` CAS 与具体行 revision 判定，不以整库内存快照覆盖其他 writer。受信 owner 契约限定可写关系和字段，但 SQLite 本身不提供表级应用 ACL。

猫源配置 `cat_scripts` 位于 `data/runtime/12_cat_runtime.sql`，与只保存运行器安装事实的 `cat_installations` 分工；客户端展示目录取运行器状态，不保留安装／站点镜像。`film_video_*` 保存选项、排序与检测，`film_source_deletions` 保存删除意图。影视收藏 owner `film.library` 以 `film_favorites.target_id` 为主键保存 `work:` 身份，附可选 `tmdb_*`、`douban_*`、`site_*` 上游引用；历史、人工匹配、屏蔽与点映选择的 `target_id` 同样由 `20_film_playback.sql` 的 `work:` `CHECK` 约束。共同层次和字段语义见[共享存储契约](../common/settings-storage.md#共享设置直读与变更通知)。

共享 `26_shared_novel.sql` 将来源管理列与开放定义树分开，`Double order` 直接保存为 `sort_order REAL`；管理更名、分组、启停和排序不回写定义树。定义只在当前来源的实际消费者需要时解码，单源坏值以 `CORRUPT_STORAGE` 隔离。阅读背景图与排版设置同事务写入 `novel_reading_settings.background_image_blob BLOB`。整机设置文件的 `backgroundImage` Base64、数值 `order` 及 `novel.rules[]` 的 `"isEnabled"` 遵循共同交换契约，外部 JSON 不成为内部存储文档。

凭据与所属业务同库、同事务，以明文 typed fields 保存于 `meowfilm-data.sqlite3`。当前设计不使用 Keychain 凭据副本、应用层加密、密钥文件或解锁口令。系统沙盒权限、账号 owner 授权、撤销、HTTPS 与日志脱敏仍生效。

音乐反馈开关使用共享表 `music_feedback_platforms(scope, platform, enabled, position)`，设备作用域为 `device`。音源与单录音排除共用 `music_source_exclusions`；`source_key` 为空表示音源级排除，非空时保存被排除录音的真实 sourceKey。`MusicAccountSessionService` 读写共享 `music_accounts`，账号替换先提交 `owner_revisions('music.accounts.v1')` CAS 事务再同步 Node 会话与排空；资料与权益缓存经 `MusicAccountDetailsStore` 持久化在 `meowfilm-cache.sqlite3` 的 `ios_music_account_details` 与 `ios_music_account_audio_levels`（按 `account_scope` 与 `user_id` 校验，资料 7 天、非 VIP 24 小时、VIP 按到期时间有效，刷新失败不写冷却期限）；整机设置离线导入跳过未变更平台，新增或变更凭据写入 `validated_at_ms = NULL` ，仅由用户主动刷新触发验号，不后台认证，不因失败删除账号。反馈出站箱 `ios_music_feedback_outbox` 绑定原账号 scope，音频文件缓存 `ios_music_audio_files` 按真实缓存身份与媒体事实保存。

`FilmSettingsRepository` 以具体 `RuntimeSettingsChange` 通知 `RuntimeSession`，后者对当前已连接或正在启动的会话发送 `POST /v1/settings/changed`；不为离线通知新建运行器。共享的七块 owner key 与关系映射见[共享存储契约](../common/settings-storage.md#共享设置直读与变更通知)，iOS 同样使用 `film.video-sources`。猫源管理等待一次通知发布后再同步状态；纯客户端偏好和测速结果不产生运行器通知。

`NovelSourceConfiguration` 保存后使用 `RuntimeSettingsChange.novelSources` 发送 `{block:"novel.sources",sections?,sources?}`，只携带变化范围。Node 更新目录及退休变化实例，实际执行时读取所选定义；运行器暂不可用或通知失败不撤销 SQLite 提交。

### 小说端侧扩展与设置交换

永久库中，`ios_novel_preferences` 保存自动换源总开关、默认 10 的 `auto_switch_concurrency` 及默认 64 的小说专属 `search_concurrency`，`ios_novel_search_purify_rules` 保存有序搜索净化规则，`ios_novel_reading_extras` 保存亮度、配色、上下边距、动画时长、自动阅读和点击区域模式，`ios_novel_click_area_actions` 按模式与区域记录动作。`ios_novel_progress_extras` 以书籍身份关联共享进度，保存行内偏移比例与标题区标记，随进度删除。

整机设置通过 `ios.novelExtras` 交换阅读扩展、点击区域动作、`autoSwitchSource`、`autoSwitchConcurrency` 与 `searchPurifyRules`，不把阅读进度作为偏好导出。导入时，范围在 100 至 900 的 `fontWeight` 优先于 `novel.reading.bold`；仅含端侧扩展的文件也可更新对应设置。导入后按涉及的领域刷新本地模型。

## 事务、性能与生命周期

`SQLiteDatabase` 与 `packages/storage/native/sqlite-storage.cc` 执行相同的 PRAGMA 基准：`busy_timeout=5000`、`trusted_schema=OFF`、`foreign_keys=ON`、`journal_mode=WAL`、`synchronous=FULL`（`data` 库）/`NORMAL`（`cache` 库）、`wal_autocheckpoint=0`、`auto_vacuum=INCREMENTAL`、`temp_store=MEMORY`、`cache_size=-16384`，并通过 `application_id`、`user_version = 1` 与 `storage_identity.schema_hash` 核对 schema 身份。错误分类将 `SQLITE_CONSTRAINT (19)` 统一映射为 `.constraint` / `STORAGE_CONSTRAINT`。

- **WAL 读写分离**：`SQLiteDatabase` 与 `packages/storage/native/sqlite-storage.cc` 均采用真正双连接 WAL 读写分离：串行写线程持有读写连接处理写事务与维护；独立只读线程持有只读连接（`SQLITE_OPEN_READONLY` + `PRAGMA query_only=ON`）处理并发 `query`/`snapshot`，不与写事务互斥；写事务内重入只读调用自动复用当前写连接以保持读己所写。
- **Prepared Statement LRU 缓存**：`SQLiteDatabase` 的读写连接及 `sqlite-storage.cc` 均维护有界 Prepared Statement LRU 缓存（上限 256 条、SQL ≤ 4096 字节、跳过 `PRAGMA`），复用句柄并在连接关闭前统一 `sqlite3_finalize`。
- **单进程沙箱简化边界**：iOS 原生 `SQLiteDatabase` 与 `RawResourceDirectory` 依托 iOS App 沙箱单进程隔离与 SQLite WAL / `busy_timeout=5000`，不执行宿主级的 `O_NOFOLLOW` / `chmod 0o600` / inode / `st_nlink` / `flock` 锁文件与手工写队列字节配额（`ownedBytes`）；每 64 次提交执行一次 `wal_checkpoint(PASSIVE)` 与增量 vacuum。Node 侧 iOS binding（`sqlite-storage.cc`）同样不做请求数/字节准入，由 `@meowfilm/storage` 的读写车道只排队、不设上限。
- **生命周期**：短事务只读取和更改对应实体及关系；无变化更新不增加 WAL。关闭先拒绝新任务、排空已受理事务、释放全部缓存语句并关闭双库连接，不在关闭时执行 checkpoint／vacuum。`SQLiteArtworkByteCache` 在缓存上限 `limitBytes == 0` 时跳过 `touchLRU`，正上限下将条件 LRU 更新按批异步刷写。缓存淘汰采用流式游标逐项删除，不将候选整表物化；淘汰期间仍受 owner 关闭排空约束。

图片、音频和脚本源码资源字节使用文件目录，用户阅读背景图作为设置保存在共享 BLOB，在线歌词行／词保存在缓存库 `cached_music_lyrics*`。原始资源目录（`resources-v1/`，含统一图片目录 `artwork`、音乐音频目录 `music-audio` 与影视视频目录 `film-video`）与应用统一临时目录（`<dataRoot>/tmp`，承载导入导出临时文件并在每次冷启动自动清扫）均标记 `isExcludedFromBackup = true`（不进入 iCloud 备份）。缓存库故障不能触发删除或重建永久数据库。WAL 是单机本地事务机制，不表示跨设备多主或服务器集群高可用。

临时目录由装配根实例按当前数据根创建，再以 `tempRoot: URL` 显式注入音乐账号交换、小说导出及整机数据交换等实际消费者。仅在该根下管理本次操作的临时目录，完成、取消或离页后清理；Feature 不读取静态可变数据根或调用静态配置入口推导路径。用户选定的外部目的文件不属于临时目录清理范围。

JSON 的交换用途与内部关系持久化边界遵循[共享 SQLite 契约](../common/settings-storage.md)。

## 本机数据清除

显式清除先持久记录重置请求并停止新任务准入，再完整等待音乐、小说、影视、图片／Web、存储与 `RuntimeSession.close()` 物理排空，随后清除应用自有数据根并在同一进程内重新装配当前格式双库、资源、业务 owner、运行器与主界面。`reset_user_data` 调试动作在完整流程结算后返回回执，不把取消信号当作资源释放。任一关闭、删除或新装配失败阻断继续启动，未完成请求由显式重试或下次冷启动的开库前屏障继续完成；不能让旧 owner 写入替代数据根。删除覆盖应用自有数据根（含脚本私有卷），不调用云端删除、不触碰外部文件及其他应用数据。清除须单独确认；损坏或格式不匹配不会触发自动清除。

系统强制终止不保证发送或等待 `willTerminateNotification`。已确认的保存依赖运行期间的 COMMIT；终止通知仅停止音乐，不承担全量异步保存和资源排空。

端侧共同边界见[共享 SQLite 契约](../common/settings-storage.md)，运行器 RPC 及能力边界见[公共 HTTP 契约](../runtime/runtime-bridge.md)。


## iOS 专属 Schema 与故障边界

`ios_film_player_preferences.video_scale` 取 `fit`、`fill`、`stretch`、`16:9` 或 `4:3`，`auto_picture_in_picture` 与 `background_playback` 均为默认 `0` 的布尔开关，并以 `CHECK (0, 1)` 约束保存；`ios_music_sync_selections` 的 `overwrite_favorites_digest` 与 `overwrite_playlists_digest` 分别记录收藏和歌单的一次性覆盖摘要，`approved_confirmation_token` 按平台行绑定账号与作用域。`ios_music_sync_state.confirmation_*` 保存当前单槽待确认信息；围栏 `from_overwrite` 区分需结算后关闭通道的覆盖写。主动修复清空覆盖摘要、待确认信息及各平台批准令牌。iOS 专属表的关系、部分唯一索引、过期／淘汰索引和 `#RRGGBB` 文本值域均在当前 v1 Schema 中一次性声明，生成 SQL 与资源镜像保持一致，不提供旧格式兼容。

`commitOwnerRevision` 在事务内以 `WHERE revision = ?` 执行 CAS，校验整数溢出并在冲突时返回真实错误；`SQLiteDebugQuery` 仅接受 `sqlite3_stmt_readonly` 判定为只读的语句。`PlaybackVolumeStore.onPersistenceError` 将音量持久化失败交给装配层通知，不把内存音量伪装为已保存值。

## 启动隔离

永久库或缓存库启动校验失败时，只显示维护页，不启动 Node、不发布 `database.ready`。双库修复三态、资源索引对账、已知布局白名单、五大类无法识别汇总与 0 条免二次确认共同契约见[共享 SQLite 契约](../common/settings-storage.md#启动门禁与主动修复)。修复与重置互相独立，生成预览不写重置标记；图片和播放缓存的单类清理不承担数据库重建。

iOS 端差异与边界：
- 已知布局白名单中 `storage-v1/` 仅包含 `repair-archive` 目录与双库主体及伴随文件（`-wal`/`-shm`/`-journal`），不含 Windows 锁文件；所有路径校验与未知项清理均基于 `lstat` 不跟随符号链接。
- 永久库修复安全边界跳过表为 `ios_music_feedback_outbox`、`ios_music_sync_fences`、`ios_music_sync_fence_members` 与 `sync_outbox_events`，并清空 `ios_music_sync_selections` 与 `ios_music_sync_state` 的覆盖摘要、待确认及批准令牌。
- 缓存库资源索引对账按 iOS 命名规范执行：`resources-v1/artwork` 对应 `cached_images.filename`（`<uuid>.bin` / `.part`），`resources-v1/music-audio` 对应 `ios_music_audio_files.file`（`<uuid>.{mp3,flac,m4a,wav,ogg,audio}` / `.part`），`resources-v1/film-video` 对应 `film_video_cache_blocks.filename`（`<64hex>-<index>.block` / `.<UUID>.tmp`）；清空失索引资源子目录后保持 `isExcludedFromBackup = true`。
- 0 条无法识别项时自动提交修复并重新启动；存在无法识别项时在预览页按非零大类折叠展示，确认修复、重试或清空后均重新校验双库并创建全新装配，安装完成才发布就绪；取消修复或主动退出清理未提交的暂存目录。


封面字节缓存的 LRU 访问时间以 `cached_images.updated_at_ms` 保存。定时刷写不取消自身；刷写使用 pending touch 快照，在 SQLite 写入提交成功后仅移除仍与快照时间戳相同的记录，失败则保留待后续刷写。
