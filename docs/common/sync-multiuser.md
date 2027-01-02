# 多后端多端同步与多用户共享契约

本文件定义跨端（iOS、Windows 与共用 Node 运行器）一致的多后端同步、多用户共享、权限边界、事件触发与迁移状态机契约。数据库物理分层与强类型约束见[共享 SQLite 存储契约](settings-storage.md)；运行器装配见[Runtime HTTP v1](../runtime/runtime-bridge.md)。

## 1. 存储后端与默认排序

同步能力支持三种存储后端，默认排序固定为 **`HTTP 服务` → `OpenList` → `WebDAV`**。三种后端均完整支持**单人模式**与**多用户服务器模式**；后端差异仅影响底层传输与远端存取，上层模式、客户端用户管理、共享权限与业务触发状态机保持一致。

| 顺位 | 后端 | 定位与存取方式 | 专属约束 |
| --- | --- | --- | --- |
| 1（默认） | `HTTP 服务` | 纯 JSON REST HTTP v1 协议（配套轻量无前端服务端，协议与 Schema 支持 1:1 平移至 Cloudflare Workers + D1） | 无文件、子目录或目录迁移概念；表单仅需服务地址、用户名、密码 |
| 2 | `OpenList` | 纯 OpenList 原生 REST API（`/api/auth/login`、`/api/me`、`/api/me/update`、`/api/fs/*`、`/api/admin/user/*`） | 建服要求 `/api/me` `role == 2`；托管用户硬判据为 `user.base_path === normalizePath(<serverRoot>/users/<username>)`；普通用户全部 `/api/fs/*` 使用相对 `/` 路径；连接包为标准 JSON |
| 3 | `WebDAV` | 标准 WebDAV（`PROPFIND`/`MKCOL`/`GET`/`PUT`/`DELETE`/`HEAD`） | 单人 `<basePath>/meowfilm-sync/`；服务器 `<basePath>/meowfilm-server/` 使用独立 `users.json`（`scrypt` 加盐哈希）并绑定 `server_username`；连接包采用 AES-256-GCM 加密（`meowfilm-sync-v1:` / `.mfsync`），导入端隐藏 WebDAV 地址与凭据明文 |

## 2. HTTP v1 同步协议契约

### 2.1 全局约定与安全边界
- **路由前缀与优先级**：所有端点挂载在 `/v1` 下；静态路由 `/v1/shared/manifest`、`/v1/shared/music-cookies` 优先级严格高于参数路由 `/v1/shared/{key}`。
- **规范化 JSON**：参与 `sha256` / `ETag` 计算的载荷采用 RFC 8785 (JCS) 风格 UTF-8 规范化序列化（对象键按 UTF-16 码点升序递归排序、数组保序、无额外空白、禁止 HTML 转义）。
- **请求体与批量上限**：请求体硬上限 `4 MiB`；`Content-Encoding: gzip` 解压后硬上限 `8 MiB`；`POST /v1/sync/push` 单批上限 `500` 条事件且客户端未压缩请求体不超过 `3 MiB`。`204` / `304` 及 `HEAD` 响应严禁带 `Content-Encoding: gzip` 或任何响应体字节。
- **弱验证器 ETag 与 304**：响应头 `ETag` 统一采用 RFC 9110 弱验证器 `W/"..."`（`GET /v1/sync/queues` 按 `summaryOnly=1` 与全量分离为 `W/"sum-..."` 与 `W/"full-..."`）；所有需鉴权端点恒先校验 JWT 与 `(username, user_id)` 身份再比对 `If-None-Match`；客户端按完整路径+查询字符串缓存 ETag。
- **不可变 `user_id` 与无失效改密**：密码使用 PBKDF2-HMAC-SHA256（100000 轮、16 字节随机盐）；JWT 使用 HS256（TTL 7 天）并绑定不可变 UUIDv4 `uid`。改密不改变 `user_id`、不使当前令牌失效；服务端所有个人读/写事务均核验 `(username, user_id)`，客户端持久化 `http.user_id`，收到 `401` 时单飞重登并在 `userId` 变化时拒绝静默重放（抛 `ACCOUNT_IDENTITY_CHANGED`）。
- **时钟校准**：客户端仅使用携带整数 `serverTimeMs` 的 HTTP `200` 响应更新 `clockSkewMs = serverTimeMs - Date.now()`；命中 `304` 时复用既有 `clockSkewMs`。

