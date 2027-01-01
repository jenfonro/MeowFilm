# 共享 SQLite 存储契约

每个 App 数据根在 `storage-v1/` 下物理分离为两个职责清晰的在线 SQLite 数据库（格式版本均固定为 `user_version = 1`）：

| 数据库角色 | 文件路径 | `application_id` | `synchronous` | 初始化锁 / 维护锁（仅 Windows 与桌面 Node） | 承载内容 |
| --- | --- | --- | --- | --- | --- |
| **Data（永久数据与运行态）** | `storage-v1/meowfilm-data.sqlite3` | `0x4D464442`（`MFDB`） | `FULL`（`2`） | `data-initialize.lock` / `data-maintenance.lock` | 用户设置、账号凭据、收藏、历史、书架／进度、净化规则、音乐永久歌曲库／歌单／队列／历史／排除／同步／本地歌词／播放反馈设置、脚本安装与私有状态 |
| **Cache（可重建缓存）** | `storage-v1/meowfilm-cache.sqlite3` | `0x4D464348`（`MFCH`） | `NORMAL`（`1`） | `cache-initialize.lock` / `cache-maintenance.lock` | TMDB／豆瓣元数据缓存、图片缓存索引、在线歌词缓存、高潮副歌缓存、音频文件与取址缓存、源匹配／源发现缓存、调色板缓存、账号详情缓存、首页展示快照 |

iOS 原生客户端、Windows 原生客户端及同一 App 内的 Node 运行器按各自 owner 职责连接这两个库；iOS 和 Windows 各自使用本机数据根，不通过 SQLite 文件跨设备共享。锁文件名为 `<role>-initialize.lock` / `<role>-maintenance.lock`（`role` 取 `data`/`cache`），由 Windows `NativeDatabase` 与 Node 桌面驱动 `packages/storage/src/sqlite-worker.js` 各自按角色计算并保持一致；`@meowfilm/storage/schema` 的 schema 身份不含锁字段，iOS 不使用锁文件。

## 分角色分平台 Schema 组织与产物隔离

- Schema 源码按数据库角色与真实归属拆分：
  - `packages/storage/schema/data/{core,runtime,shared,music,windows,ios}/`
  - `packages/storage/schema/cache/{core,runtime,shared,windows,ios}/`
  严禁将双端表混装到同一份产物中，也严禁在 `cache` 库建立指向 `data` 库的跨库外键。
- 唯一生成与静态校验入口为 `scripts/storage/generate-schema.py`（支持 `--check` 门禁，在内存 SQLite 中验证可执行性、外键合法性、核心表 `storage_identity` / `owner_revisions`、全表 `STRICT`、全部含 `node_id` 表的 value-tree 主键末列与复合父外键，以及经 `SAVEPOINT` 写入验证的根节点／边拓扑、父节点存在性、非负数组索引和值类型互斥约束、`snake_case` 命名、全部外键子列被非部分索引前缀覆盖和零冗余前导重复显式索引）。表归属从各源文件所在目录层推导：外键不得指向目标顺序中更上层的表，`windows_`／`ios_` 表前缀与对应平台目录层双向一致。门禁拒绝 `shape_mask`／`null_mask` 列、`*_extensions` 列或表、`ALTER`／`DROP`／`PRAGMA user_version`，以及缺少 `_ms` 的 `_at`／`_until`／`_time` 时间点列；`*_at_ms`／`*_until_ms` 必须为 `INTEGER`。日历日与时长列不按时间点列处理。
- 固定输出六份独立产物（并同步两份 iOS 镜像）：
  - `packages/storage/generated/schema-data-standalone.sql`（40 表 / 12 索引）、`schema-cache-standalone.sql`（14 表 / 9 索引）（`core + runtime`）：独立 Node 运行器与验收工具使用。
  - `packages/storage/generated/schema-data-windows.sql`（127 表 / 57 索引）、`schema-cache-windows.sql`（54 表 / 44 索引）（`core + runtime + shared + music + windows`）：Windows 原生客户端嵌入资源与 Windows Node 运行器校验使用，不得包含任何 `ios_*` 表。
  - `packages/storage/generated/schema-data-ios.sql`（126 表 / 57 索引）、`schema-cache-ios.sql`（51 表 / 37 索引）（`core + runtime + shared + music + ios`，同步镜像至 `native/MeowKit/Sources/MeowStorage/Resources/storage-data-schema.sql` 与 `storage-cache-schema.sql`）：iOS 原生客户端与 iOS Node 运行器校验使用，不得包含任何 `windows_*` 表。
