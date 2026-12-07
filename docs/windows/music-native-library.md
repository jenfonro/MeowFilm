# 原生音乐状态 owner

集合分类、内容所有权及订阅副作用以[共同歌单契约](../common/music/playlist-ownership.md)为准；本页记录 Windows owner、命令和持久格式。

## 责任

音乐永久数据由七个聚焦的异步领域服务持有：

| 服务 | 目录 | 责任 |
| --- | --- | --- |
| `MusicSongService` | `Music/Library/Songs/` | 唯一歌曲仓库、来源归属与资料采用 |
| `MusicCollectionService` | `Music/Library/Collections/` | 收藏、自建歌单、网络歌单引用与同步关系 |
| `MusicQueueService` | `Music/Library/Queue/` | 队列、当前 occurrence、推荐会话与 checkpoint |
| `MusicHistoryService` | `Music/Library/History/` | 按日播放历史与历史歌单 |
| `MusicPreferencesService` | `Music/Library/Preferences/` | 音质、目录源、搜索及历史、元数据、外观、设备、桌面歌词与播放上报开关 |
| `MusicExclusionService` | `Music/Library/Exclusions/` | 来源级与单录音级持久错源排除 |
| `MusicLocalLyricsService` | `Music/Lyrics/Services/` | 手工本地歌词及通用时间轴 |

服务借用 App 的永久 `NativeDatabase`，不另建音乐数据库或释放 App 数据库。默认 scope 为 `local`，普通业务不经 Node 读写。领域服务直接通过 `ReadAsync`／`ReadSnapshotAsync` 和 `WriteAsync` 消费强类型 SQL 与领域记录；数据库通道负责串行写入及 WAL 只读快照，不建立全局曲库门锁或同步阻塞读取。脚本安装与私有 KV 归公共音乐模块。

### 公开边界

调用方显式注入所需服务。集合由 `MusicCollectionService.ListCollectionsAsync`、`GetCollectionDetailAsync`、`CreatePlaylistAsync` 等操作管理；队列由 `MusicQueueService.ReplaceQueueAsync`、`AppendQueueAsync` 等操作管理；歌曲批读与采用由 `MusicSongService.ReadSongsAsync`、`AdoptSongsAsync` 完成。错误以强类型异常传播，不向 UI 返回存储正文、凭据或内部异常文本。

`AppendQueueAsync` 在唯一串行写边界核对 `expectedVersion`，创建独立 occurrence 并将整段按输入顺序插在当前曲之后，一次原子事务、一次版本递增；当前曲、模式及旧优先队列保留，新段优先于旧 priority。空队列选中首曲且 priority 为空，不调用媒体播放。失败原子回滚、不分批落盘。

普通 `music.queue.append` 接受 `songs/context/next`，保持完整 `entryIds` 回执，不使用调用方传入的 `expectedVersion`。普通与完整入口、返回结果、控制 area 和歌曲记录均不设人为字节或歌曲数量上限，空输入不允许。队列当前 schema 为 1，entry 只存 `id/songId/context`，读取时由唯一歌曲仓库投影资料。

## 唯一当前数据库

音乐原生 owner 借用 App 的永久 `NativeDatabase`（`meowfilm-data.sqlite3`），由官方 `Microsoft.Data.Sqlite` 10.0.15／SQLitePCLRaw 2.1.13 的 NuGet 资产提供 SQLite；不单建音乐数据库。当前双库统一 schema 见[共享存储契约](../common/settings-storage.md)。

| 关系 | 内容与索引 |
| --- | --- |
| `owner_revisions` | 以 `music.library:<scope>` 维护纯整数 owner revision；真实变更同事务推进 |
| `music_songs` | 永久 UUID、类型化单曲字段、统一录音匹配键 `match_key`、固定 `baseline_duration`、封面 URL 与精确查询索引（本地文件授权 locator 位于 Windows 专属子表 `windows_music_song_local_files`） |
| `music_song_sources` 及来源资料子关系 | 来源稳定键、song_id 外键、平台／原生 ID／必要变体和顺序；已登记来源不可删除或重绑 |
| `music_play_contexts` | 内容寻址（SHA-256 `context_id`）播放上下文去重表（搭配 Windows 专属子表 `windows_music_play_context_extras`），供队列与历史各表外键引用并按需清理孤立行 |
| 队列、历史、集合及偏好专属关系 | 类型化控制字段、按身份组织的有序成员和引用；不嵌入歌曲实体 |

