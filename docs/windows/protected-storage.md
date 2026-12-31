# Windows 本地存储

双库角色、固定格式、owner 与事务共同规则见[共享 SQLite 存储契约](../common/settings-storage.md)，资源撤权与排空模型见[架构与工程设计理念](../common/design-philosophy.md)。本页记录 Windows 驱动、锁与文件归属。

Windows App 在 `%LOCALAPPDATA%/meowfilm/aggregate/storage-v1/` 下物理分离为两个内部 SQLite 数据库（格式版本均固定为 `user_version = 1`）：

- **永久数据与运行态库 `storage-v1/meowfilm-data.sqlite3`**（`application_id = 0x4D464442`、`synchronous = FULL`、`data-initialize.lock` / `data-maintenance.lock`）
- **可重建缓存库 `storage-v1/meowfilm-cache.sqlite3`**（`application_id = 0x4D464348`、`synchronous = NORMAL`、`cache-initialize.lock` / `cache-maintenance.lock`）

原生 App owner 按数据生命周期分别借用对应的 `NativeDatabase`（`DatabaseRole.Data` 或 `DatabaseRole.Cache`）；随 App 启动的 Node Worker 通过受限私密启动管道，以相同数据根和平台 SQLite driver 打开同一对路径（`createStorageHost` + `@meowfilm/storage/native` 桌面驱动；其 `sqlite-worker.js` 与 `NativeDatabase` 各自计算同名 `<role>-initialize.lock` / `<role>-maintenance.lock`）。两端共享 schema identity、事务和持久事实，账号凭据与业务记录均归所属关系表。

Node 侧桌面驱动使用 `node:sqlite` 双 worker；跨进程文件锁由独立原生模块 `storage_native.node` 提供，锁文件名与 `NativeDatabase` 保持一致。

Windows 平台表定义按数据库角色与域组织在 `packages/storage/schema/{data,cache}/`，由 `scripts/storage/generate-schema.py` 生成两份独立产物并嵌入 `MeowFilm.Platform.csproj`：

- `packages/storage/generated/schema-data-windows.sql`（120 张 `STRICT` 表、54 个索引，嵌入逻辑名 `MeowFilm.Storage.data-schema.sql`）
- `packages/storage/generated/schema-cache-windows.sql`（30 张 `STRICT` 表、26 个索引，嵌入逻辑名 `MeowFilm.Storage.cache-schema.sql`）

两份产物均不含 `ios_*` 表，Windows 聚合运行器以 `target: 'windows'` 核对同一对 schema identity。第三方开放定义通过 `StorageValue` 与 `TypedValueNodes` 保存；内部类型、时间表示和格式拒绝条件遵循共享存储契约。

## 目录归属

- `MeowFilm.Platform/Storage/Engine/`：`DatabaseRole`、`IStorageDatabase`、`NativeDatabase`、`DatabaseSession`、`PreparedStatementCache`、`TypedValueNodes`、`StorageError.cs`（`StorageError`／`StorageException`；`SQLITE_CONSTRAINT` 统一映射 `Constraint`，写通道有界容量 `128`）
- `MeowFilm.Platform/Storage/Schema/`：`StorageSchema`（双角色嵌入资源加载与 schema identity/hash 校验）
- `MeowFilm.Platform/Storage/Files/`：`DatabaseDirectory`、`RawResourceDirectory`、`UserDataDirectory`、`WindowsStorageFiles`
- `MeowFilm.Capabilities/<Domain>/Storage/`：各业务域持久化仓库直接执行强类型 SQL ↔ 强类型领域/存储记录（`Film/Storage/`、`Pan/Storage/`、`Novel/Storage/`、`Music/Accounts/Storage/`、`Music/Feedback/Storage/`、`Music/Recommendations/Storage/`、`Music/Catalog/Storage/`、`Music/PlaybackCache/Storage/`、`Music/Library/Storage/`），音乐由 `MusicSongService`、`MusicCollectionService`、`MusicQueueService`、`MusicHistoryService`、`MusicPreferencesService`、`MusicExclusionService`、`MusicLocalLyricsService` 七个聚焦异步服务分别持有领域写入；进程内采用强类型 C# 领域模型，仅在外部 Node 边界与调试原始投影使用 `MusicNodeSongCodec`，存储层内零 `System.Text.Json` / `JsonObject` / `JsonNode` / `LJ` / 写入前整表回读 Diff 或非清空路径整表重插。

## 数据 owner