- `@meowfilm/storage`（目录按职责分为 `packages/storage/src/{engine,schema,query,values}/`）由运行器装配根调用 `createStorageHost({ driver, initialize, target, observer })` 构造宿主（`target` 为 `standalone | windows | ios`，schema SQL 缓存归宿主实例），宿主按 `openDatabase(dataRoot, { role: 'data' | 'cache' })` 分别打开与校验双库，`close()` 等待全部连接排空；运行时业务模块由装配根显式注入 `openDatabase` 函数给各自构造入口。任一库的根 schema identity（`application_id`、`user_version = 1` 与 `storage_identity.schema_hash`）不匹配即启动失败，不执行数据库升级。

## 存储格式与边界

- 开发期数据库 `user_version`、内部业务记录的 `schema` 及同义格式 `version` 统一固定为 `1`，不因功能开发递增，不维护历史格式或迁移链。表定义只保留当前模型；固定版本号不代替产品身份、实际字段与关系约束的校验。并发控制的 revision／generation／队列序号，以及第三方协议或工具产物版本，不属于存储格式版本。
- 应用内部业务记录和结构化缓存必须使用手写、规范化的 SQLite `STRICT` 关系表、typed columns、外键、唯一约束、索引及有序子关系；所有持久化时间点列统一使用 `INTEGER` UTC 毫秒（`*_at_ms`）；音乐队列／历史／相似推荐共用内容寻址表 `music_play_contexts(context_id TEXT PRIMARY KEY)` 消除重复列；跨端同域表（影视源与统一 `film_favorites` 收藏、小说书源／书架／阅读设置、音量、音乐歌曲／队列／历史／上下文、搜索策略、播放设置与音源／录音排除、音乐账号、反馈平台开关与按曲库／平台／账号／远端 ID 标识的歌单重建抑制关系 `music_sync_suppressed_remote_collections`、图片／歌词／高潮复合主键缓存）仅保留双端真实共同读写的列，单端特有字段及语义差异表严格落在对应平台专属表／子表（如 `windows_novel_book_extras`（含 `subline_ratio`、`in_title_zone`）、`windows_novel_preferences`（含默认 64 的小说专属 `search_concurrency`、默认 10 的 `auto_switch_concurrency`）、`windows_novel_click_area_actions`、`windows_novel_search_clean_rules`、`windows_novel_book_candidates`／`windows_novel_book_candidate_extras`、`ios_novel_preferences`（含默认 64 的小说专属 `search_concurrency`、默认 10 的 `auto_switch_concurrency`）、`ios_novel_search_purify_rules`、`ios_novel_reading_extras`、`ios_novel_click_area_actions`、`ios_novel_progress_extras`、`ios_film_player_preferences`（含默认关闭的 `auto_picture_in_picture`、`background_playback`）、`windows_music_song_local_files`、`{windows,ios}_music_play_context_extras`、`windows_music_{queue,history_playlist}_source_kind`、`ios_music_{queue,history_playlist}_extras`、`windows_app_search_history`、`ios_search_history`、`ios_music_search_policy_extras`、`ios_music_fm_selections`、`windows_cached_music_lyric_word_extras`；在线歌词音译列 `romanization` 已归入共享表 `cached_music_lyric_lines`）。Windows 小说候选缓存位于 rebuildable cache database，按作品 identity 与来源身份／revision 组织书籍声明字段及必要 typed 扩展，不保存正文或来源定义；阅读字重由共享 `novel_reading_settings.font_weight` 唯一持有。
- 严禁整份业务对象序列化为 TEXT/BLOB 保存，也严禁使用伪关系 JSON-AST 投影框架与整区文档翻译壳（禁止 `shape_mask`／`null_mask`、禁止由 JSON 往返生成的 `*StorageRecords`／`MusicPersistenceAdapter`／`MusicLibraryProjection` 胶水、禁止原生业务与存储层保留 `MJ`/`LJ`/`JsonNode`/`JsonObject`/`JsonElement`/`JSONEncoder`/`RuntimeValue` 整区文档中转、禁止写入前整表回读再 Diff 或非清空路径整表 `DELETE FROM` 重插、禁止给内部业务表加泛化 `*_extensions` 槽位）。
- 有界 typed value-tree relations 仅允许用于极少数真正动态的第三方脚本或外部规则／元数据扩展（如 LX 脚本 KV／声明扩展、Reader 书源规则／变量、Cat 配置、TMDB／豆瓣未知扩展字段、第三方音乐源未知元数据字段、导入小说规则扩展）。
- JSON 仅作为网络、Node/原生私密 IPC、脚本 API、构建元数据与用户明确导入／导出的交换格式；编码或解码 JSON 以形成 API 快照时不表示数据库储存 JSON 文档。
- 第三方脚本自有 private volume 由脚本及宿主文件 capability 按第三方约定管理，不由应用把 JSON 文件禁令扩展到第三方格式，也不以扩展名过滤其内容。用户选择导出的 JSON 文件为正常外部交换文件。
- 真实源代码、媒体、图片及其他不可变/流式二进制资源按所属资源 owner 使用文件；数据库保存强类型索引和身份，不将大块媒体嵌入 JSON。
- 应用持有的 Cookie、Token、密码及其他可恢复凭据以普通明文 typed fields 存放在 `meowfilm-data.sqlite3` 的所属业务表，与记录 revision 同一事务提交。无 Keychain/DPAPI 凭据副本、应用加密层、本地密钥文件或额外解锁口令。系统沙箱、文件权限、账号授权隔离、撤销及日志脱敏仍然生效。