所有永久库连接使用 WAL／FULL，同库原生和 Node writer 以短事务及纯整数 owner revision CAS 协作。一次提交只更新本轮实际改变的歌曲、来源、控制关系与 revision；路径、维护锁、备份和故障语义见[存储](protected-storage.md)。

普通读先取得 owner revision，再按实际动作读取所选 area／关系／成员；显式诊断导出才展开所有 area。history 列表只读摘要与计数，详情只展开所选分页，恢复校验所选完整 archive 和当前队列，播放记录只合并当天真实字段。

完整覆盖设置只消费旧 schema/revision；准确成员删除按原表键执行。局部写入保留未提供的列与未读关系，不把部分投影当完整 previous 覆写无关表项。所选内容、全量覆盖和局部字段更新在提交中显式区分，仍与同一 owner revision 在同一 CAS 事务提交。

普通歌曲读按 ID／来源键取得相关歌曲；命令的逐记录工作集只保留本轮读写，发布的长期 reader 不缓存全库歌曲。

- 控制与单记录的内存／协议投影保留实际字节和深度预算；数据库使用手写强类型 `STRICT` 固定列及关系表，不为内部设置建泛化扩展槽或保存整份 JSON。owner 状态仍须满足 scope／revision。
- 仅在实际 getter／command 处校验当前动作涉及的 area；未知 area 不获得命令权限，也不阻断其他 area，未修改值原样保留。脚本实例私有存储不在此库。
- 缺少可选 area 表示该 area 尚未创建；已有 `null`、错误类型或错误 schema 不是空状态，在实际消费时明确失败，不写回修复或覆盖为空库。
- 不在加载／每次提交时遍历所有 area 或要求歌曲等于 Normalize 投影。所选歌曲身份、录音唯一 owner、队列引用／current、修订与账号绑定仍须成立；持久化的非法策略不当作用户写入参数返回。整库同步仍核对其实际遍历的集合／绑定／journal 关系。
- 未选坏记录不阻断无关操作；该记录的 UUID、来源键或本地文件身份被再次选中时明确失败，不另建 owner 或重绑来源。封面策略只应用本次集合成员；显式全库策略变更由其消费者读取全部歌曲。
- 本代次已验证且不会删除的歌曲关系无需在小型控制提交时重复查询，新增关系仍核对真实记录；队列加载／导航与引用校验不会因消费边界收窄而取消。

歌曲与来源读取使用数据库异步只读快照；模块先封闭业务入口并排空已准入操作，再由 App 释放借用数据库，不把本地等待取消当成物理读取完成。

当前控制 area：

```text
library
library-sync
queue
history
native-source-exclusions
online-settings
native-catalog-source
native-official-sources
native-quality-policy
native-metadata-policy
native-appearance
native-device-settings
native-search-policy
native-search-history
native-local-lyrics
native-desktop-lyrics
playback-settings
```

全局图片由唯一 `ArtworkService` 与 `SQLiteArtworkDiskStore` 管理，索引为缓存库 `cached_images`，原字节目录为 `resources-v1/artwork/`。展示歌词由 `MusicLyricsCache`／`LyricsCacheStore` 独立保存在 `cached_music_lyrics`、`cached_music_lyric_lines`（含 `romanization`）、`cached_music_lyric_words` 及 `windows_cached_music_lyric_word_extras`，采用 30 天 TTL 和单条 1 MiB 上限。全局图片与音乐播放缓存不共用配额或清理入口，歌词与音频各自管理有效期和容量；音乐清空播放缓存保留全局图片，手工歌词仍为永久业务数据。完整资源契约见[展示资源](../common/music/presentation-resources.md)。

脚本安装与私有 KV 由[公共音乐模块](../runtime/music-script-runtime.md)唯一持久化。
各服务只读取当前格式数据库，不检查或承接历史脚本条目。
`native-source-exclusions`（永久库 `music_source_exclusions`，由 `MusicExclusionService` 管理）保存 schema 1、revision、items，统一承载 2 层可逆持久错源（Tier 1 `songId × provider × platform` 与 Tier 2 单录音 `recording:<sourceKey>`，并保护唯一主录音不被误排除），每项包含 songId/provider/platform/providerName/title/artist/at。
同身份幂等添加，只显式 remove 解除，不随缓存清理删除；不设业务字节或条数上限。

## 在线设置当前格式

`online-settings` 的当前格式为 schema 1，消费以下必需字段：

```json
{
  "schema": 1,
  "revision": 0,
  "lyrics": true
}
```