| 数据 | 目标库 | 写入 owner |
| --- | --- | --- |
| Windows 外观、窗口、关闭、媒体控制、全局搜索历史（`windows_app_search_history`）、字幕、语言、图片缓存容量上限（`app_cache_settings`）等 App 设置 | `data` | 对应原生 AppHost owner，写永久库 |
| 影视规则、来源意图、TMDB／豆瓣设置、小说来源配置、网盘凭据 | `data` | 原生领域 owner 写 typed rows；Node 只获得 capability 指定的读取或 provider 行回写 |
| TMDB／豆瓣 runtime metadata cache | `cache` | Node metadata cache owner 写缓存库 `metadata_cache_*` |
| 音乐账号与凭据、曲库、队列、历史、收藏、排除、同步、手工本地歌词、播放反馈设置与出站箱、FM 偏好 | `data` | Windows 原生音乐 owner 写永久库；Node 执行协议请求但不另存账号、曲库或第二事实源 |
| 全局图片缓存索引（音乐、影视、小说统一归属 `SQLiteArtworkDiskStore`） | `cache` | 全局 `SQLiteArtworkDiskStore` 写缓存库 `cached_images`（原字节在 `resources-v1/artwork/`） |
| 音乐在线歌词缓存、高潮缓存、音频文件/取址缓存、源匹配缓存、账号详情缓存与首页展示快照 | `cache` | Windows 原生音乐缓存 owner 写缓存库（`cached_music_lyrics*`、`cached_music_chorus`、`windows_music_*`） |
| 小说书架、阅读位置、变量、阅读设置与净化规则 | `data` | Windows 原生 Novel owner 写永久库共享 `novel_*` 表；Node runtime 管理被授权的来源执行状态，不复制原生书架 |
| Cat/music 脚本安装、source 执行私有状态、来源 Cookie、脚本 KV 与影视播放历史/匹配/屏蔽 | `data` | Node owner 写永久库对应关系表；源码文件仍留在对应 runtime 源码目录 |
| 原始图片、音频和其他二进制资源 | 文件目录 | 各资源 owner 使用 `resources-v1` 下的文件目录；SQLite 仅保存强类型身份、索引、时间和状态 |
| 用户显式导入／导出 JSON 与第三方脚本 private volume | 外部文件 | 外部交换或脚本自有存储，不属于应用内部 JSON 持久化禁令 |

原生 UI 可以直接写库，不依赖运行器在线。Node 登录／刷新网盘凭据等受信写入使用 provider revision CAS；设置成功通知只传块标识与可选细分目标，不带凭据或完整设置值。SQLite 串行化物理事务，纯整数 `owner_revisions` CAS 与具体行 revision 解决 stale-write；不以共享内存快照回写覆盖另一 writer。读写范围由受信 owner 契约限定，启动管道只传单行配置与就绪结果，不提供 SQLite 表级安全 ACL。