## Owner 与并发写入

影视设置的七个规范 owner key 为 `cat.sources`、`pan.accounts`、`tmdb`、`douban`、`film.rules`、`film.preferences`、`film.video-sources`；键名不带版本后缀。

| 数据类别 | 目标库 | 唯一业务 owner | 可写参与方与协作 |
| --- | --- | --- | --- |
| 通用和平台设置 | `data` | 端侧原生设置 owner | iOS、Windows 与 Node 直接读取同一 SQLite；UI 写设置后向运行器发送仅含块名和可选细分目标的变更通知，驱动定向更新，不做全局重载 |
| TMDB／豆瓣设置与元数据缓存 | 设置→`data`；缓存→`cache` | 设置归端侧或独立运行器 owner；缓存归 Node metadata owner | App 模式由客户端写 `data` 库设置表，运行器读取；运行时元数据缓存由运行器 cache owner 写 `cache` 库 `metadata_cache_*` |
| 网盘凭据 | `data` | 原生 Pan credential owner | UI 原生保存，Node 登录/刷新后经 provider 单项 revision CAS 回写；`pan_accounts` 行 CAS 与 `owner_revisions('pan.accounts')` 递增同处原子事务 |
| 音乐账号凭据与详情缓存 | 凭据→`data`；详情缓存→`cache` | 原生账号 owner | Node 执行外部认证/刷新配方但不另存账号；原生 owner 对同一 SQLite 行提交并发布授权 lease。外部 JSON 账号导出仍由用户显式触发 |
| 运行器脚本安装/私有数据 | `data` | 每个脚本/runtime owner | 运行器持有安装关系、每键 typed KV 与源码身份；宿主 private volume 文件 API 只代表第三方脚本自管文件，不等于其业务 JSON 成为数据库 payload |
| 音乐/影视/小说持久业务 | `data` | 对应平台业务 owner | 共享 SQLite 强类型事务入口，不保留 JSON-AST 投影或整表回读 Diff |
| 可重建展示/媒体/取址/首页缓存 | `cache` | 对应平台缓存 owner | 独立写 `meowfilm-cache.sqlite3`，按表大小/TTL/owner policy 回收，不与永久业务争抢写锁或检查点，不另设文件 JSON cache store |

SQLite 写事务序列化物理修改；跨 owner 的 stale-write 防护由 `owner_revisions(owner TEXT PRIMARY KEY NOT NULL, revision INTEGER NOT NULL CHECK (revision >= 1))` 纯整数 CAS 与具体行 revision 实现。不得用全库一个共享内存快照覆盖其他 writer；禁止跨文件双写和把两个 owner 合并成一个无边界 writer。仅已授权 owner 可获得对应 repository/capability；这是应用层权限，不声称 SQLite 表级 ACL。

`PanStore.update` 在一个 `BEGIN IMMEDIATE` 事务中按 provider、`account_revision` 和 `row_revision` 执行行 CAS，推进 `row_revision`，随后原子递增 `owner_revisions('pan.accounts')` 并返回目标单行；任何失败回滚整笔事务。owner revision 使用 `INSERT ... ON CONFLICT ... revision=revision+1`，不预读、不重试。账号替换推进 account revision，自动刷新保持账号身份；CAS 冲突后只重读目标 provider 并返回 `STALE_ACCOUNT`，不覆盖新账号。

## 共享设置直读与变更通知

Windows C#、iOS Swift 和 Node 使用各平台本机 `<dataRoot>/storage-v1/meowfilm-data.sqlite3` 中相同的 typed 关系作为设置事实源，通过独立连接与 WAL 读写分离协作。App 模式由原生宿主初始化双库，Node 以 `storageInitialize: false` 打开并校验，不经启动通道传输设置快照。两台设备不共享数据库文件。