- 缺少该 area 时，`music.settings.get` 返回上述缺省 `settings`，不制造 area 或写入数据库。
- `music.settings.save` 必须携带 `ifRevision` 和 `lyrics`，未消费请求字段不影响当前动作；成功保存推进一次 revision，旧 revision 返回 `REVISION_CONFLICT`。当前动作不消费全局音源选择，已有同名扩展不赋予该设置音源控制权。
- 已存在该 area 时在实际读取／保存处校验必需字段：schema 必须是数值 1（`1.0`／`1e0` 同值可读），revision 为合法安全整数、lyrics 为布尔值；未消费的额外请求字段不作为拒绝条件，也不持久化扩展槽。未知 schema、重复属性及实际使用的坏字段明确失败，原记录不覆写。
- 读取和重启不写入；保存通过数据库单写通道和 `ifRevision` CAS 在同一原子 SQLite WAL 事务中写入实际控制变更。
- 相关持久化与 CAS 行为通过正常构建产物的 `--debug` 模式结合 `/debug/v1/storage/query` 与分类日志实跑核对（见[Debug 模式实现说明](debug-mode.md)）。

## 浏览数据源设置当前格式

`native-catalog-source` 的当前格式为 schema 1：

```json
{
  "schema": 1,
  "revision": 0,
  "platform": "wy"
}
```

- `music.catalogSource.settings.get` 返回 `settings`；缺少该 area 时返回上述缺省值，读取不写盘。
- `music.catalogSource.settings.save` 消费 `ifRevision` 和 `platform`，未消费请求字段不持久化；平台仅允许 `wy/kg`；revision 不符返回 `REVISION_CONFLICT`，同值保存不写盘，改变平台只推进本设置的 revision。
- 该偏好只控制首页与频道，不改详情资源平台、账号、搜索偏好、音源启停或在线设置；唯一 writer 仍是本 owner。

## 官方音源设置当前格式

`native-official-sources` 的当前格式为 schema 1：

```json
{
  "schema": 1,
  "revision": 0,
  "enabled": ["wy", "tx", "kg"]
}
```

- `enabled` 是 `wy`、`tx`、`kg` 的无重复子集；空数组表示三平台全部关闭。
- 缺少该 area 时，`music.officialSources.settings.get` 返回上述 revision 0、三平台全开的缺省 `settings`，不为读取创建或写入文档。
- `music.officialSources.settings.save` 必须携带 `ifRevision` 和 `enabled`；`ifRevision` 与当前 revision 不符时返回 `REVISION_CONFLICT`，成功保存只推进本设置的 revision。
- 该设置独立于 `online-settings`、`native-quality-policy` 和 `native-metadata-policy`，不复用它们的启停字段或改写音质、歌词／封面设置。
- 缺省读取、独立启停与全关及重启恢复通过正常构建产物的 `--debug` 模式实跑核对（见[Debug 模式实现说明](debug-mode.md)）。

## 曲库当前格式

内部持久化为 schema 1 强类型关系表；控制 area 名称仅表达原生命令投影，不表示整份 JSON 文档。`MusicCollectionService` 按实际动作读取集合、成员、账号绑定与同步意图，`MusicQueueService` 管理独立队列 revision。公开关系满足：

- 唯一收藏集合为 `favorites`，普通自建歌单使用稳定本地 ID。
- 集合顺序、队列 entry 和历史只存永久 songId 引用；独立 occurrence 不能按同录音合并。资料补全不推进队列版本。
- 账号与绑定使用真实 `wy/tx/kg` 平台及账号身份，远端集合与成员 locator 原样保存；本地 ID 不冒充远端权限。
- 歌曲来源键不能跨记录重绑，临时 URL、凭据与请求签名不进入歌曲记录。
- `music_songs`、来源子关系和本次实际变化的集合／队列状态在同一事务提交，未变化内容不清空重插。

### 网络引用字段与回执

`networkPlaylists` 是独立数组，每项消费以下字段：

```text
id platform remoteId name cover count revision present subscription intent
```

- `id` 固定为 `network:<platform>:<remoteId>`；`platform` 允许 `wy/tx/kg/kw/mg`。`remoteId` 使用共同平台结果中的非空定位字符串，原生不猜测数字格式、长度、字符集或前缀。
- `cover` 是清理后的公开 URL；`count` 是非负展示整数，不表示本地成员数量。该类型不消费 `songs/order/bindings` 扩展，也不因此登记成员或获得写权限。
- `present` 是本地引用可见性。`subscription` 为 `null` 或 `{accountId,present,locator}`；账号必须对应 `library.accounts[platform]`。平台适配器将 `locator` 投影为订阅配方实际使用的 `listId/creatorId/creatorListId` 字段，按独立关系列保存，不持久化未消费展示字段或整份 JSON；定位字符串保持原值，额外输入字段不导致拒绝。实际平台写入配方归 Node。
- `intent` 为 `null` 或 `{accountId,present}`，记录已绑定账号的明确本地操作。即使当时开关关闭也保留意图，但不发请求；重新开启时交给原同步协调器先拉取。未绑定的纯本地引用没有账号意图。
- 取消后仍需基线、意图或耐久 fence 的记录以 `present=false` 保留；公开列表不显示它。无这些关系的纯本地记录可直接移除。