### 2.2 18 个端点与错误码
端点集合固定为：`GET /v1/health`、`POST /v1/setup`、`POST /v1/auth/login`、`GET /v1/auth/me`、`POST /v1/auth/password`、`GET /v1/admin/users`、`POST /v1/admin/users`、`PUT /v1/admin/users/{username}`、`DELETE /v1/admin/users/{username}`、`GET /v1/shared/manifest`、`GET /v1/shared/{key}`、`PUT /v1/shared/{key}`、`GET /v1/shared/music-cookies`、`PUT /v1/me/music-cookies`、`POST /v1/sync/push`、`GET /v1/sync/pull`、`GET /v1/sync/queues`、`PUT /v1/sync/queues/{platform}`。

错误响应统一返回 `{ "error": { "code", "message", "details"? } }`，标准错误码枚举为：`INVALID_REQUEST`、`INVALID_SHARED_KEY`、`INVALID_PLATFORM`、`INVALID_CREDENTIALS`、`UNAUTHORIZED`、`TOKEN_EXPIRED`、`FORBIDDEN`、`NOT_FOUND`、`NOT_INITIALIZED`、`ALREADY_INITIALIZED`、`USER_ALREADY_EXISTS`、`CANNOT_DELETE_SELF`、`LAST_ADMIN`、`CAS_MISMATCH`、`PAYLOAD_TOO_LARGE`、`INTERNAL_ERROR`。

### 2.3 冲突解决、事件裁剪与覆盖语义
- **四元组全序 LWW**：批内折叠与跨批结算统一采用四元组 `(clientUpdatedAtMs, deviceId, opRank, payloadSha256)`（`delete=1, upsert=0`；全等按 `clientSeq` 取大）。内容一致且入站四元组 `<=` 库内四元组时严格跳过写盘；落败项在 `rejected[]` 内联返回服务端获胜快照，客户端仅在该键无更新未确认本地出箱时应用。
- **零序号空洞与确定性裁剪**：凡推进 `latest_seq` 均写入 `user_events`；`user_device_cursors.last_pulled_seq` 仅由 `GET /v1/sync/pull` 的已确认 `sinceSeq` 推进（60s 节流），`push` 不预推游标；裁剪旧事件同事务推进 `min_retained_seq`，90 天旧墓碑按服务端接收时间清理。
- **快照与增量衔接**：`GET /v1/sync/pull` 在 `(sinceSeq == 0 && latest_seq > 0) || (sinceSeq > 0 && sinceSeq < latest_seq && sinceSeq + 1 < min_retained_seq)` 时返回 `snapshot`（锚定第 1 页 `latestSeq` 分页拉完清理本地非脏缺失项，随即紧跟一次 `delta`）；空增量（`sinceSeq >= latest_seq`）返回 `mode: "delta", events: [], hasMore: false, nextSeq: sinceSeq`。
- **多批覆盖固定锚点**：`use_local` 批数 `N <= 1` 走单次 `replaceAll: true, forceOverwrite: true`；`N > 1` 在发送第 1 批前根据首连探测预持久化 `http.replace_anchor_seq = probe.latestSeq + 1`，失败重试复用同一预锚点，全批完成后发送 `pruneMissingBeforeSeq: anchorSeq` 收尾。
- **独立 5 键并发发布**：`PUT /v1/shared/{key}` 下 5 份共享配置各自持有独立 `expectedSha256` 乐观锁、无跨键清单锁；管理员端可在 HTTP 模式下并发发布多个共享配置键，等待全部在途请求物理落定后逐键提交成功项游标/出箱并回退失败项，存在多项错误时优先传播 `ACCOUNT_IDENTITY_CHANGED`，其余按规范键序上报首个错误。

## 3. 文件后端引擎与全局迁移锁状态机