| `owner_revisions.owner` | 关系 | App 中的写入所有权 |
| --- | --- | --- |
| `app.cache` | `app_cache_settings` | 原生通用「缓存控制 / 缓存管理」写入图片与影视视频容量上限（`image_cache_limit_mb` 默认 `0` 且 `0` 为不限制；`film_video_cache_limit_mb` 默认 `1024` 且 `0` 为关闭视频硬盘缓存；`film_video_memory_buffer_mb` 为可空整数 `32..4096`，`NULL` 表示平台默认（Windows `512 MB`、iOS `256 MB`），硬盘缓存关闭时生效且导出省略 `NULL`），带 `owner_revisions('app.cache')` CAS |
| `cat.sources` | `cat_settings`、`cat_providers`、`cat_mappings`、`cat_mapping_aliases`、`cat_scripts` | App 由原生写入来源意图；Node 直读并与 `cat_installations` 安装事实合并，安装事实归 `cat.native` |
| `pan.accounts` | `pan_accounts` | 原生手动保存／清空；Node 扫码及刷新凭据按账号与行 revision CAS 回写 |
| `tmdb` | `tmdb_settings` | 原生写入，Node 直读 |
| `douban` | `douban_settings` | 原生写入，Node 直读 |
| `film.rules` | `film_rule_groups`、`film_rules` | 原生离线保存非空 `pattern` 行及原始 `flags`／`replace`；Node 将 `overridden=1` 的组与共享默认规则合并，统一执行正则／文本归一化与编译 |
| `film.preferences` | `film_preferences`、`film_preference_items` | 原生写入；Node 读取选源策略 |
| `film.video-sources` | `film_video_sources`、`film_video_actions`、`film_video_methods`、`film_video_probe_steps` | 原生写入；Node 读取配置并按当前猫源启用状态筛选 |
| `novel.sources` | `novel_sources`、`novel_source_definition_nodes`、`novel_source_probe_steps` | 双端原生书源 owner 写入；Node 直读目录，并在实际执行所选来源时懒解码定义 |

上表 key 均不带版本后缀。`film.video-sources` owner revision 为 0 表示尚未初始化，此时运行器枚举启用且就绪的猫源站点；初始化后的配置行保留原始内容，在读取可用源时按最新 `catEnabled` 动态过滤，停用再启用猫源不会丢失已有视频源设置。

猫源设置与安装关系位于 `data/runtime/12_cat_runtime.sql`：`cat_scripts` 是来源名称、类型、地址／内容哈希、启停及输入 revision 的唯一配置事实；`cat_installations` 只保存实际源码身份、版本、更新时间与装载状态，站点及能力由其所属关系保存。客户端从运行器状态取得只读目录，不另存安装或站点镜像；`film_video_*` 保存视频源选项、排序与检测，`film_source_deletions` 保存用户删除意图。添加来源按归一化 `sourceUrl` 或本地文件内容哈希命中已有安装时原位更新，清除该安装的删除记录并保留已有视频源开关与排序。

影视收藏由原生 owner `film.playback.library` 写入共享 `film_favorites`，主键 `target_id` 满足 `CHECK (target_id LIKE 'work:%')`；可选 `tmdb_*`、`douban_*` 与 `site_*` 列保存真实上游引用，`site_detail_id_kind`／`site_detail_id_text` 保留字符串与数字详情 ID 的区别。运行器 `data/runtime/20_film_playback.sql` 中的历史、人工匹配、屏蔽与点映选择同样以带 `work:` 前缀的 `target_id` 约束持久归属。

猫源、网盘和影视设置装配以 `configurationOwner: 'native' | 'runtime'` 显式选择写入所有权。App 使用 `native`，独立运行器使用 `runtime` 和独立 schema；App 模式的猫源意图、网盘手动设置、元数据、影视规则和偏好 HTTP 写接口返回 `PERMISSION_DENIED`。双端书源配置均由原生 owner 直接保存于共享关系，不另设运行器配置写入模式。

小说共享关系位于 `data/shared/26_shared_novel.sql`。`novel_sources` 保存安装身份、单源 revision、管理字段和 `sort_order REAL`，Windows `double`／iOS `Double` 的 `order` 保留小数语义；配置修改与 `owner_revisions('novel.sources')` CAS 在同一事务提交。`novel_source_definition_nodes` 仅保存第三方开放定义，按来源保留精确数值与扩展类型；名称、分组、启停和排序等管理操作只修改关系列，不向定义树回灌元数据。编辑／导出按需投影管理值，不把投影覆盖原定义。`enabled`、`enabled_explore`、`enabled_search` 分别保存总开关、发现开关和搜索开关。`detection_result` 与 `detection_checked_at_ms` 同为 NULL 或同为非 NULL；最近一次探测的有序步骤由 `novel_source_probe_steps` 按安装身份关联，随源删除。探测结果与实际开关变化在同一事务提交；只有开关变化才推进单源 revision、写云同步 outbox 并通知运行器。检测状态与步骤只留在本地，不随书源定义或云同步传输；个人数据导出／导入传递 `enabled_search`，不包含本机检测状态与步骤。运行器先读取目录，在实际使用单源时解码其定义；坏定义以该源的 `CORRUPT_STORAGE` 报告，不阻断健康来源，也不以空树覆盖原值。