猫源配置 `cat_scripts` 位于 `data/runtime/12_cat_runtime.sql`，与只含运行器安装事实的 `cat_installations` 按安装身份关联；客户端只读运行器状态目录，不持久复制安装或站点镜像。视频源设置与检测保存在 `film_video_*`，删除意图保存在 `film_source_deletions`。原生影视收藏 owner 为 `film.playback.library`，`film_favorites.target_id` 以 `work:` 作品身份为主键，可选 `site_*` 列保留准确站点引用。历史、人工匹配、屏蔽与点映选择的 `target_id` 同样由 `20_film_playback.sql` 的 `work:` `CHECK` 约束，详见[共享存储契约](../common/settings-storage.md#共享设置直读与变更通知)。

`NovelSourceStore` 读写共享 `26_shared_novel.sql` 的 `novel_sources`／`novel_source_definition_nodes`，由原生 `novel.sources` owner 提交，管理列与定义树保持独立。`NovelLibraryStore` 将阅读背景图保存在共享 `novel_reading_settings.background_image_blob`。整机 `meowfilm.settings` 的 Base64、数值排序与规则启用字段遵循[共同交换契约](../common/settings-storage.md#共享设置直读与变更通知)；保存后使用 `RuntimeSettingsChange.NovelSources` 通知运行器直读，不传配置快照。

凭据字段与所属业务行同库同事务、纯明文保存。不使用 DPAPI、Keychain、数据库加密、应用层字段加密、密钥文件或额外解锁口令。保留用户私有目录隔离、owner 授权、撤销、HTTPS、错误封闭与日志脱敏。

## 事务与可靠性

`NativeDatabase` 采用 WAL 读写分离连接模型：写事务在单一 writer lane 串行执行，只读查询路由至独立只读连接（`ReadOnly` + `PRAGMA query_only=ON`），并内置有界 `PreparedStatementCache`（LRU 256）避免热点 SQL 重复编译。写连接打开时统一应用基准 PRAGMA：`foreign_keys=ON`、`trusted_schema=OFF`、`journal_mode=WAL`、`synchronous=FULL`（`data` 库）/`NORMAL`（`cache` 库）、`wal_autocheckpoint=0`、`auto_vacuum=INCREMENTAL`、`busy_timeout=5000`、`temp_store=MEMORY`、`cache_size=-16384`，并通过 `application_id`、`user_version = 1` 与 `storage_identity.schema_hash` 核对 schema 身份；只读连接配置 `busy_timeout=5000`、`foreign_keys=ON`、`trusted_schema=OFF`、`temp_store=MEMORY`、`cache_size=-16384`、`query_only=ON`。常规读写直接运行在已打开句柄之上，不执行每请求目录/文件 syscall，也不获取跨进程维护锁；仅开库与周期维护（checkpoint / incremental_vacuum）通过角色独立维护锁（`data-maintenance.lock` / `cache-maintenance.lock`）协调。数据库关闭先拒绝新操作并排空已接纳事务，然后释放连接；不在关闭时执行 checkpoint／vacuum。本地 SQLite 不等同于服务器集群或跨设备多主高可用。

`NativeDatabase` 与 `storage_native.node` 使用同名角色锁文件及 Win32 `LockFileEx`，锁定字节区间 `[0, 1)`，以共享读写／删除及 overlapped 句柄协调跨进程初始化和维护。非等待获取发生冲突立即返回忙碌；有界等待使用事件及 `WaitForSingleObject`，超时取消并结算锁请求后释放句柄，不使用 `Thread.Sleep` 或定时轮询。数据库公开读取入口为 `ReadAsync`／`ReadSnapshotAsync`，写入为 `WriteAsync`；调用方不通过同步读取或阻塞等待跨越数据库通道。

缓存按所属表／记录策略失效，`meowfilm-cache.sqlite3` 故障不破坏或删除永久库 `meowfilm-data.sqlite3`。图片、音频、源码等原始资源 bytes 使用文件目录，用户阅读背景图作为设置写共享 BLOB（在线展示歌词保存在缓存库 `cached_music_lyrics*`，手工本地歌词保存在永久库 `windows_music_local_lyrics*`）。`resources-v1` 是资源文件目录，不是第二份结构化数据库；`RawResourceDirectory` 读取时按文件存在性与记录字节长度 O(1) 校验（不做每读每写 SHA-256），`windows_music_audio_files` 仅保留长度与时间戳等实际消费列；所有运行期临时文件（含小说 WebView2 临时 profile）统一落在 `<dataRoot>/tmp` 并在启动时自动清扫。正常进程退出立即隐藏窗口并释放窗口附着、并行停止音视频内核、关闭 `NodeRuntime` 所属 Job 终止子进程树，随后先串行排空各模块 `PrepareShutdownAsync` 与 `AppSearchHistory`，再关闭双库句柄（不补存退出进度，不设秒数盲等）；同进程重置则经 `AppShutdown` 完成全量拓扑排空后再清除 `<dataRoot>`。

JSON 的外部交换及脚本私有卷边界遵循[共享 SQLite 契约](../common/settings-storage.md)。

## 清除本机数据

显式重置在所有 owner、Node runtime 和受理操作真实关闭后，清除当前应用拥有的数据根，再建立新的当前格式双库。该流程不是格式迁移或错误自愈；不探测、读取、转换、回退或自动删除旧存储路径，不触碰应用根之外的用户文件、第三方未纳管数据或其它产品数据。

## 数据根与隔离启动

数据根、单实例唤醒和运行器会话严格绑定：唤醒管道使用 `Local\` 前缀且每个 data root 独立，`sessionToken` 不落入用户设置。永久库或缓存库任一无法打开、身份／版本／Schema 校验失败或 SQLite WAL 文件头损坏时，AppHost 在创建业务 owner 与 NodeRuntime 前关闭两侧句柄并进入隔离维护外壳；此时不写 `database.ready`，不开放业务存储查询。维护外壳提供开始修复、清空全部数据、重试启动和退出应用：永久库需修复时原件归档至 `storage-v1/repair-archive`，缓存库按健康保留、可读时在暂存区按现行 Schema 重建并保留有效缓存表与资源、不可读时重建空库并清理失索引资源目录的三态处理；缓存重建提交前对 `resources-v1/{artwork, music-audio, film-video}` 与对应索引表（`cached_images` 映射 `<filename>.resource`、`windows_music_audio_files` 映射 `<file_name>`、`film_video_cache_entities`／`film_video_cache_blocks` 按复合主键 `(entity_id, block_index)` 对账）剪枝悬空行并精准清理失索引子目录、孤儿资源与内部瞬态文件，其余索引完好的子目录完整保留。已知布局白名单覆盖 `<dataRoot>` 顶层 `storage-v1`、`resources-v1`、`tmp`、`music`（`sources`）、`cat`（`sources`、`volumes`），以及 `storage-v1` 下的 `repair-archive`、双库伴随文件与 4 个跨进程锁文件（`data-initialize.lock`、`data-maintenance.lock`、`cache-initialize.lock`、`cache-maintenance.lock`）；白名单外未知路径及重解析点纳入无法识别列表并在提交时安全清理（不穿透符号链接／联接点）。修复扫描将无法识别或受损清理项按音乐、影视、小说、通用、未知五大类汇总并支持展开明细（不展示正常恢复明细）；当扫描结果为 0 条无法识别项时，免二次确认直接自动完成提交修复并重启进入主界面。

原生影视收藏由 `film.playback.library` owner 写入 `film_favorites`；影视与小说历史由历史页注入的可见期取消令牌约束，切换历史标签或离开页面停止对应新读取。