- **分轨增量与不可变快照**：增量事件按 `device_id` 分轨写入 `events/<device_id>/<seq_from>-<seq_to>.json.gz`。压缩在短租约（`_compact_lock.json` + 回读确认）下将历史快照与事件按四元组 LWW 合并写入新版本不可变文件 `snapshots/<domain>-<rev>.json.gz`，提交 `snapshots/manifest.json`（含 `rev`、`replaceEpoch`、`files`、`coveredPeerSeqs`）后再按活跃设备水位删旧事件文件与旧版快照。
- **权威覆盖与慢端回补**：`replaceEpoch` 仅在显式 `use_local` 覆盖时递增 `+1`；拉取先查 `manifest.json`，若 `manifest.replaceEpoch > local.file.replace_epoch` 或任意对端 `coveredPeerSeqs` 超前且事件目录（含空目录）缺少对应事件文件，即全量回补快照。候选水位仅在原生与运行器全部落盘并调用 `sync.pull.ack` 后提交 `sync_peer_cursors` 与 `file.replace_epoch`。
- **删号与建号目录卫生**：OpenList 与 WebDAV 的 `deleteUser` 均删除目标用户目录 `<serverRoot>/users/<username>/` 及共享 VIP Cookie；`createUser` 建号前先清理残留目标目录再创建干净目录（OpenList 空 `_shared/manifest.json` 仅冷建服缺失时创建，建号复制既有 `_shared/*` 与 `_shared/manifest.json` 不覆盖清单）。
- **受限并发拉取与排空语义**：文件后端对快照分片、对端事件目录列表、待拉增量事件文件、多份共享配置、双平台队列槽及 WebDAV 共享 VIP Cookie 采用受限并发拉取，拉取完成后按确定顺序执行四元组 LWW 归并；任意缺失或损坏分片/事件文件仍严格抛 `SNAPSHOT_INCOMPLETE` / `UPSTREAM_FORMAT` 并拒绝推进水位。断连或关闭进入排空态后，立即停止派发新请求并等待已在途短请求物理落定，落定后终止于 `CANCELLED`，不继续写入设备游标、压缩快照、消费 Cookie 收件箱或落盘个人与共享数据。
- **共享清单 CAS 与同设备进程内串行**：WebDAV 与 OpenList 的 5 份共享配置共用单一 `manifest.json` CAS 与 `_shared_lock.json` 跨设备租约；客户端对文件后端保持逐键串行发布，文件后端运行器亦在进程内串行化所有 `_shared_lock.json` 临界区，杜绝同设备并发重入导致的伪 `CAS_MISMATCH` 或 `manifest.json` 静默覆盖。
- **广播与目录迁移并发因果顺序**：OpenList 共享配置广播、收件箱消费与 OpenList／WebDAV 目录树复制／校验均采用受限并发并保持严格因果栅栏：建父目录先于写子文件、写数据文件先于写 `manifest.json`；任一写锁、切换或删锁阶段失败时，须待全部已在途操作物理落定后，先将迁移锁标为 `failed`，再执行已切换用户回滚。
- **安全目录迁移**：
  - OpenList 在 `<oldRoot>/_admin/`、`_shared/` 与全部托管 `users/<username>/` 写入 `_migration_lock.json`（WebDAV 写 `<oldRoot>/_migration_lock.json`）并回读仲裁 `initiatorDeviceId`。
  - 缓冲 2.5s 后整份复制到 `<newRoot>` 并核验完备，**保留 `<newRoot>` 的 `in_progress` 锁直至 OpenList 全部托管用户 `base_path` 切换完成后才删除 `<newRoot>` 锁**，再把 `<oldRoot>` 锁标为 `completed` + `toRoot`（**绝不清理 `<oldRoot>`**）。
  - 任一步切换失败时，同时将 `<oldRoot>` 与 `<newRoot>` 锁标为 `failed` 并尽力回滚已切换用户。
  - 非发起端见 `in_progress` 立即停步等待（本机改动留 Outbox），仅在前台活跃按 `5s → 10s → 15s → 30s` 退避探测（最长 30 分钟，退后台停表、回前台立探一次）；正常态或等待态见 `completed` 自动切换 `toRoot` 恢复同步，绝不向旧根回写。

## 4. 首次连接屏障、业务权限与共享规则

