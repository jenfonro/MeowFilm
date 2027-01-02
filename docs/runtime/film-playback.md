# 本地影视会话 `film.playback.v1`

## 所有权与装配

`packages/film-playback` 是同机影视业务 owner，通过显式窄端口借用 Cat、pan、TMDB 和豆瓣能力，持有会话、数据缓存、规则执行、历史、人工匹配、屏蔽和点映选择。收藏由原生 owner 保存。模块 `film` 版本 `0.1.0`，逻辑前缀 `film.`；传输遵循 [runtime.http.v1](runtime-bridge.md)，无需 HTTP 会话凭据。

App 由原生唯一写入共享 SQLite 规则和偏好，Node 直读同库，并由 Node 保存历史、人工匹配、屏蔽及点映记录。并发使用领域 owner revision／CAS，存储损坏明确失败，见[存储契约](../common/settings-storage.md)。

`settingsChanged` 按 `film.rules`、`film.preferences`、`film.video-sources`、`cat.sources` 重读相关配置。Cat 先完成配置发布再通知 film；运行器按真实来源／账号身份变化失效 data、会话、搜索和清洗路由。仅标签变化不撤销健康媒体。

从后台返回先按[桥接契约](runtime-bridge.md)探活，健康时沿用当前连接。确认需要重绑时由应用重绑 Cat 网关并重启已启用猫源 Worker；film 模块同时重绑本地 `streamCleaner` 回环监听并撤销旧监听上的路由。旧流不迁移到新回环地址，由播放业务在连接恢复后按当前会话重新解析；重绑不改变播放会话的脱离时限或热会话数量上限。

智能选源、季度、画质与失败边界的唯一规范见[共同播放契约](../common/film/playback.md)，搜索聚合见[共同搜索契约](../common/film/search.md)。本文件定义运行器协议与现行实现事实。

## 操作

下表均为 `POST /v1/film/<operation>`，逻辑方法为 `film.<operation>`。成功信封为 `{ok:true,contract:'film.playback.v1',value}`，失败返回相同 contract 与 `code`。