阅读背景图是用户设置，使用 `novel_reading_settings.background_image_blob BLOB` 与排版字段一并提交。跨端 `meowfilm.settings` 交换以 `backgroundImage` Base64 表示该二进制值；书源项的 `order` 使用数值，`novel.rules[]` 的启用字段为 `"isEnabled"`。JSON 仅存在于交换边界，不形成内部配置文档。

原生保存完成后，通过 `POST /v1/settings/changed` 发送块名及细分目标，不发送设置值、密码、Cookie 或 Token。具体字段与绑定行为以 [HTTP 通知契约](../runtime/runtime-bridge.md#设置变更通知) 为唯一来源。普通保存与运行器应用分别结算，通知失败不回滚已提交值；未启动时不为通知启动运行器，下次启动直接读取最终关系行。需要同步猫源状态的操作等待单次通知发布屏障后再读取状态，不重复发送仓储通知。通知仅更新受影响的设置与绑定逻辑，不执行全局重载；设置修改不打断已发出的普通短请求，新请求使用新配置。账号切换／失效仍按账号所有者完成权限撤销与物理排空。

## 事务、耐久与故障

- 统一连接 PRAGMA 基准：`foreign_keys=ON`、`trusted_schema=OFF`、`journal_mode=WAL`、`wal_autocheckpoint=0`、`auto_vacuum=INCREMENTAL`、`busy_timeout=5000`、`temp_store=MEMORY`、`cache_size=-16384`；其中 `data` 库固定 `synchronous=FULL`（`2`），`cache` 库固定 `synchronous=NORMAL`（`1`）。SQLite 是本机事务型数据库；WAL 不意味着多主高可用或跨设备集群。
- **错误分类与准入**：Windows、iOS、Node JS 与 Node C++ 引擎统一将 `SQLITE_CONSTRAINT (19)` 映射为 `Constraint` / `STORAGE_CONSTRAINT`（与并发版本冲突 `Conflict` / `STORAGE_CONFLICT` 分离）；Node 引擎读（`query`/`snapshot`）、写（`execute`/`transaction`）两条车道各自串行，不设排队上限、不按字节记账、不深拷贝请求对象（调用方交出后不得再修改）。Windows 原生 `NativeDatabase` 的读、写通道各自容量为 128（`MaximumPendingOperations`），不含字节配额；iOS 原生 `SQLiteDatabase` 与 Node iOS binding 均不叠加手工字节或队列配额。
- **热路径执行边界**：
  - 常规读写查询与事务直接运行在已打开连接、有界 Prepared Statement 缓存（LRU 256）和 SQLite WAL + `busy_timeout=5000` 之上；严禁在每次普通查询/写入前重复执行文件系统扫描或获取跨进程维护锁。
  - Windows / Node 侧的角色独立维护锁（`data-maintenance.lock` / `cache-maintenance.lock`）仅在开库（open）与周期维护（`wal_checkpoint(PASSIVE)` / `incremental_vacuum`）时获取；iOS 原生单进程沙箱直接依赖容器隔离与 SQLite WAL / `busy_timeout=5000`，不再维护额外的 `.lock` 文件。
  - 端侧原生数据库引擎（Windows / iOS）与 Node 公共运行器均采用 WAL 读写分离：只读查询走独立只读连接（`ReadOnly` + `PRAGMA query_only=ON`，单语句读无事务开销，多表读使用 `ReadSnapshot` 显式只读快照），写事务仍在单一写 lane 串行提交，避免长写事务阻塞首页、搜索和播放读取。
- 普通打开只处理当前格式身份（`application_id`、`user_version = 1` 与 `storage_identity.schema_hash`）、连接与文件边界，不执行全库存量外键数据审计或内存重跑整库 DDL 对比；外键约束在写入时生效，所选关系在实际读取时解析。原生与附属运行器不重复审计全库业务内容，见[拒绝条件与数据消费边界](validation-boundaries.md)。
- 短事务保持同步一致性；单个用户动作涉及的字段、子关系、缓存索引和 revision 一并提交。UI/Node 之外的长计算或网络等待不得持有写事务。请求按读取窗口和查询边界执行，不为单条记录读写强制物化整表。
- 已确认保存以事务 COMMIT 成功为准，不能只表示进入内存队列。进程被强制终止或 iOS 从后台被清除后，已提交事务由 SQLite 的正常 WAL 恢复保留，未提交事务不成为半份业务记录；正常退出、终止回调、checkpoint 或 vacuum 均不是已提交数据耐久的前提。播放／阅读进度等高频状态可以按业务定义合并保存，但尚未提交的最近变化不承诺在强制终止后保留。SQLite 事务恢复不属于旧 schema／旧数据迁移。
- Node 存储请求一经受理即执行到底，事务返回真实提交结果；存储不提供请求取消。关闭先拒绝新任务、等待已受理操作完成并释放连接，不额外调度 checkpoint／vacuum 或等待维护锁；应用维护仅在运行中按阈值尝试。原生 driver 禁用 SQLite 关闭时 checkpoint；桌面 Node driver 的连接关闭由 `node:sqlite` 管理，不把其内部行为当作应用保存回执。共享写入口在 iOS SQLite queue 和 Windows/Node worker lane 上串行，跨进程维护使用角色独立文件互斥。
- 初次新建只允许当前固定 schema。空新路径可以初始化；已有空文件、身份/版本/hash 不符、损坏或孤立 WAL/journal 失败关闭，保留现场。不探测旧 JSON、兼容旧 DB、迁移、双写、回退或自动删除已有用户数据。
- 空间不足、只读、锁竞争、I/O、损坏、并发冲突与约束冲突以稳定错误分类返回；业务记录损坏不得伪装为空配置。缓存可按所属表的明确边界重新生成，且 `meowfilm-cache.sqlite3` 异常不得破坏或删除永久数据库 `meowfilm-data.sqlite3`。
- 真实性能须用目标设备、正式平台 driver 和代表性数据验证；schema、编译或内存 driver 测试不证明设备 I/O 时延。

端侧数据库结构、driver、启动生命周期与已实测行为分别见 [iOS 存储](../ios/storage.md)、[Windows 本地存储](../windows/protected-storage.md)；运行器的启动通道和具体变更通知见 [Runtime bridge](../runtime/runtime-bridge.md)。

普通开库只核对当前数据库身份、schema hash 与连接配置，不执行全库 `foreign_key_check` 或业务关系扫描；写事务启用外键约束，所选业务关系在实际消费处解析。

### 影视播放 owner 分拆与启动隔离

`film.playback.library` 与 `film.playback.session` 是相互独立的 CAS owner：前者仅提交影视收藏及其库关系，后者仅提交会话、历史、人工匹配和屏蔽等播放态；两者分别使用 `owner_revisions`，不得以共享快照或单一 revision 代替。两者 schema version 均固定为 `1`，不识别旧版本或迁移字段。

任一数据库在启动时降级（无法打开、身份校验失败或 schema 不匹配）时，应用只进入隔离的 shell，禁止业务读写；用户可从 shell 发起明确的数据重置，重置完成并重新初始化后才恢复业务。不得以空库、默认值或缓存内容掩盖降级状态。

设置转移导入采用 omit-preserve 语义：输入中省略的 owner、字段或集合保持目标现值；仅对导入载荷明确提供的值执行 CAS 提交。空集合只有在载荷明确声明为空时才清空，不把缺失字段解释为删除。

### 启动门禁与主动修复
双库（永久库与缓存库）任一打开、身份或 schema 校验失败时，应用进入隔离维护外壳，不装配业务模块或运行器。维护页初始界面不展示按角色拆分的底层诊断行，仅呈现统一损坏提示与维护操作（开始修复、清空全部数据、重试启动、退出应用）。

主动修复在数据根临时目录 `tmp/storage-repair/<repairId>/` 隔离执行双库候选构建、资源对账与未知路径扫描，预览阶段不修改线上文件：
- **永久库（`meowfilm-data.sqlite3`）**：健康时保留原库（`keep_healthy`）；异常且可读时按现行 Schema 经单事务拓扑导入抢救可识别表与列（`restore_schema_known`），不可读时新建空库（`fresh_empty`）。提交替换前归档原件及伴随文件至 `storage-v1/repair-archive/`。内部瞬态安全边界表（含未决出箱 `sync_outbox_events` 与平台同步围栏／待决／反馈出箱）静默丢弃不计入用户可感知丢失项；音乐同步的单槽 `confirmation_*`、两通道 `overwrite_*_digest` 和按平台保存的 `approved_confirmation_token` 均清空，修复不能重授已审阅的写权限。
- **缓存库（`meowfilm-cache.sqlite3`）**：不再固定整库与全部资源目录丢弃，按三态处理：
  - 健康时完整保留缓存库与全部已知缓存资源目录（`keep_healthy`），仅清理已知布局外的未知目录与未知杂文件；
  - 异常但可读时按现行 cache Schema 在暂存区重建并保留可识别缓存表与列（`restore_schema_known`），提交前将旧缓存库暂存备份以支持安装失败回滚；
  - 物理损坏或不可读时新建空缓存库（`fresh_empty`），并在提交时精准清空非空的 `resources-v1/{artwork, music-audio, film-video}`。
- **资源索引安全边界**：缓存库按现行 Schema 重建时，对 `resources-v1/artwork`（`cached_images`）、`resources-v1/music-audio`（平台音频缓存索引表）与 `resources-v1/film-video`（`film_video_cache_entities` / `film_video_cache_blocks` / `film_video_route_entities`）逐组对账：单组索引表因缺失必填列或读取中断失索引时仅清空对应资源子目录（并清理联动父表／路由表），保留其余索引完好的子目录；索引表成功导入时在候选库剪枝非法或磁盘缺失的悬空索引行（重算影视视频缓存 `stored_bytes` 并清理无块实体），提交时按候选库引用差集精准清理孤儿文件与内部瞬态文件。
- **已知布局白名单与未知路径清理**：`<dataRoot>` 顶层仅 `storage-v1`、`resources-v1`、`tmp`、`music`、`cat` 为已知目录；`storage-v1/` 下 `repair-archive` 目录与双库主体及伴随文件（Windows 另含 4 个 `<role>-{initialize,maintenance}.lock` 锁文件）为已知布局；`resources-v1/` 下仅 `artwork`、`music-audio`、`film-video` 为已知子目录；`music/sources`、`cat/sources`、`cat/volumes` 为已知脚本与私有卷目录，永不扫描 `repair-archive`、`tmp`、`music/sources`、`cat/sources`、`cat/volumes` 内部。其余未知目录、未知文件及不遵循自有命名格式的杂项按不跟随符号链接原则识别并在确认修复时清理（符号链接仅移除链接本身）。
- **无法识别数据分类汇总与免二次确认**：修复预览不再展示可正常恢复的明细，仅将所有无法识别、损坏跳过或将被清理的数据库对象与未知路径按结构特征归类为五个大类（音乐、影视、小说、通用、未知），界面仅展示非零分类汇总与条数并支持点击展开／收起明细。若扫描产出 0 条无法识别项，则免二次确认直接完成提交修复并自动重新启动进入主界面；仅当存在 ≥ 1 条无法识别项时才停在修复预览页等待用户「确认修复」或「取消修复」。

## 设置导入回执与小说规则约束

整机设置导入按字段消费并返回结构化 `SettingsTransferReceipt`。回执分别统计 `applied`、`unchanged`、`removed`、`unadopted` 及运行器告警；字段省略表示不改变现值，显式空数组才清空对应集合。完整有效清单（D2）只替换其负责范围，含有效与无效项的混合清单（D3）仅采用有效项并保留未列出的兄弟项；非空且全部无效时零写库并保留原数据。各 owner 只处理本端安装范围，不因一个坏项拒绝整份导入或把非法字段报告为存储损坏。

导入成功只表示本地事务已提交；运行器通知另行报告已生效、未启动或失败，不回滚本地提交。重复导入等值项记为 `unchanged`，不推进 owner revision。书源纯排序调整不推进单源 `revision`；内容、启停或定义变化才推进。`novel_rules.timeout_ms` 必须为正整数且不超过 `3000`，schema `user_version` 保持 `1`。

## `meowfilm.settings` v1 个人数据交换

`personalData` 是可选的跨端个人数据块，缺省块导入采用 omit-preserve。其 `music` 包含按稳定身份去重的 `songs`、`playContexts`、`queue`、`historyDays`、`historyPlaylists`、`collections` 与 `networkPlaylists`；`film` 包含 `favorites`、`history`、`manualMatches` 与 `blockedSources`；`novel` 包含 `books` 及含 `sublineRatio`、`inTitleZone`、`variables` 的 `progress`；另含 `searchHistory`。各集合按稳定身份增量合并，输入缺失保留既有记录，显式空集合按对应集合语义处理。

`personalData.cloudSync` 只交换可迁移连接设置：提供者、模式、端点／路径、账号凭据及音乐同步／小说跟随偏好。源端未配置连接时省略该块。WebDAV `credentials_hidden=1` 时不输出地址或凭据明文，使用 `meowfilm-sync-v1:` 前缀承载 HKDF-SHA256 派生密钥保护的 AES-256-GCM 密文连接包；跨端按同一协议互认。导入先验证并解密，再排空既有连接、断连并写入草稿配置，由首次连接屏障接管后续连接。`device_id`、`cached_token`、`last_server_seq`、`enabled`、`server_role`、迁移态及 `sync_outbox_events`、`sync_peer_cursors`、`sync_domain_cursors`、`sync_tombstones` 四张运行态表严格隔离，不随个人数据导出或导入。网络 URL 导入正文上限为 64 MiB。`music_accounts.share_enabled` 永不导出。

## 播放设置与同步边界

共享播放偏好由原生所有者按设置作用域提交，显式设置导入导出遵循同一字段与归属。音乐 `music_playback_settings` 的 `show_main_lyric/show_translation/show_romanization` 默认分别为开、开、关；`music_playback_lists` 的 `lyricPriorityOrder` 默认依次为 `karaoke/translation/romanization/origin`。队列与历史不保存音乐播放秒数。Windows 可重建的播放地址及自定义请求头按 `account_scope/song_id/entry_kind/signature` 共同保存、读取及级联删除。

影视弹幕的共享单例为 `film_danmaku_settings`，字段语义见[影视播放](film/playback.md#弹幕)。人像防挡仅由 iOS 播放器偏好所有者写入 `ios_film_player_preferences.danmaku_person_mask`（默认关），弹幕设置只组合观察并转交变更。默认倍速分别由 `ios_film_player_preferences.default_rate` 与 `windows_film_player_preferences.default_rate` 持有，临时手势倍速不入库。

`music_accounts.share_enabled` 默认关；`sync_profile`、`sync_outbox_events`、`sync_peer_cursors`、`sync_domain_cursors`、`sync_tombstones` 承载多后端同步配置、强类型脏指针出箱（零 `payload_json`、`state IN ('pending', 'inflight')` 与 `available_at_ms` 窗口隔离）、对端水位、域游标及删除墓碑，详见[多后端多端同步与多用户共享](sync-multiuser.md)。VIP 权益及到期时间以各端现有账号详情为准，不另存第二份。

## 搜索缓存

可重建库按查询保存类型化行与有序子关系；不保存请求凭据、完整来源响应或整包展示 JSON。TTL 按结果写入时间计算，读取只更新最近使用时间。开库清过期一次；读取发现对应查询过期即删除；写事务清过期并按 `last_used_at_ms` 从旧到新淘汰，直到条数和估算字节同时达标。删除父查询级联删除子项，不用后台计时器。

| 所有者 | 隔离与恢复边界 | TTL | 上限 |
| --- | --- | --- | --- |
| Node 影视 | 规范化词、来源指纹、完整规则执行 revision（SHA-256 十六进制文本）、TMDB 配置指纹；恢复源游标、站点项、TMDB 项、轮次及两种视图的已结算顺序 | 60 分钟 | 64 个查询、16 MiB |
| 原生音乐 | 账号或匿名作用域、单曲／歌单类别、词与平台启停、排序及分页策略签名；恢复平台进度、融合序、曲目及录音来源、有序歌手 | `music_search_policy.songs_cache_minutes` 或 `playlists_cache_minutes` | 64 个查询、16 MiB |
| 原生小说 | 词、书源身份／启停／revision 与净化规则指纹；保存各源完成状态、分页游标及各成功页的有序书籍 | 30 分钟 | 48 个查询、12 MiB |

影视搜索的 `film_search_cache_orders` 按 `(cache_key, kind, position)` 保存最近一轮已结算的 `display_key`，`kind` 为聚合视图 `aggregate` 或原始视图 `raw`。两套顺序与父查询同事务提交、计入 `estimated_bytes` 并随父查询级联删除。投影前恢复已结算顺序，未完成轮次的新增项不提前锁位。

首轮结算时，若站点与 TMDB 均无结果、至少一个站点失败、没有成功站点页且元数据查询也未成功，删除同键检查点，读取时也不视为命中。成功空页、部分成功与未完成检查点仍可复用。

小说搜索按源在 `cached_novel_search_sources` 保存下一页 `next_page`（从 1 开始）与可继续状态 `has_more`（默认 0）。成功页和对应游标一并提交；后续页失败不丢弃已有结果。恢复时按真实分页状态继续，不用结果非空推断还有下一页。

小说搜索结果中的书源动态变量由 `cached_novel_search_book_variables` 按 `(query_text, sources_fingerprint, installation_id, book_url)` 归属到父书目，使用与 `novel_book_variables` 相同的受限值树和节点类型列 `kind`，不存整包 JSON。变量节点与书目一并提交、计入查询的 `estimated_bytes`，冷命中时随书目还原，删除父书目时级联删除。

音乐来源的第三方扩展仅用受限 value-tree 表达；`cached_music_search_item_source_extras.kind` 为查询类别，`value_kind` 为节点值类型。原生必须按歌曲及来源各自的 `artist_position` 还原有序歌手，不把展示串当作结构化输入。

影视偏好 `film_preferences.history_fast_start` 为整数布尔列，默认 `0` 并受 `CHECK (0, 1)` 约束；属于跨端 `film.preferences` 整机导出、导入及云同步字段。

可重建缓存库的 `film_video_episode_entities` 以 `(target_id, episode_scope, entity_id)` 为主键，记录作品集身份与视频缓存实体的关联及其展示／路由元数据。该 `STRICT` 表通过 `entity_id` 外键引用 `film_video_cache_entities(entity_id)`，删除缓存实体时 `ON DELETE CASCADE` 清理关联；实体索引支持级联与按作品集检索。缓存损坏修复将其作为视频缓存关系表一并清理，不影响永久库数据。