- **首次连接决策与断连隔离**：首次连接探测到远端已有数据（`(pull.mode === "snapshot" && pull.records.length > 0)` 或任一平台队列 `trackCount > 0`）时停在待决态，仅接受 `use_remote`（下载覆盖本机）或 `use_local`（上传覆盖远端）或取消（无 `merge`）。已连接态修改音乐/小说子选项不重弹首次覆盖；`sync.disconnect` 与换号/切后端排空并重置 `last_server_seq = 0`、`cached_token = ''`、`http.user_id`、出箱/游标/墓碑与内存缓存。
- **网盘转存目录隔离与共享回退**：未启用同步使用 `['MeowFilm']`，单人模式使用 `['meowfilm-sync']`，服务器模式使用 `['meowfilm-server', effectiveUsername]`（WebDAV 取 `server_username`）。自有上下文与共享上下文统一应用该目录前缀；优先使用本机网盘账号，仅在未配置或可回退错误（排除 `CANCELLED`/`CLOSED`/`INVALID_REQUEST`/`STORAGE_ERROR`/`CORRUPT_STORAGE`）时回退管理员内存共享池。管理员共享网盘凭据永不写入用户 `pan_accounts`，不暴露给 UI 或猫源脚本；`credentialSource === 'shared'` 的播放路由禁止写入 SQLite `film_play_routes` / `film_play_route_headers`，仅驻留按 `sharedRevision` 隔离的进程内短 TTL 内存缓存。
- **影视权限与猫源派生**：服务器模式普通用户隐藏刮削设置入口，保留网盘账号入口；仅同步猫源（`film_cat_sources`），不上传 `film_video_sources`，应用后由原生站点对账派生新增视频源。
- **音乐模式与共享 VIP 作用域**：服务器模式区分「服务器模式（默认：同步管理员音源 + VIP Cookie 共享）」与「共享模式（仅 VIP Cookie 共享）」。三后端共享 VIP 统一采用每用户整集快照 `{ ownerUsername, updatedAtMs, deviceId, accounts }` 按 `(updatedAtMs, deviceId)` 替换；换号或登出重置 `share_enabled = 0`。他人共享 VIP Cookie 经 `music.platform.request` 显式白名单严格限定于播放取链（`audio` / `audio.options`），搜索、目录、歌单、歌词及播放反馈必须使用本人会话。
- **小说权限**：仅由「书源是否跟随服务器」控制是否应用管理员共享 `novel_sources`；书架、阅读进度与排版设置归用户个人空间。
- **导出全部数据过滤**：导出确认提供「个人数据」与「音乐平台账号」两个勾选项；个人数据默认勾选，包含云同步可迁移连接设置，音乐平台账号默认不勾选。未勾选个人数据时不导出 `personalData` 或任何云同步设置，导入省略块按 omit-preserve 保留目标数据。勾选个人数据时只交换可迁移连接设置，隔离 `device_id`、令牌、游标、迁移态及四张 `sync_*` 运行态表；WebDAV 隐藏凭据通过 `meowfilm-sync-v1:` AES-256-GCM 密文包承载。导入先校验，再排空并断开现有连接，写入草稿态配置，由首次连接屏障接管。`music_accounts.share_enabled` 永不导出。

## 5. 强类型脏指针出箱与精准同步触发

- **同事务出箱闭环**：业务写/删在 `meowfilm-data.sqlite3` 同一事务内写入 `sync_outbox_events(domain, entity_key, op, state='pending', available_at_ms, updated_at_ms)`（删除同事务写 `sync_tombstones`），零 `payload_json`。启动初始化将残留 `inflight` 重置为 `pending`；推送单飞串行，先按 `(domain, entity_key)` 取 `argmax(seq)` 仅筛选 `state == 'pending' && available_at_ms <= nowMs` 的键；Node 与原生 Owner 在短 `BEGIN IMMEDIATE` 事务内复核最新行、读取权威表并标 `inflight`（`seq <= latest.seq`）；远端 ACK 按精确 `(domain, entity_key, seq <= maxSeqIncluded)` 删行，失败回退 `pending`。
- **影视 4 触发点**：新播记录同事务写 `available_at_ms = 0` 立推；播放中每 60s 周期点原地清零待推窗口唤醒推送；暂停标记周期末同步一次后停表（周期前恢复重置标志继续 60s 周期）；退出/终止无条件停表并立即释放推送（`ended` 与紧随 `stop` 同 `occurrenceId` 归并防二次落盘推送；`release({ keepMedia: true })` 非终止）。
- **音乐触发与 5 页接力**：歌单（全局 `playlist:<uuid>` 与内联曲目元数据）、收藏与设置变更同事务写脏指针；队列按 `ios` / `windows` 物理分槽，日常仅写本端、只读对端（仅首次 `use_remote` 读本端远端槽位）；仅冷启或真后台返回前台且位于音乐首页、频道页、音乐搜索单曲页、音乐歌单搜索页、综合搜索页时探测对端 10 分钟活跃播放并询问切换。同一对端在播信息仅消费提示一次（consume-once，按对端平台与当前曲目身份判定，不受心跳 `updatedAtMs` 刷新重复弹窗，仅在对端停播、切至新曲目或切换同步账号后重置）。
- **小说触发**：首创阅读历史立推；后续切章/进度锁定 30s 节流窗（仅在存在 `pending` 行时继承）；离页或退后台等待落盘提交后原地清零待推窗口唤醒推送。