| operation | 输入与结果 |
| --- | --- |
| `session.open` | `{entrySurface?,entry,searchReference?,restoreOnly?,hydrate?}` → 初始展示 snapshot，并返回本次打开的 `attachmentId`；同关键词热会话在无新入参覆写时直接复用其快照 |
| `session.command` | `{sessionId,action,...}` → snapshot；动作包括 `browse.source(sourceId,lineId?,season?)`、`browse.line(lineId)`、`browse.season`、`browse.refresh`、`select.item`、`episodes.more`、`search.more(manual?)`、`stop`、`preview`、`shortvideo`；接受调用方 `signal` |
| `browse.inspect` | `{sessionId,sourceId,refresh?}` → `{sessionId,sourceId,kind,lines:[{id,label,provider,isPan,requiresPanExpand,episodeCount}],autoSelectLineId}`；仅探测具体站点或人工源线路清单，不触发 `data.expand`，不修改 `session.browsing`；接受调用方 `signal` |
| `session.snapshot` | `{sessionId}` → 当前 snapshot |
| `session.release` | `{sessionId,keepMedia?,forceDestroy?,attachmentId?}` → `{released:true}`、`{retained:true}` 或携带旧 `attachmentId` 时 `{released:false,superseded:true}` |
| `play.resolve` | `{sessionId,mode?:'smart'\|'direct',action?,itemId?,direct?,sourceKey?,detailId?,lineId?,playFlag?,playId?,season?,episode?,globalEpisode?,failedCandidateId?,failureCode?,pan?,quality?,candidateId?,position?,paused?,prewarm?,fastStartCache?}` → `{sessionId,occurrenceId,candidateId,routeKey?,mediaResolved,mode,canAutoSwitch,play,sourceInfo,resumePosition,snapshot}`；`action:'undo_switch'` 要求 `candidateId`；`action:'route.identity'` 与 `action:'refresh_upstream'` 直接返回对应回执（不附带全量 `snapshot`），其中 `refresh_upstream` 要求 `candidateId` 并返回 `{sessionId,candidateId,routeKey,mediaResolved:true,play}`；合法非负 `position` 在换集（`next`/`previous`/`episode`/`play`/`direct`）与恢复（`retry`/`switch`/`undo_switch`）中均原样透传保留；请求中止时立即撤销当前解析令牌 |
| `play.danmaku` | `{sessionId,occurrenceId,descriptor?}` → `{sessionId,occurrenceId,items}`，见[弹幕读取](#弹幕读取) |
| `play.progress` | `{sessionId,occurrenceId,position,duration,paused,ended?}` → `{ok:true}`；真实播放进度含 `position = 0` 也建立历史，`ended:true` 标记完播；无状态变化的重复进度跳过写库，停播、释放或换集替换时若当前进度已落盘则归并不重复写入 `film_history`（云同步开启且此前处于节流窗口时仅按需释放待推 outbox），云同步关闭时跳过同步 outbox 写入；仅 `ended`、暂停态切换或退出 `prewarm` 等结构变化触发 SSE 快照推送，常规心跳不广播全量快照；`watchReport` 错误仅在 `reportError` 实际变更时推送 SSE |
| `play.block` | `{sessionId,occurrenceId,wholeItem?}` → `{blocked:true,snapshot}`；同事务检查 `film_history` 命中被禁源时保留观看进度与季集，仅清空源绑定字段并同步更新会话内存历史与 `resumeCandidateId` |
| `play.chapters` | `{sessionId,occurrenceId,chapters:[{title,start,end}]}` → `{segments:[{kind:'intro'\|'outro',start,end}]}` |
| `history.get` | `{limit?,historyAfter?}` → 历史分页卡片；当页损坏整次返回 `CORRUPT_STORAGE` |
| `library.get` | 人工匹配、屏蔽、偏好和点映资料；顶层附 `sourceNames`、`availableSources` 与 `targets` 展示投影；传入 `historyTargetLimit` 时附 `historyTargets`，可用 `includeFavorites:true` 合并收藏目标 |
| `library.remove` | `{kind:'history'\|'blocks',id?,block?,targetId?}` → 删除准确记录；`kind:'blocks'` 且仅有 `targetId` 时清除该片全部屏蔽项；省略或 null 清空对应集合；屏蔽快照附展示投影 |
| `manual.update` | `{action:'save',item}`、`{action:'remove',id}` 或 `{action:'removeTarget',targetId}` |
| `source.search` | `{sourceKey,query,page?}` → `{sourceKey,sourceName,page,hasMore,items:[{detailId,title,remark,poster}]}`；详情 ID 保留站点原始字符串／整数类型，海报地址经过安全规整 |
| `rules.group.preview` | `{group,rules,request}` → 草稿预览，不写入 |
| `rules.preview` | `{request,rules?}` → 预览 |
| `search.open` | `{query}` → 搜索 snapshot 与本次打开独有的顶层 `attachmentId`；接受调用方 `signal` |
| `search.snapshot` | `{sessionId}` → 搜索 snapshot |
| `search.command` | `{sessionId,action:'more'}` 或 `{sessionId,attachmentId,action:'stop'\|'resume'}` → 受理后的 snapshot |
| `search.release` | `{sessionId,attachmentId}` → `{released:true}`，只释放对应附着 |
| `data.metadata.entry` | 同上 → `{value,...}`、请求身份、成功时间、完整度和 cache 状态，刷新失败可带同身份旧成功值 |
| `data.invalidate` | `{domain}` → 失效指定来源、账号或元数据域并排空 |

`canAutoSwitch` 由运行器按本次解析的智能模式且未指定 `sourceFilter` 计算；播放器快照以 `player.canAutoSwitch` 提供同一能力状态。`action:'switch'` 未携带 `lockQuality` 时建立 `switch` 约束（携带 `lockQuality` 时建立 `quality_locked` 约束）；`pan` 与 `switch` 解析启动写入新约束后立即重置 `discoveryComplete = false`，在全站发现完成前以不含 DDP 加分的画质档位分门控防止低画质抢跑与缓存首帧闪现，发现完成后置 `discoveryComplete = true` 解除门控按画质降序选择。手动换源、切画质或切线路在解析开始时记录与令牌绑定的回滚上下文；同请求并发复用同一解析，不重复预跳过。取消或保留当前播放的解析失败会恢复解析前的排除项、播放意图、来源亲和与约束。`undo_switch` 精确解析指定候选，不尝试其他候选；成功时移除目标候选的跳过记录，不排除当前源。`retry` 同样精确锁定当前／最近失败候选，可从指定位置恢复。

`data.expand` 是内部惰性分享展开能力，没有独立 HTTP 注册端点。事件入口另为 `GET /v1/film/events/{sessionId}?after=<sequence>`。

## 规则与搜索

默认规则唯一来自 `packages/film-rules/defaults.json`。组名 `episodeClean/episode/season/movie/search` 对应五组规则；净化组是字符串数组，匹配组是 `{pattern,replace,flags}` 数组。空数组保留为空。分组预览只合并所选草稿与必要的已保存关联组，其他页面草稿不参与。

原生只持久化非空 pattern 和原始字段，运行器加载时归一化并在独立 QuickJS-NG 0.18.0 Runtime／Context 执行。执行 revision 包含规则及程序／内核／Unicode 身份，与存储 CAS revision 独立。新搜索捕获不可变快照，有效搜索交接继续用该快照，保存使旧搜索失效，不重置播放中的媒体，也不清原始来源缓存。

相同规范化词、来源、规则与 TMDB 配置指纹只创建一个活跃搜索会话，并发打开共享创建过程。附着与 SSE 观察独立；最后一个活跃附着停止或释放才停止新调度，最后一个附着释放且观察者清空才回收。站点与 TMDB 并发回包，按微批发布投影。SQLite [搜索缓存](../common/settings-storage.md#搜索缓存)保存源游标、站点和 TMDB 的有序结构化项及最近结算的聚合与原始视图顺序，搜索进行中按尾随节流合并落盘、轮次收敛／停止／释放时立即落盘；恢复读取走纯只读快照，过期与容量裁剪由写入阶段承担；命中时先恢复顺序再投影并重建可交接的选择，只续跑未完成部分。

猫源的进程内代次只约束活跃会话。持久查询按脚本内容、可搜索站点及顺序、已同步账号版本等计算来源指纹，恢复时绑定当前代次。启动期间来源分批就绪、账号初次同步和临时不完整的站点集合不清除其他指纹的缓存。只有匹配当前指纹且未过期的查询可恢复；真实路由或账号变更仍撤销旧查询。

活体视频源注册表在存在已保存的 `film_video_sources` 配置表时，按配置表装配后同步读取 `film_source_deletions`，并将所有处于 `ready` 态、所属安装已启用、既不在已保存配置中也不在显式删除集合内的活体猫源站点补齐纳入可用来源（默认启用并按站点声明的搜索能力决定是否可搜），使后就绪站点立即可用于搜索与详情而不必等待配置表回写。当来源状态、代次或可用集合发生变化时，除按游标命中失效对应搜索会话外，还核对全部仍存活且未失效的搜索会话：凡处于 `sourcesPending` 或其来源集合与最新活体可搜索源不一致的会话，均标记为 `invalidated: true`，由仍可见且持有查询的客户端重开 `search.open` 获取完整新来源集合，不在原会话内原地篡改游标。

搜索 snapshot 包含 `sessionId/query/queryKey/rulesRevision/round/sequence/siteState/sitesCompleted/sitesTotal/metadataState/metadataError/error/loading/hasMore/noSources/sourcesPending/sourcesFingerprint/invalidated/cards/rawCards`。`query` 保留会话展示词，`queryKey` 为稳定归一键，`sourcesPending` 表达是否仍有已启用猫源处于启动中，`sourcesFingerprint` 为本会话绑定可搜索来源指纹。每卡仅带纯展示字段、轻量 entry 和 selectionId，不暴露来源配置或 raw。原生选数组与转发动作，聚合和排序遵循[搜索契约](../common/film/search.md)。仅改封面来源时原位投影；其他来源资格变化使旧搜索失效。有效 `searchReference` 在 `session.open` 内部交接规则、详情、游标和组成员；失效引用按输入 entry 打开。

## 数据与目录读取

data owner 统一合并相同请求，在 32 MiB 有界内存缓存中管理成功结果、完整度与期限；超预算结果完整返回、不截页。来源详情、分享目录和短效地址分别按来源、账号及有效期复用；元数据另以缓存库 typed 实体、组件和关系持久化，细则见[元数据缓存](metadata-data.md#film-元数据缓存边界)。

`pan-list` 分享目录缓存独立于站源维度，纯按 `(provider, account.revision, share.url, share.password)` 建键并即时单飞复用（零等待，不攒批）；已接管但显式未登录（`configured === false`）或账号已失效（`status === 'expired'`）且无共享账号兜底（`sharedConfigured !== true`）、非 `CORRUPT_STORAGE` 惰性校验的网盘，在列盘与非显式选源中直接跳过，不发起 `pan.list`/`pan.play` 请求；未开启接管的网盘保持走脚本 `detail`/`play`。非显式选源（`tryCandidate`）在候选命中 `AUTH_REQUIRED`/`AUTH_FAILED` 且仍存在同网盘未尝试候选时按需重读账号状态，若账号已转为 `expired`（且无共享兜底）则即时跳过同网盘剩余非显式候选；显式指定候选直接执行解析以透出真实错误。确定分享业务错误（`SHARE_EXPIRED`/`SHARE_NOT_FOUND`/`NOT_FOUND`/`SHARE_PASSWORD_REQUIRED`/`SHARE_PASSWORD_INVALID`/`INVALID_SHARE`/`INVALID_URL`）按 5 分钟目录 TTL 缓存复用；网络、超时、上游瞬时故障以及账号与存储错误均不写缓存、解除单飞，且不维护会话级冷却计数。当 `pan.settings.get` 对某账号投影 `CORRUPT_STORAGE`（可能仅未使用字段损坏）时，不提前阻断且不补造数字 `revision`，保留 `sharedConfigured` 并交由 `pan-runtime` 惰性校验真实消费字段，跳过长期 TTL 缓存与持久化路由读写。

元数据组件区分 `ready/empty/missing/failed`，摘要不能冒充详情，季概要不能冒充逐集响应；正常空值是成功。`cache.status` 为 `fresh/stale`，可带 `error:{code}` 和 components，各组件保留自己的 fetchedAt。刷新失败保留旧展示与真实错误，不把旧值续期。电影稳定详情十四天，TV 按状态、排期及所需组件判断；搜索六小时，豆瓣热门列表一小时。`refresh:true` 仅绕过准确请求的有效期。

公开 CatVod／CatVodOpen／TVBox 协议响应遵循宽松消费语义：

- **空返回与分页解包**：`search`、`category` 与 `home` 遇到 `null`、`undefined`、空或纯空白字符串、`{}`、`{ list: null }` 等合法空形态时归一化为空结果，不归类为 `UPSTREAM_FORMAT`；字符串解析前去除首 UTF-8 BOM；分页列表统一兼容顶层数组、`list`/`items`/`vod_list` 与 `data` 嵌套包装，`page`/`pagecount`/`limit`/`total` 兼容正整数与数字字符串。
- **多条详情与多级目录展开**：`detail` 兼容顶层数组、`list`/`items`、`data` 嵌套包装及单对象顶层；支持返回多条详情并按顺序归并全部有效可播线路（按线路标识与集数签名去重），不要求多条目列表必须存在与请求 `detailId` 一致的单条记录。识别三类可导航子节点：显式 `vod_navigation`、`vod_tag: "folder"` 目录项，以及无可播线路但携带有效且不同于当前请求 ID 的 `vod_id` 的中间分组／条目节点。展开按显式 `vod_navigation` → `vod_tag: "folder"`（优先 `category`，站点不支持或返回空时回退 `detail`）→ 无 `vod_tag` 中间项（调 `detail`）路由，以 `${action}:${canonicalPayload}` 防环，受深度（6 级）、并发度（8）、单分组子节点数（24）与总展开次数（64）预算约束；分组优先级优先直连／采集线路与已启用托管网盘分组、延后未托管网盘分组；归并后的网盘分享线路按 `(provider, shareId)` 去重并保留上游可读备注，同时保留根标题与备注以保证缓存二次归一化幂等。多级目录展开在详情共享单飞缓存的 producer 内仅受共享 producer 信号驱动，单调用方离页仅脱离自身等待而不截断共享展开结果写入缓存。
- **线路与播放包全形态容错**：`vod_play_from`/`vod_play_url` 兼容缺失线路名（补默认序号名）、段数不齐（按较大长度对齐并跳过空段）、`|||` 二级子线路分隔、无 `$` 纯地址与多 `$` 片段（含分享链接附带提取码）、空 `#` 碎片跳过及标量／数组归一化。`play` 兼容 `{ data: ... }` 包装、单地址字符串、交替数组 `[label, url, ...]`、纯地址数组、对象映射 `{ label: url }`、单对象 `{ url, header }` 与对象数组 `[{ name, url, header }]`，跳过数组中的无效地址项并保留有效项；`header`/`headers` 接受对象或 JSON 字符串，忽略 `null`/`undefined` 并将数字／布尔标量化；本地流清洗头归一化保留传输层自管头剔除与 CRLF／NUL 注入防护，非法单条请求头逐条跳过而不整批拒绝合法头；兼容透传弹幕与字幕等扩展协议字段。

`browse.inspect` 仅针对具体站点或人工源拉取并缓存详情线路清单，绝不触发 `data.expand` 或修改 `session.browsing`；命中内存缓存或并发单飞时零重复上游请求。`browse.source`（支持具体站点／人工源的可选 `lineId`）与 `browse.line` 采用阶段化等待原子提交：先复用或读取详情、仅对选定目标线路按需列盘并完成识别，确认存在可播条目后再一次性更新 `session.browsing` 并返回最新 snapshot；目标线路或智能列表无有效可播内容时返回 `EMPTY_DIRECTORY`，任何失败、空目录或调用方取消均保持原 `session.browsing` 与已展示目录不变，并释放未提交切换令牌。`browse.season` 按真实资料读取季集；`browse.refresh` 刷新当前目录，`refresh:false` 只检查缺失／过期。目录读取不改变正在播放的 occurrence。已成功目录刷新期间以 `refreshing:true` 保留条目，失败保留展示，成功删除的文件不因后续展开失败复活。

智能目录自动补季时，符合条件的结果并发读取。目标季首次识别出剧集即返回，不再发起本轮后续详情或分享请求；已发出的短请求自然结算并按原规则入缓存。选择指定站点和主动加载更多独立于自动补季。详情缺失、当前详情尚未完成识别或仍有可展开分享的结果可继续处理；已展开的线路不因其他线路待展开而重新读取。播放与浏览共享详情和识别结果，各自保留操作错误，只有当前详情读取者能结束该结果的加载状态。

来源菜单、线路与目录使用同一浏览选择。会话在 `session.open` 进入上下文时即按卡片入参确定并锁定外部展示身份（`displayIdentity`，分为 `metadata`、`smart` 与 `site` 三类，状态为 `loading`、`ready` 或 `failed`）：
- `hydrate` 恢复优先保留已恢复的 `browsing.sourceId` 并反推锁定 `displayIdentity`（例如已恢复 `smart` 时即使同含元数据槽位亦保持智能列表），不覆写已恢复选择；热重入携带新覆写入参时重置 `displayIdentity`。
- 单站分类卡锁定该指定站点；原始搜索拆卡存在可用元数据槽位时锁定点击站点，无元数据且具备智能列表条件时锁定 `smart`，否则锁定点击站点。
- 携带 TMDB／豆瓣元数据槽位的卡片按偏好择优，并先核验本地缓存与提供方配置：命中缓存时当场安装元数据并锁定为 `ready`；缓存未命中但对应提供方已配置时，首帧即锁定为 `loading`（`sourceMenu` 同步输出该元数据项加载态，初始化阶段直接等待该主展示槽位拉取；拉取失败转为 `failed` 并呈现错误状态，允许通过 `browse.refresh` 重拉该槽位）；对应提供方未配置且无缓存时静默跳过，不锁定该元数据槽位，也不报 `NOT_CONFIGURED`。
- 无可用元数据的非单站聚合卡在剧集具备候选时锁定 `smart`，电影或单结果锁定历史站／首个可见站点；冷启动尚无缓存候选时于读取历史或首次空目录落地时一次性确立并锁定，之后不再被二次改写。
- 当 `tmdb`/`douban` 元数据配置被撤权（`invalidate`）时，若当前固定展示身份归属该元数据提供方，先解除其锁定再执行目录对账回退；无视频源（`noSources`）时菜单禁用与元数据目录展示契约保持不变。

播放预热（`prewarm`）、并发选源、后台搜索与后台元数据关联发现对外部展示来源严格只读，仅维护候选池、元数据选项与播放状态，绝不改写 `session.browsing`（包括展示来源、线路与浏览选季）。后台补齐或关联发现的新元数据仅增补至 `sourceMenu` 供用户主动选择，不自动切走当前展示来源，也不因后台补入关联元数据而驱逐已锁定的智能列表。

智能目录只需一个有效剧集站点；自动展开后仍无识别集数或当前站点失效时结束该选择的等待，不借后台刷新或预热静默将已锁定的智能列表改写为其他站点。加载更多接替补季时只表示加载更多，不继承上一操作的加载态。智能目录的单站详情或识别错误按来源记录，不中断其他站点的补季或加载更多；首选站点未命中时可继续尝试其余合资格结果。直接浏览具体站点时，目录返回该次操作的错误。

跨词 `attachedDisplayOnly` 可供手动浏览、不参与自动匹配。内容其他季度可保留菜单，智能选源另核对目标季集；历史／人工关联不自动获得独立内容证明。人工 bootstrap 失败计数与候选排序见[播放契约](../common/film/playback.md)。

## 读取恢复

`session.open({...,restoreOnly:true})` 只恢复业务会话与展示，不自动取址或准备。会话丢失时可将最后一次 snapshot 的 `hydrate` 原样交回，包含元数据槽、浏览选择、播放意图、来源偏好、竖屏状态、进度与暂停状态。`siteResults` 只保留 `sourceKey` 及条目的 `detailId/rawTitle/remark/seasonHint/attachedDisplayOnly`；按当前来源重装目录，不接受旧媒体权限或爬虫原始行。若 `hydrate` 恢复时仍有已启用猫源处于启动中（`sourcesPending:true`），尚未就绪的 `siteResults` 与非元数据浏览目标（`smart` 或具体站点）会在会话内作为待恢复状态保留，期间维持 `browsing.loading:true` 与原浏览目标、不被元数据覆写且跳过空目录自动补搜；随来源分批就绪按批补灌候选，待目标可解析或全部来源启动完毕（`sourcesPending:false`）时一次性完成目录加载或回退，并结算 `entryResolution` 与 `stage`；用户主动切源、热重入覆写或会话停止／销毁时立即清理该暂存状态。迟到资料、关联或恢复回执不触发播放，也不覆盖后发选择。已成功原生展示可按[页面契约](../common/pages/data-requests.md#展示与执行生命周期)保留，执行仍核对当前 session、来源和文件资格。

会话固定关键词；`session.release` 会把会话标记为已脱离并记录脱离时间，脱离超过 30 分钟或超出 24 个脱离热会话上限（按最近脱离顺序淘汰最久者）时销毁并撤销执行与清洗流。`session.open` 命中同关键词热会话时清除脱离标记并恢复附着；该会话已 `matched` 或 `unmatched` 且新入参没有覆写目标季集、类型、年份、元数据槽位或搜索交接内容时直接返回热会话快照，不重置阶段、不清空排除集合、不重跑初始化。恢复资料失败不构造旧文件权限，显式刷新可重跑业务初始化；初始化失败没有可重试的媒体候选。

初始化时并发读取已配置的 TMDB／豆瓣槽，未配置且无缓存时跳过，不报告 `NOT_CONFIGURED`。当固定进页展示身份为尚未命中缓存的已配置元数据主槽位时，初始化直接等待该主槽位拉取，主槽位真实失败更新 `displayIdentity` 失败状态与 `browsing.error`；其余补充资料在已有站点候选时不阻塞主初始化，真实补拉失败各自隔离，只写入 `metadataError` 与告警日志，不污染 `browsing.error` 或 `playback.error`。进入入口上下文时若搜索期已缓存第 1 页站点结果，会在发布首帧前同步灌入并推进该源游标。

## 观察与媒体反馈

SSE 只消费单值整数 `after >= -1`，未知查询项不改变观察位置。帧为 `id: sequence`、`event: snapshot`、`data: JSON`；只保留最新完整状态，背压合并，不积累事件历史。重连先发当前快照，观察断开不隐式释放业务会话。

| snapshot 字段 | 所有权与含义 |
| --- | --- |
| `sessionId/sequence/rulesRevision` | 业务会话身份、快照顺序与规则执行身份；仅 `session.open` 响应另带 `attachmentId`，SSE snapshot 不含该字段 |
| `targetId/keyword/stage/error/errorStage/reportError/noSources/sourcesPending` | 作品归属、业务阶段、播放错误及其反馈阶段、观看上报错误、来源可用性与已启用猫源启动中标记 |
| `entryResolution/initializationError/metadataError` | 入口解析状态、业务初始化错误与元数据读取错误 |
| `work` | 稳定主作品及完整 metadata，不随目录浏览替换身份；真实 TMDB 优先，可靠豆瓣可填空简介 |
| `sourceMenu/lineMenu` | 可浏览来源、资料入口及准确 typed 线路与当前选择；站点选项含 `sourceKey/detailId`。`sourceMenu.options[]` 同时给出展开态 `label` 与收起态 `triggerLabel`：站点／手动来源按站源分组，同站源多于 1 条时按展示顺序追加 `①..⑳`（超出 20 用 `(n)`），`triggerLabel` 仅保留站源名与序号，`tmdb`／`douban`／`smart` 两者相同。`lineMenu.visible` 仅在可选线路多于 1 条时为真，单线路仍返回 `selectedId` 与 `options` |
| `directory` | 真实所选季集、`items/rawItems`、loading／refreshing／error 与分页资格 |
| `player` | `shortVideo/mode/canRetry/canPrevious/canNext/canSwitchSource/canBlockSource`，以及 `activeSourceLabel/activeEpisodeLabel/activeSeason/activeEpisode/resumePreview/activeQuality/activePan/constraint/availableQualities/availablePans/preferences/history/current`；季集字段与标签严格锚定当前 `playIntent`，匹配期间不随候选变化；`availablePans` 在非无源会话（`!noSources`，含 `smart` 与 `direct` 模式）下始终按 `panOrder` 投影全部 5 个支持网盘（不注入「其他」项），`noSources` 时为空数组 |
| `player.history` | 最近一次已保存的真实观看记录 `{candidateId,fileName,season,episode,globalEpisode,position,duration,ended,hasSourceBinding}`，季集字段可为空，`hasSourceBinding` 表达该历史记录是否仍持有有效且未被屏蔽的来源与候选绑定；无记录时为 null。保存成功即更新，禁源命中历史时保留进度并清源绑定（`hasSourceBinding:false`），删除对应历史后清空并重置续播目标与位置 |
| `player.current` | 当前 `id/occurrenceId/candidateId/position/duration/paused/prewarm/title/season/episode/globalEpisode/episodeLabel/sourceLabel/quality/provider`，以及纯展示字段 `siteLabel/lineLabel/path/fileName`（站源、网盘线路、目录路径与文件名）；无活跃播放时为 null |

`session.open` 在发布首帧前预读单条 `library.history(targetId)`，无显式覆盖时将历史目标季集与有效续播位置种入播放意图；`resumePreview` 是按当前意图、正向位置、有效时长及未完播历史纯推导的只读投影。

snapshot 不含 URL、请求头、Cookie、分享密码、playId 或 DRM key。`play.resolve` 响应才携带播放包和 sourceInfo，会话 service 附当前 snapshot。原生媒体首帧、缓冲、暂停与关闭由客户端 owner 管理，不上报媒体 lease 或 decoder attempt ID。

`session.command({action:"select.item",itemId})` 只更新目录选中项和续播意图，不发起播放。`ep:`、`smart:` 对应季集，`cand:`、`raw:` 分别锁定候选与原始线路文件。更换选中项时静默释放旧项预热流。未指定 `mode`、`season` 或 `episode` 的 `play.resolve`（`play` 或 `prepare`）沿用所选意图，直解项不进入智能选源。

`play.resolve` 同时指定 `prewarm:true` 和 `paused:true` 时，`player.current.prewarm` 为真，属于静默后台取址准备：不修改 `stage`、`resolvingCandidate`、`error` 或 `lastFailed`，不向 SSE 广播瞬态阶段或失败（安装预热流时仅递增 `sequence` 供 RPC 返回快照消费），失败或中止仅通过 RPC 拒回或静默清理运行态。`stage` 保持 `'idle'` 直至同一目标以 `paused:false` 起播或收到真实播放的 `play.progress` 才退出预热态并晋升为 `'playing'`。预热流被替换、停止或释放均不写历史、不上报 `stopped`；只有真实进度（含第 0 秒）之后才保存历史与报告停止。

`progress/block/chapters` 只接受当前 occurrence。历史来自真实播放回执；只有来源明确 `watchReport:true` 才调用正式 report action，并保留原 Cat flag/id，不接受任意回调 URL。上报失败独立进入 reportError。

### 真实媒体章节识别

章节 `{title,start,end}` 使用同一秒级时间轴，有限数且 `start>=0/end>start`，非法整批返回 `INVALID_REQUEST`。只匹配完整片头／片头曲／片尾／片尾曲、Opening／Opening Credits／Ending／Ending Credits／Intro／Outro／OP／ED 标签，英文忽略大小写，允许最多三位章节编号前缀或空白分隔编号后缀。没有章节返回空区间，不按固定时长猜测；返回区间由原生按需 seek。

## 错误

| code／分类 | 语义 |
| --- | --- |
| `INVALID_REQUEST/INVALID_RULES/INVALID_PREFERENCES` | 所选输入、规则或偏好无法消费 |
| `SESSION_NOT_FOUND` | 会话不存在或对应搜索附着已释放 |
| `NOT_FOUND` | 指定站点或其他目标资源不存在 |
| `STALE_SESSION` | 旧 occurrence 或已失效的搜索配置 |
| `NO_VIDEO_SOURCES/NO_MATCH/EMPTY_DIRECTORY/MEDIA_UNAVAILABLE` | 无有效来源、无匹配候选、目标线路／目录无有效可播内容或无可用播放地址 |
| `PERMISSION_DENIED` | native 配置所有权拒绝 HTTP 写入 |
| `CLOSED/CANCELLED/TIMEOUT/RESOURCE_LIMIT` | 关闭、取消、计算截止或资源预算失败 |
| `CAPABILITY_UNAVAILABLE/UNSUPPORTED_OPERATION` | 缺能力或来源不支持该动作，搜索游标可结束 |
| `CORRUPT_STORAGE/STORAGE_ERROR/STORAGE_CONFLICT` | 存储损坏、读写失败或 CAS 冲突 |
| `SHARE_EXPIRED/SHARE_NOT_FOUND/SHARE_PASSWORD_REQUIRED/SHARE_PASSWORD_INVALID` | 网盘分享取消／过期、不存在／已删除、缺少提取码或提取码错误，从 `pan.runtime.v1` 原样透传 |
| `AUTH_REQUIRED/AUTH_FAILED/CHALLENGE_REQUIRED/RATE_LIMITED` | 网盘账号未登录、凭据失效、安全验证或上游频控，从 `pan.runtime.v1` 原样透传 |
| `NETWORK_ERROR/UPSTREAM_HTTP/UPSTREAM_ERROR/SCRIPT_FAILURE` | 网络连接失败、上游 HTTP／业务异常或脚本失败；不把具体分享错误码坍缩为通用 `UPSTREAM_HTTP` |
| `PAN_INTERCEPTION_UNSUPPORTED` | 已开启接管但无法完成准确分享交接 |
| `MEDIA_INVALID_PLAY/MEDIA_INVALID_URL/MEDIA_INVALID_HEADERS` | 清洗器播放输入、地址或头不合法 |
| `MEDIA_INPUT_INVALID/MEDIA_CENC_*` | ClearKey 材料、CENC 结构、密钥或初始化不可用／不支持 |
| `MEDIA_MANIFEST_INVALID/MEDIA_MANIFEST_UNSUPPORTED/MEDIA_BODY_LIMIT` | 清单格式、编码或清单读取预算失败 |
| `MEDIA_UPSTREAM_ERROR/MEDIA_UPSTREAM_TIMEOUT/MEDIA_REDIRECT_ERROR/MEDIA_INVALID_RANGE` | 本地流上游、截止、重定向或范围失败 |

网盘分享展开与取址完整透传[网盘能力契约](pan-runtime.md#错误边界)定义的全部闭集细分错误码（`SHARE_EXPIRED`、`SHARE_NOT_FOUND`、`SHARE_PASSWORD_REQUIRED`、`SHARE_PASSWORD_INVALID`、`PERMISSION_DENIED`、`CHALLENGE_REQUIRED`、`AUTH_REQUIRED`、`AUTH_FAILED`、`RATE_LIMITED`、`NETWORK_ERROR`、`TIMEOUT`、`UPSTREAM_HTTP`、`UPSTREAM_ERROR`），不在中间层吞码或覆写为通用错误。

仅 `SESSION_NOT_FOUND` 触发播放详情的静默回灌。搜索在 `SESSION_NOT_FOUND` 或配置失效的 `STALE_SESSION` 时，仅对仍可见且持有查询的消费者重新 `search.open` 取得新附着。停止、释放、隐藏时不重开；不把旧 occurrence 当作会话丢失，不吞掉资源 `NOT_FOUND`。

清洗 HTTP 还使用 `MEDIA_METHOD_NOT_ALLOWED/MEDIA_NOT_FOUND/MEDIA_CLOSED/MEDIA_CANCELLED` 表达方法、路由及生命周期状态。原生解码／输出错误在客户端呈现；智能模式媒体失败通过准确 failedCandidateId 请求 switch，首帧后用户 seek 失败保持确认位置，详见[共同故障边界](../common/film/playback.md#首帧前后故障边界)。

`failedCandidateId` 命中当前 `playback.current` 的候选时，先摘取 `actionCurrent` 与 `lastFailed`，释放旧播放并清除 `playback.current`；`unavailable`／`error` 结果仅在当前播放意图与目标意图不一致时同样释放并清除，保留同目标健康在播源。

## 停止、撤权与本地流

普通停页撤销旧 UI 发布与后续调度，`canSchedule` 仅阻止下一步上游调用，不中断已接纳的有限 producer；SSE 与媒体长连接立即关闭。账号／来源撤权和模块 close 中断对应资源并等待物理排空。`session.release({keepMedia:true})` 可为真实 PiP／系统 owner 保留业务会话，原生资源仍由原生 owner 管理。



普通直链直接交原生；HLS 重写与受支持 ClearKey CENC 才创建 localhost 路由。本地流处理 GET／HEAD、Range、子清单、分片／密钥映射和背压。progressive CENC MP4 以具体 resource 为作用域单飞缓存一次完整读取并解密的内存明文，未淘汰时后续 GET／HEAD 与 Range 直接复用，已完成资源受内存上限约束；撤销时中断在途读取并等待排空后释放。分片 CENC 按 init／媒体分片规整，不转码。

清洗器没有路由空闲超时。路由只随候选替换、session release、来源／账号 invalidate、后台回环重绑或运行器关闭撤销，主动关闭在途响应并等待结算；单客户端断开关闭该次请求。新请求不能复活已撤销路由或密钥。模块先关闭会话、搜索、清洗器与规则，再排空 data／缓存及状态通知，最后关闭资料库和来源注册表。

清洗器接管上游播放包并返回本地回环地址时，会清空响应中的上游 `play.header`，避免原始请求头被继续用于本地代理请求。渐进式 CENC MP4 在资源作用域内仅完整拉取并解密一次；后续 Range 由解密缓冲按字节区间服务。HLS 识别不依赖文件扩展名，可依据响应内容类型或清单标记识别。DASH init 与媒体分片通过资源级单飞边界协调，媒体分片解密前确保 init 状态已完成。


有来源即可开启 `shortvideo`，电影和剧集共用该入口；没有相邻集时不切集、不预取。运行器不自动预取相邻集，预取触发权完全归属客户端。停止与释放会话将 `shortVideo` 及其预热身份重置。短视频相邻预热受端侧文件大小门控及有限解码槽位约束；服务端 `play.prefetch` 按需解析目标相邻集候选并维护 `shortVideoNeighbors` 邻居环，不改变当前播放状态，也不写 `film_history`；离集保留的相邻条目记录离开时暂停位置（仅自然完播 EOF 时归零），晋升热槽时按调用方传入 `position` 或已记录暂停位置原位续播，不强制覆写为 0。完整落盘播放经 `fastStartCache.skipMediaResolve = true` 在详情与目录元数据就绪后跳过当前集远端取址，返回 `mediaResolved: false` 与 `play: null` 并保留有效续播位置；部分缓存继续按正常取址流程处理。

### 历史目录卡片

`history.get` 返回的历史卡片按作品绑定。存在有效 `tmdb` 绑定时，卡片不返回片名下方的站点标签；无 TMDB 绑定时，运行器按历史 `sourceKey` 一次映射已登记视频站点名称，卡片只返回该实际站点名。不得将 `lineLabel`、网盘提供方、线路、文件名或“聚合”作为站点标签；未能解析实际站点名时 `siteLabel` 为空。历史分页继续使用 `historyAfter`，存储损坏以 `CORRUPT_STORAGE` 失败，不转为空页。

### 历史与设置读取边界

`history.get` 是历史页唯一分页入口，接收 `limit` 与 `historyAfter`，完整消费当页后返回 `{history,historyAfter}`；当页任一记录损坏或卡片投影失败，整次请求以 `CORRUPT_STORAGE` 失败，不返回部分卡片或游标。`library.get` 保持 `manual`、`blocks`、`preferences`、`previewTargets` 的既有形状，顶层附只读 `sourceNames`、`availableSources` 与 `targets`；后者只从历史、收藏及已提交人工匹配记录投影标题、海报和可用 TMDB 元数据。显式传 `historyTargetLimit` 时返回轻量 `historyTargets`（仅 `targetId`、`title`），`includeFavorites:true` 会把未重复的收藏目标并入该候选列表，不读取续播详情。

`library.remove` 的历史删除走独立 SQLite 事务（不递增 `film.playback.session` 偏好 revision）并返回 `{removed:true}`；屏蔽删除返回设置快照及只读展示投影。按 `targetId` 清除屏蔽项与 `manual.update` 的 `removeTarget` 都在单一 owner-revision CAS 事务中删除目标全部记录并写入偏好 outbox；后者在受影响的活跃会话存在时刷新来源，返回最新 `manual`。`source.search` 只对当前可用且启用的站点发起搜片，未找到或未启用分别返回 `NOT_FOUND` 与 `SOURCE_DISABLED`。


## 播放所有权补充

`film.playback.session` 是播放态存储的 CAS owner，历史、人工匹配、屏蔽与点映选择写入以其 owner revision 原子提交。`film.play.prefetch` 按方向预取播放候选；短视频维护 `shortVideoNeighbors` 的 `[-1, 0, +1]` 邻居环，替换、切源及关闭会排空被退休邻居。媒体 cleaner 错误通过快照的 `mediaError` 暴露为安全错误码。`stream-cleaner` 为 HLS/ClearKey CENC 创建回环条目时附带 `upstreamUrl`，仅用于端侧展示真实上游地址；传输地址仍为回环地址。`stream-cleaner` 的释放须等待已接受请求、流及底层 socket 实际关闭；逻辑取消不代表 drain 完成，模块关闭等待资源排空。

`play.progress` 只有真实进度（包括位置 0）才建立历史；停止、替换与释放的历史／停止上报受该进度门禁约束。

明确的 `.mp4`、`.mkv` 普通直链无需阻塞探测；其余未知格式候选探测一次，探测归清洗器关闭排空；仅非 ClearKey 的 HLS 候选建立 HLS 清洗回环路由，ClearKey 候选按格式分别建立 CENC DASH 或 progressive 解密回环路由；非 ClearKey 的普通直链、DASH 及未知直通候选均脱离回环代理直接透传给客户端。持久化路由保存解析地址与探测资料，命中时按来源、站点和账号 revision 及有效期复用；DRM 候选不读写持久化路由缓存，避免缺失 DRM 材料时复用路由。逐候选 ClearKey 路由为 `/cenc/<ownerId>/<resourceId>/manifest.mpd`、`/cenc/<ownerId>/<resourceId>/stream.mp4`，分组子资源为 `/cenc/<ownerId>/<childId>(/.*)?`；每个候选的 `headers` 随其独立资源传递，路由去重键纳入规范化请求头，避免不同候选串头。HLS 清洗与 ClearKey CENC 重写保留原候选顺序，清洗／解密路由条目使用空 `headers`，直通条目与 `raw` 回退保留候选自己的请求头；对伪装图片头的 `.ts` 分片，清洗器剥离伪装前缀后透传真实字节，并使 `HEAD`、`GET` 和 `Range` 使用一致的资源坐标。

脱离态热会话保留 30 分钟（并受数量上限约束）；复用命中须满足会话状态与新入参条件。猫源换代会清理受影响会话结果、当前清洗流和选源任务，并复位该来源搜索游标，避免旧代游标进入新脚本状态。

## 弹幕读取

`play.resolve` 和可用的 `play.prefetch` 在 `play.danmaku` 提供 `{disabled:boolean,url?:string,headers?:Record<string,string>,format?:'xml'|'json'|'auto',inlinePayload?:unknown}`。猫源入口依次识别 `danmaku`、`danmu`、`danmuku` 和 `extra.danmaku`，`extra.nodanmu === true` 禁用。猫源代理地址与媒体地址按同一归属重写。

猫源可给单个 HTTP(S) 地址或有序线路数组，线路为 URL 字符串或 `{name?,url,headers?,format?}`。回执只提供首个有效地址，备用线路和各自请求头由 occurrence 持有。读取时按顺序取首个有可用评论的结果，不混合不同线路；切集后不再发起下一条请求。带时间的评论对象数组和弹幕元组数组仍作为内联内容解析。

B 站 XML 弹幕从 `d` 元素的 `p` 属性读取参数，属性等号两侧允许 XML 空白。正文忽略注释，普通文本解码实体，CDATA 内容按字面保留，其中的 `</d>` 不结束弹幕。

`film.play.danmaku` 接受 `{sessionId:string,occurrenceId:string,descriptor?:{url?:string,headers?:Record<string,string>,format?:'xml'|'json'|'auto'}}`。只读取当前 occurrence 拥有的描述符，调用方可省略 descriptor，不能另指定上游。独立于起播解析 B 站 XML、DPlayer／Artplayer JSON 的 `danmuku` 或 `data.danmu`，返回 `{sessionId:string,occurrenceId:string,items:Array<{timeMs:number,mode:'scroll'|'top'|'bottom'|'advanced',color:number,text:string,weight?:number}>}`。按毫秒升序，颜色为 RGB 整数。空态或拉取失败返回空数组，不改变播放状态；接收方丢弃迟到的旧 occurrence 响应。

`film_play_routes` 读取走纯只读快照，过期清理与按最近使用限制为 512 条由写入阶段承担，并按来源引擎和安装身份失效。只保存首条非回环弹幕 URL、对应格式、开关与独立的 `film_play_route_danmaku_headers`，不持久化临时回环地址或内联内容。正常 0 条弹幕直接返回空数组，不触发重解；仅在缓存或回环弹幕线路读取实际失败时，按原候选重新取一次描述符以恢复线路，不替换在播媒体。

剧集标题展示剥离只消费标准季度标记；末尾数字仅在连续兄弟季集合中确认为季号。电影类型优先于季号推断并保留标题原值。具体站点单季非首季目录报告其真实季号，不过滤该目录文件；单季第 1 季不创建冗余季选择。

`play.resolve` 可选 `fastStartCache` 描述缓存分支（`complete` 或 `partial`）、候选与画质等缓存身份及可选 `skipMediaResolve`（仅 `branch === 'complete'` 且非 `retry`/`switch`/`undo_switch`/`pan`/`quality` 时生效）；调用方传入的合法非负 `position` 在切集、晋升热槽、元数据免取链及恢复请求中均作为目标播放位置保留，绝不硬编码归零。失效切源可传 `lockQuality` 固定当前画质，并以 `excludeCandidateIds` 排除已失败候选；锁画质穷尽后以 `MEDIA_URL_EXPIRED` 结束，不降级画质。

`play.resolve(action:'refresh_upstream', candidateId)` 同时承接活跃路由过期刷新与 `mediaResolved === false` 实例的首次按需补链：除普通直链外，也放行合法 ClearKey CENC DRM（`type === 'clearkey'` 或 `keySystem === 'org.w3.clearkey'`），强制经 `streamCleaner` 产出实时本地 `/cenc/...` 解密流并接管生命周期与安全释放旧清洗实例（非 ClearKey DRM 或缺乏直连地址仍拒绝返回 `MEDIA_UNAVAILABLE`，ClearKey 路由不写入持久化路由表）。

`session.command` 的 `upstream.activated` 将已激活的上游信息纳入当前播放投影并清除临时展示覆盖；`route.invalidate` 使对应过期路由失效。缓存先行时，`play.progress` 可带 `fastStartFallback` 与 `fastStartMeta`，用于离线完整缓存仍无远端候选时建立可用快照。`nextEpisodeAffinity` 保存后台探测所得的下一集来源亲和，不改变当前播放源；`displayOverride` 仅临时覆盖当前显示投影，直到上游激活。