`music.library.list` 返回自管与网络两种视图。网络视图为 `{id,kind:"network",platform,remoteId,name,cover,count,revision,editable:false}`。`PlaylistRow` 将它投影至独立 `NetworkPlaylists` 和“网络歌单”导航分组；`Playlists` 仅供自管列表与单曲添加菜单使用。

网络命令：

| 命令 | 参数 |
| --- | --- |
| `music.library.network.list` | 可选 `offset/limit` |
| `music.library.network.get` | `platform/id`（远端 ID） |
| `music.library.network.save` | `platform/id/name`，可选 `cover/count` |
| `music.library.network.remove` | 本地 `id/ifRevision` |

`get` 返回 `{present,collection}`；不存在时 `collection=null`。保存／取消返回本地 `{ok:true,collection,present,localSaved:true}` 及独立 `sync`：关闭时为 `{ok:true,state:"local-only"}`；开启时为原协调器的状态回执或 `{ok:false,code}`。同步状态可能为 `partial`，不能仅凭其顶层 `ok=true` 宣称官方同步完成。

Catalog 的 `music.catalog.playlist.save` 只转交上述元信息命令，不生成 stage 或读取平台成员。完整 stage 的 `commit` 仅支持 `play/next`。网络详情通过 `catalog-playlist/<platform>/<remoteId>` 打开，每次重新进入请求 `refresh=true`，不恢复旧详情页缓存。收藏／取消按钮和卡片菜单使用同一引用命令；普通 Library detail／成员编辑／改名／删除原集合入口对网络 ID 返回 `READ_ONLY`。平台订阅及 WY 实时 token 能力见[原生同步](music-library-sync.md)。

## 统一歌曲与录音分组

共同匹配、固定基准、永久身份、资料不足与多候选规则以[歌曲仓库契约](../common/music/smart-playback.md#歌曲身份与唯一仓库)为唯一来源。

- `NativeMusicSong` 是原生投影，保留 title、artist／artists、album、duration、cover_url 与 `sources`；来源项保留 `sourceKey/source/musicInfo`。
- `MusicSongService` 按永久 ID、SQL 来源、本地定位或录音候选索引读取单曲，批读使用 WAL 快照；采用平台资料时只更新真实变化，新记录在实际采用时分配 UUID。
- `localFileId` 是本地文件授权定位，不从永久 songId 反解文件。已登记本地 locator 复用其歌曲记录。
- 来源资料在采用时增量保存，提交后发布受影响歌曲 ID 的 `SongMetadataChanged`。封面按已保存 `MetadataPolicy` 在读取／投影时选择；图片加载成功不回写歌曲数据库，失败处理不制造永久失败集合。
- 目录、搜索、队列和播放使用 `MusicSongService.ReadSongAsync`／`ReadSongsAsync` 读取实际需要的 ID，不缓存全库、不持有 repository 全局锁，也不保留同步权威读取。
- 显式设置变更后按当前歌曲身份重新投影，旧行与旧请求不能覆盖更新资料；身份以实际歌曲、会话及策略条件核对，不使用数字过期票据。
- `MusicSongMatchStore` 的 `music.source-discovery.v1` 只保存 source discovery 状态，不复制完整 Song、重新生成身份或保存错源排除；2 层错源排除统一归属永久库 `music_source_exclusions`（`MusicExclusionService`）。同步检查点只保存类型化控制关系，引擎按来源键／永久 ID 读取当前歌曲，单次匹配只采用对应记录。

## 当前命令

曲库：

```text
music.library.list
music.library.detail
music.library.membership
music.library.search
music.library.create
music.library.edit
music.library.addSongs
music.library.removeSong
music.library.reorderSong
music.library.remove
```

队列与历史：

归档队列、播放日期分组、搜索历史及归档内的随机回退序列不按数量截断。历史列表沿现有每页 100 项协议完整读取；播放日期分组不等同于按当前时间计算的保留期。网易待发反馈仍保留独立的 7 天时间淘汰策略。

```text
music.queue.get
music.queue.peekNext
music.queue.mode
music.queue.playCollection
music.queue.replace
music.queue.append
music.queue.select
music.queue.remove
music.queue.reorder
music.queue.clear
music.queue.next
music.queue.previous
music.queue.step

music.history.get
music.history.list
music.history.detail
music.history.removePlaylist
music.history.restorePlaylist
music.history.recordPlayed
```

原生持续推荐由 `MusicRecommendationCoordinator` 调用 `MusicQueueService` 的强类型方法管理，页面不直接提交内部推荐状态。`SaveRecommendationStateAsync` 在同一次数据库事务中保存队列、会话和 checkpoint 变更，并核对当前队列 revision。候选选择与普通队列插入均创建独立 occurrence，不通过资料补全改写队列身份；完整批次不按字节或条数截断。

队列 checkpoint 只保存恢复所需来源、成员和选择，不拥有全局循环值；返回及保留当前 occurrence 的产品语义见[播放来源与自动续播](../common/music/playback-sessions.md)。特殊方式的进入与续取由当前活会话决定，不从旧条目 context 复活推荐来源。FM 与相似不捕获原队列恢复点，搜索只读候选同样不捕获。

Windows 推荐会话与返回点（checkpoint）已由 `MusicRecommendationStore` 持久化至永久库 5 张表 `windows_music_recommendation_{checkpoints,checkpoint_entries,checkpoint_lists,sessions,session_lists}`，支持冷启动恢复与离线保护 `returnQueue`；逐曲反馈 live proof 与在途请求不跨进程持久化。成功恢复后消费 checkpoint；恢复原队列、取消或退役按[推荐生命周期](music-recommendations.md)管理 checkpoint。

设置和歌词：

```text
music.settings.get / save
music.catalogSource.settings.get / save
music.officialSources.settings.get / save
music.quality.settings.get / save
music.metadata.settings.get / save
music.appearance.get / save
music.device.settings.get / save
music.search.settings.get / save
music.search.history.get / record / clear
music.lyrics.local.get / save / remove
music.lyrics.display.get / save
music.lyrics.desktop.settings.get / save
music.lyrics.parse
music.online.song
```

搜索设置读取可指定 `kind: songs|playlists`，只返回并消费对应分支；一种搜索不因未消费的另一分支损坏而失败。搜索、元数据和音质排序允许部分列表，设置页补全可选项只用于展示；未编辑的保存值与启用意图保持原样。

## Windows 外观值

`native-appearance` 使用 schema 1、revision CAS：`playlistView` 为 grid/list，`playerTheme` 为 starlight，`colorMode` 为 song/fixed；`colorPalette` 接受当前预设键或严格不透明 `#RRGGBB`（UI 提交统一大写），沿同一外观保存／权威重读路径消费。程序背景主题不属于音乐库，见[桌面接线](desktop-shell.md)。

`native-desktop-lyrics` 是独立 schema 1 area，含 `schema`、`revision`、`layout`（single/double）、`normalColor`、`highlightColor`，以及可选窗口 `geometry`。几何对象含显示器设备名 `monitor`、相对该显示器工作区左上角的 DIP 偏移 `x`／`y` 和 DIP 尺寸 `width`／`height`；不带几何的既有设置仍可读取。颜色为不透明 `#RRGGBB`，保存规范为大写；缺失 area 只读返回单行、普通色 `#FFB5C5`、高亮色 `#FFF2A8`，不迁移或重写其他 area。`music.lyrics.desktop.settings.save` 接受 `ifRevision`、三个原设置值和可选 `geometry`，返回权威 `settings`；未消费字段不作为拒绝条件也不持久化扩展槽；无变化不写盘。歌词校正、锁定与源译文开关不跨重启保存。消费者在成功回执或对应权威读取后才安装值，失败通过现有通知通道报告；具体窗口交互见[原生歌词应用链](music-lyric-application.md)。

## 事务、取消与关闭

- 各领域写入直接进入数据库单写通道，按 `expectedRevision`／`expectedVersion` 在同一本地 SQLite WAL 事务核对并写实际变更集；零变化不提交，事务失败原子回滚。
- 事务进入原子提交点后等待真实结算；状态冲突返回 `REVISION_CONFLICT`／`STORAGE_CONFLICT`，不提供“丢弃旧数据后继续”的回退入口。
- 模块关闭先封闭新业务，再等待已准入读取及事务真实结算；退役单向完成，新业务由新装配的服务接纳。
- 离页、切歌或切换查询只停止后续短请求，已在途请求正常完成；账号撤销与同进程重置按其生命周期排空。
