# 本地影视会话 `film.playback.v1`

## 所有权与装配

`packages/film-playback` 是 App 本地的影视业务 owner。它借用已经装配的
CatNode／source／pan／TMDB／豆瓣模块，借用经装配期窄端口（`ready` 与固定操作集，不暴露模块表或方法名），负责规则、搜索聚合、匹配、候选排序、会话、数据缓存、
历史、人工匹配、错误片源屏蔽、偏好及稳定内容身份注册。业务不连接 meowfilm-server 的登录、
数据库或播放 API。收藏仍由现有客户端 owner 保存。规则执行与业务会话归 Node；
规则配置及偏好的存储归属依是否注入原生设置区分。

TMDB 有效查询归一化 `tmdbQuery` 归 `apps/runtime/modules/metadata/tmdb-query.mjs`，由装配注入 `PlaybackData`。网盘分享解析、媒体清单纯函数与 NFKC 来自 `@meowfilm/runtime-bridge`。

未注入 `nativeSettings` 时，影视规则、偏好、历史、人工匹配和屏蔽由 `packages/film-playback` 的 Node owner 写入唯一 SQLite 数据库中的 typed 关系；规则、偏好、library 各按所属 owner revision/CAS 更新。每条历史与成员关系独立存储，分页读取不要求整库 JSON 物化。schema 不匹配或数据库损坏返回明确存储错误，不写入空库。

注入 `nativeSettings` 后，规则与偏好由原生设置 owner 写入其 typed 关系；Node 仅读取被授权快照，不另存第二份规则或偏好。影视业务资料库仍由 Node owner 持有历史、人工匹配、屏蔽及点映选择关系。
普通原生保存与按块通知见[共同契约](../common/settings-storage.md)，iOS 设置及保护
见[存储](../ios/storage.md#影视设置)，Windows 接线见[原生设置](../windows/native-settings.md)。
HTTP `settings.set` 及规则写入在注入模式返回 `PERMISSION_DENIED`，不形成第二个配置写 owner。

双端 aggregate entry 显式装配九个模块（顺序见[音乐平台运行器](music-platform.md)）；通用 `createRuntime` 未显式启用
pan／metadata／film 时保持原默认三个模块。`connectFilmPlayback` 在 provider
变更前后比较真实 generation／revision，再通知数据、会话及媒体 owner 撤权。
失败回执不证明磁盘变更回滚；仅展示名称变化不使有效媒体失效。

稳定身份与搜索交接的共同语义见[影视契约](../common/film/search.md)，流规整边界、`libmpv` 清洗基准及底层标准猫源与业务协议的分层关系见[影视播放架构与会话协议](../common/film/playback.md)，原生展示保留与
恢复边界见[页面契约](../common/pages/data-requests.md#展示与执行生命周期)；
本文件维护 Node 协议字段、数据格式和执行事实，不复制端侧规则。

协议沿用 [runtime.http.v1](runtime-bridge.md) 的请求身份和错误封闭集合；HTTP 入口开放访问，不需要启动或会话凭据。
模块 `film`、版本 `0.1.0`、前缀 `film.`。客户端共享同一业务会话协议且运行器输出不区分客户端平台或具体播放内核，
原生解码输出与视图合成由各端独立实现。

Windows `FilmPlaybackSession` 直接消费 resolve 返回的 occurrence、candidate 和 Cat `play` 包，
在 `MeowFilm.Media` 中按包内 URL 顺序尝试，并在首帧可见后取得 App 输出准入。
媒体输入的 D3D11 renderer、句柄与控制由 Windows `FilmPlayback` 持有；Node 不创建
平台专属媒体输入身份或 release 回执。iOS 将相同 resolve 结果交现有 `MeowPlayback` 双内核选择与输入适配。

## 操作

| operation | 输入与结果 |
| --- | --- |
| `session.open` | `{entrySurface?,entry,searchReference?,restoreOnly?}` → 当前纯展示 snapshot；无平台字段，来源、顺序与规则由 Node 内部读取 |
| `session.command` | `{sessionId,action,...}` → 浏览、`stop`、`preview`、`shortvideo` 等会话级动作的 snapshot；媒体解析使用下列 `play.*` 操作 |
| `session.snapshot` | `{sessionId}` → 当前 snapshot |
| `play.resolve` | `{sessionId,mode:'smart'\|'direct',action?,itemId?,direct?,sourceKey?,detailId?,lineId?,playFlag?,playId?,season?,episode?,failedCandidateId?,pan?,quality?,paused?}` → `{sessionId,occurrenceId,candidateId,mode,play,sourceInfo,resumePosition,snapshot}` |
| `play.progress` | `{sessionId,occurrenceId,position,duration,paused}` → 当前 snapshot；历史只由真实播放 occurrence 更新 |
| `play.block` | `{sessionId,occurrenceId,wholeItem?}` → `{blocked:true,snapshot}` |
| `play.chapters` | `{sessionId,occurrenceId,chapters:[{title,start,end}]}` → `{segments:[{kind:'intro'\|'outro',start,end}]}` |
| `session.release` | `{sessionId,keepMedia?}` → `{released:true}` 或 `{retained:true}`；只管理业务会话的保留与排空 |
| `settings.get/set` | 读取／原子保存完整偏好 |
| `library.get` | 读取资料库：以统一 `targetId = "work:<sessionKey>"` 归属的历史、人工匹配、错误片源屏蔽、偏好与点映选择 |
| `library.remove` | `{kind:'history'\|'blocks',id?,block?}`，省略或 null 清空对应集合，否则准确删除 |
| `manual.update` | `{action:'save',item}` 或 `{action:'remove',id}` |
| `rules.get` | `{}` → `{rules,revision}` |
| `rules.set` | `{rules}` → 保存并返回新快照 |
| `rules.group.set` | `{group,rules}` → 只归一化指定组，在 owner 写队列中原子合并最新已保存配置，返回 `{rules,revision}` |
| `rules.group.defaults` | `{group}` → 该组默认行数组；不初始化或写入文档 |
| `rules.group.preview` | `{group,rules,request}` → 此组草稿＋关联组最新已保存配置执行预览；不写入 |
| `rules.restore` | `{section:'episode'\|'season'\|'movie'\|'search',rules?}` → 恢复所选段默认值并保存 |
| `rules.preview` | `{request,rules?}` → 规则预览；可用草稿，不写入 |
| `rules.normalize` | `{kind:'match'\|'clean',pattern,replace?}` → 新规则输入标准化结果 |
| `rules.clear` | `{}` → 清除规则行并返回默认快照 |
| `search.open` | `{query}` → 搜索 snapshot，运行器内部读取 `film.video-sources` 启动首轮 |
| `search.snapshot` | `{sessionId}` → 最新完整搜索 snapshot |
| `search.command` | `{sessionId,action:'more'\|'stop'\|'resume'}` → 受理后的 snapshot |
| `search.release` | `{sessionId}` → 释放搜索消费者与会话 |
| `data.catalog` | `{source,action:'home'\|'category',payload?,refresh?}` → 来源目录，条目附轻量 `entry` |
| `data.search` | `{source,query,page?,refresh?}` → 完整单页、页号和 `hasMore` |
| `data.detail` | `{source,detailId,refresh?}` → 所选来源的真实详情／线路／文件 |
| `data.metadata` | `{provider,path,query?,imageSize?,refresh?}` → provider 数据及轻量 `entry` 投影；失败不以旧值冒充成功 |
| `data.metadata.entry` | 同 metadata 输入 → 投影后的 `value`、请求身份、成功时间、完整度及 `cache` 状态；刷新失败可返回同身份旧成功值 |
| `data.invalidate` | `{domain}` → 撤指定来源、账号或 metadata 域并等待排空 |

### 真实媒体章节识别

`play.chapters` 的 `{sessionId,occurrenceId,chapters:[{title,start,end}]}` 必须对应当前
occurrence，否则返回 `STALE_SESSION`。没有章节返回空区间。该只读操作不取址、不改
播放位置、不写历史；跳转由客户端在仍属当前 occurrence 时执行 seek。

章节来自内核读取的真实容器元数据，时间为同一播放时间轴的秒数。章节数量与标题长度不设配额，
标题必须是字符串，`start/end` 必须是有限数，
`start>=0`、`end>start`；不符合时整体返回 `INVALID_REQUEST`。
Node 影视 owner 只匹配完整标准标签：片头／片头曲／片尾／片尾曲、
Opening／Opening Credits／Ending／Ending Credits／Intro／Outro／OP／ED（英文忽略大小写）。
允许空白、最多三位章节编号前缀（如 `Chapter 01: Opening`、`01. 片尾`）
或空白分隔的最多三位编号后缀（如 `Opening 2`）；不匹配任意描述性前后缀。
结果保留原区间，去掉完全相同的重复项并按时间排序，不合并、扩展或猜测章节。
普通首末章节、Credits、序章、预告或没有标记的媒体不因此成为可跳区间。

iOS `FilmPlaybackChapterModel` 与 Windows `FilmPlaybackClient` 借用现有 Runtime transport 请求此动作，不在客户端复制分类规则。
同一 occurrence 及章节快照不重复请求；更换 occurrence／章节、禁用或关闭时立即清空并取消，
迟到回复不能覆盖新媒体。回复仅接受来自该输入快照的有限有效区间；
无效回复／请求错误通过 model 的 `error` 状态提供给统一反馈消费者，不插入页面说明文本。
此 model 不拥有内核章节采集、设置开关或跳过按钮；它们由播放器消费者接线，
跳过操作只 seek 到区间末尾，真实媒体结束仍由内核反馈驱动。

### 规则与搜索

无原生注入时，规则文档由 `createFilmRulesService` 唯一读写，默认初始化、保存、恢复及清除
均通过同一 owner。注入时此服务只消费当前原生快照；`rules.get`、默认值及预览仍可读取，
`rules.set/group.set/restore/clear` 拒绝写入。iOS 的普通读取、分组保存、默认值与纯文本
规范化在原生完成，不经这些 HTTP 写入方法；正则编译／执行仍只在 Node。
分组接口的 `group` 为 `episodeClean`／`episode`／`season`／`movie`／`search`，分别对应
`episodeCleanRegexRules`／`episodeRules`／`seasonRules`／`movieRules`／`aggregateRegexRules`。
净化组 `rules` 是字符串数组，匹配组是 `{pattern,replace,flags}` 数组。空数组表示清空该组。
组预览的 `request.section` 须与组一致（`episodeClean` 对应 `episode`）；关联的另一剧集组
只取 Node 已保存配置，客户端其他组草稿不参与。分组保存仅归一化本组，其他组原样保留；
写入失败不发布新快照。未注入模式的 `rules.set`／`rules.restore` 保留整份提交语义。
Windows 页面整份草稿由原生服务提交，不调用这两个运行器写入方法。
保存仅投影当前定义的规则字段；预览和识别直接消费实际使用的规则组，不在调用前或
每次复用不可变快照时重新校验整棵规则树。未使用的组、查询及普通扩展不阻断本次计算；
实际正则错误、文本表示边界、取消和预算仍按执行结果处理。
iOS 页面新增、编辑、删除和恢复默认只修改本组草稿，唯一页头保存提交本组；失败保留草稿。
保存一旦交给稳定草稿 owner，其 Task 会等待实际落盘回执并更新本组草稿；离页或取消页面
等待者不取消该写入，也不丢弃归一化结果。页内测试随页面隐藏或失活取消，旧结果不再发布；
服务保留取消任务直到调用结束，Node 原生程序先停止并排空实际计算再结束取消。
Node 执行快照的 `revision` 包含共享 QuickJS-NG 0.18.0／Unicode 身份与实际规则内容，不等同于原生文档 CAS 指纹或页面保存 revision。搜索和播放持不可变快照，
保存新规则不改变旧任务、不清原始数据缓存，也不打断媒体。设置预览与播放识别使用独立于第三方
脚本的 Runtime/Context；纯计算可中断并排空，失败后下次调用重建同一内核，不回退到 Node vm。

搜索 snapshot 同时含 `cards/rawCards`、原授权 `sources`、原始 `siteItems/tmdbItems`、TMDB 资料、
查询、页轮次及通道状态。客户端只选视图，不排序、聚合、再跑正则或重取同页。
事件复用 `/v1/film/events/{sessionId}` 的 `snapshot`，`sequence/revision` 单调递增；
重连发送最新完整快照，断流只撤观察者。`stop` 撤发布与后续调度，已接纳的有限网络 producer
仍可完成入缓存；`resume` 仅继续未结算工作，失败页只在显式 `more` 时重试。
具体排序、原始身份、完整页和导航要求见[共同搜索契约](../common/film/search.md)。

搜索卡片已携带 `businessId/playbackTarget`，导航可直接传递固定目标。
`searchReference:{sessionId,selectionId}` 可选；装配层通过 `findHandoff` 复用仍存在的 Node
搜索选择及固定规则，搜索／选择不存在时去掉 reference，按输入固定目标 open。
此降级不把旧游标或展示资料变成新 owner 的事实。
重进时显式 `resumeTarget` 保留用户当前选中的元数据、季集及准确源文件；
只有活跃搜索仍可复用结果与游标，不退回初始卡片目标。
交接顶层的 `selectionMembers:[{sourceKey,detailId}]` 保留该选择的完整 typed 成员，
不随晚到 TMDB 将卡片改为 movie/tv 而丢失；当前 group 仅据此补成员，不重新匹配整页结果。
`sources` 保留完整原搜索授权，`results/resultHints` 仅含所选卡片成员；
已确认游标与合法缓存不因卡片成员数量而收窄。
该事实由装配层直接传给播放 owner，客户端同名字段不作为成员依据。
晚到 `search.update` 同样重读，
只补成员或可靠资料，不替换已准备／正在播放文件。没有搜索 reference 的首页、历史及明确站源
入口仍使用原有 open 契约，由 Node 规则 owner 捕获快照。

### 关键字固定会话、智能列表与四阶段智能播放

- **自包含视频源与映射读取**：运行器通过 `nativeSettings` 的 `film.video-sources` 与 `cat.sources` 块实时读取启用视频源、搜索开关、排序、聚合封面站点与网盘别名映射（`mappings`），客户端不再在 `search.open`／`session.open` 上传 `sources`、`installationId`、`generation`、`cacheEntries` 或爬虫 `raw` 行。
- **统一作品身份与固定关键字会话**：作品持久身份统一为 `targetId = "work:<sessionKey>"`（以净化后标准作品词 `keyword` 锚定），历史、人工匹配、错误片源屏蔽与点映偏好全部绑定该主键。会话在运行器内存中按 `sessionKey` 保持热态（`IDLE_SESSION_TTL_MS = 15 分钟`、`MAX_IDLE_SESSIONS = 24`），离开播放页仅解绑媒体租约；TMDB 与豆瓣作为会话元数据槽位挂载。搜索页与播放会话共用 `data.search(source, query, page)` 缓存与 in-flight 合并；从搜索词 `Q1` 进入关键词为 `Q2` 的卡片时，`Q1` 已缓存结果以 `attachedDisplayOnly` 挂入 `sourceMenu` 供展示切换，而 `search.more` 按 `Q2` 扩搜。
- **未配置免请求与豆瓣游客态边界**：未配置 TMDB 时跳过官方 TMDB 请求；未配置豆瓣 Cookie（游客态）时仅允许对携带豆瓣 ID 的入口卡片调用 `/rexxar/api/v2/{movie|tv}/{id}` 读取简介与 `episodes_count`（生成 `1..N` 剧集列表，不复制主剧简介到单集，单季剧默认归第 1 季，单独第 2 季初始化至首个可用季集），绝不调用 `searchDouban`。当可用视频源与人工匹配源均为 0 时，发布 `noSources: true` 与 `error: "NO_VIDEO_SOURCES"`（双端统一显示 `暂无可用视频源`）。
- **单次识别复用与网盘凭据边界**：每个站点结果按签名经 `ensureRecognized` 执行一次识别并缓存不可变快照，浏览、`智能列表`、切集与智能播放共用同一结果，切集不清空 `session.candidates`。`pan-list` 保持 5 分钟鉴权凭据 TTL 与站点作用域；客户端快照绝不暴露 `fileId`/`stoken`/`fileToken` 等网盘凭据，真正取流时若凭据过期由 `data.js:resolveValue` 经 `shareOrigin` + `stableFileIdentity` 内部透明重拉刷新。
- **无元数据「智能列表」与六级季度优先级**：当会话无 TMDB 且无豆瓣数据，且有效剧集站点结果 `>= 2` 时，`sourceMenu` 首位生成 `智能列表`（`id: "smart"`），按 **1) 文件名季集 > 2) 展示名季集 > 3) 网盘目录唯一季号（`folderStats` 含纯画质子目录向父目录穿透） > 4) 站点原始标题 `seasonRules` 提取季号 > 5) 手动匹配季提示 > 6) 无季标默认第 1 季低优兜底** 聚合分季与集数；选集区提供 `episodes.more`（「加载更多」）增量展开未读站点／分页。
- **四阶段智能播放与语义快照**：智能选源严格按 **Stage 0 已缓存上下文候选（邻集预取 -> 当前同源同线亲和 -> 会话／智能列表已解析候选） -> Stage 1 历史记录（先网盘分享直展 `history_list`，再站点详情 `history_detail`） -> Stage 2 人工匹配源（连续 3 次失败自动停用） -> Stage 3 智能搜索（按已缓存可用、显式季标、`vod_remarks` 更新集数 `>=` 目标集、精确键、相关度与站点顺序预排，并在请求 `detail`/`expand` 前前置过滤 `searchable === false`、`smartSkip`、`siteCleanKeywords` 与 `film_blocked_sources`）** 执行。会话对外统一输出规范化 `work`、`sourceMenu`、`lineMenu`、`directory`、`player`、`noSources` 快照，客户端只发送 `session.command` 的 `browse.source`、`browse.line`、`browse.season`、`browse.refresh`、`episodes.more`、`search.more` 等展示动作，使用 `play.resolve` 取址。

资料库启动不预检全部控制记录的业务语义；普通更新只校验实际新增或修改的记录，未改的坏兄弟保留原存储行，实际选用坏记录仍明确失败。history、manual、block、group 与偏好输入只投影已有 typed 字段，普通扩展不拒绝操作，也不进入永久存储；人工匹配保存省略的分享口令、季提示和来源字段按本次选择清空。

资料库和元数据缓存采用关系表、typed columns 与有序子关系，单次变更只更新所属实体和关系；metadata owner 保留上游扩展需要的 typed value-tree，不保存完整 JSON 文档。原生配置注入时只使用原生 owner 的偏好事实，缓存与收藏仍按各自 owner 管理。

`entrySurface:'home'|'search'` 标识进入位置；snapshot 的 `targetId` 保留当前稳定作品身份，
客户端不据显示标题重新构造来源。
首页豆瓣 subject 只是 TMDB 查找种子，不建立独立豆瓣播放会话。Node 按标题执行一次
TMDB SearchMulti 首页查询，按真实媒体类型及年份选择匹配，命中后读取该 TMDB 详情；没有匹配时保留
`kind:'group',members:[]` 的等待态和原卡片信息，不自动调用站点搜索。
`entryResolution` 区分 `loading`、`matched`、`unmatched`、`error`；
其他入口为 `null`。只有 `unmatched` 展示手动搜索动作，请求失败不能当成未匹配。
用户点击“搜索剧集”后才发送 `search.more`；选择已有站点只读取准确详情，
选择网盘／线路再按需读取其目录，均不重新按标题智能匹配。
空等待组仅由 seed 转换创建；调用方传入的空 group（`target` 或 `resumeTarget`）
均以 `SOURCE_NOT_FOUND` 拒绝，携带其他有效恢复目标也不例外。
等待组获得真实成员后，全部成员撤销表示来源失效，不再作为首次 seed 等待态；
刷新不重新查 TMDB，搜索／交接及晚到搜索结果不能补回该组。

source 包含 `key,engine:'cat'|'source',installationId,siteId,generation,name`；
portable source 另带 `revision`。原始详情、线路、集数标识保留 string／安全整数
类型，0 合法。未知线路名称只显示、原样调用，不由客户端猜测网盘种类。

既有搜索结果用 `results:[{sourceKey,items}]`、`search:[{sourceKey,page,completed}]`
交接。items 是完整原始行，详情 ID 保留 JSON 类型；page 是最后已确认成功页。
有效 pagecount 优先；缺少时，完整非空页继续，空页或整页没有新增 typed 身份才结束。
失败不推进页码，在途／取消不标成完成。`metadata` 只提供立即展示，
不凭调用方布尔值宣称完整／新鲜。已有成功数据
通过 `cacheEntries` 交接：

```text
kind: search | detail | metadata
value, completeness: partial | complete, fetchedAt, expiresAt?
search: source, query, page
detail: source, detailId
metadata: provider, path, query?, imageSize?, settings:{revision}
```

请求身份、配置代次和原始时间必须来自实际 data owner。`data.cache.entry` 导出同一
记录，不重置 TTL、不请求上游内容。旧代次／过期记录不成为新命中，partial 不冒充
full。可选 handoff 中内容无法消费的记录仅作为缓存 miss，健康记录继续接收并按需
真实加载；请求身份、配置读取及取消错误仍按原语义失败，显式 seed 仍报告坏内容。
一个 32 MiB 有界内存缓存拥有数据、完整度、过期时间和 in-flight 合并；超预算
结果完整返回但不在内存保留，不截断业务页。站点数据、盘列表、stored、短效 URL
随进程，仍分别按真实来源／账号／模式与短效期限失效。TMDB／豆瓣业务元数据另以
共享 SQLite 的 metadata 组件、类型化实体及关系原子持久，复用相同缓存 owner；
请求身份不以明文文件名或持久请求对象泄露凭据。历史／人工匹配／屏蔽属于独立资料库。

会话保留已读取资料的线路／季集投影及浏览选择，不拥有第二份 TTL。
每次浏览 detail 仍经过 data owner 的来源有效性和缓存判定；相同不可变条目或实际相同内容
复用规整详情、完整识别目录和所选线路投影，不因取址、失败或进度快照重新识别。
分享扩展从原 detail 的分享行重新交给 data owner 判定盘列表／账号有效性，
不能以已展开的展示行绕过列表期限。真实资料变化更新投影，撤权或会话释放撤销 Node 执行资格；
原生已加载展示的保留由[页面契约](../common/pages/data-requests.md#展示与执行生命周期)约束。
元数据季集 map 按资料引用复用，可见集另随北京时间日期和 preview 改变；
已加载季和关联资料不变时切回沿用原投影。上述引用只用于派生复用，不替代来源／账号／配置验证。

Pan `settings.get` 的坏账号以 `{provider,errorCode:'CORRUPT_STORAGE'}` 表示，不包含
伪造的 `revision/configured`。Film 仅验证本次选中的百度、普通夸克、普通 UC、天翼或移动
账号；其他坏账号不阻塞健康账号的 list／play，未知 provider 不注册能力。
选中坏账号明确失败，所选身份重复或非法代次返回格式错误；真实账号身份与 revision、
`STALE_ACCOUNT`、取消和失效排空继续核对。

元数据状态是组件级的 `ready/empty/missing/failed`；正常空值和未公布排期是成功数据，
摘要不能冒充详情，季度概要不能冒充逐集响应。`metadata.entry.cache` 包含
`status:'fresh'|'stale'`、可选 `error:{code}` 及 `components`；各成功组件保留各自
`fetchedAt`，读取、搜索摘要或只补演员／图片不会续期整份详情。有效完整响应的空字段和
删除季集覆盖旧值，失败不清已有成功内容，不把旧值标为新鲜。

电影稳定详情十四天；TV先判断所需详情／季度组件，再按 Ended、下一播出日或未知状态
选择十四天、北京时间播出日边界或一天。season结合真实集数、父季度声明及排期，
只对当前请求补全；未来总集数不是已播证据。父详情的相关季集／状态／排期改变后重新判断
该季，常驻页面与全库不轮询。搜索结果六小时，豆瓣热门列表一小时。
显式 `refresh:true` 只绕过准确请求的有效期／当天成功抑制，不清全局；默认请求复用有效数据。
页面停止等待不取消已接纳producer；来源／账号／配置失效和真正关闭则撤代次并排空，
旧在途不能回写内存或持久文件。

搜索与播放均使用 `film.data.search/metadata`。TMDB 搜索请求为
`/3/search/multi`、`{query,page:1}`、`imageSize:'w500'`；
完整详情为 `/3/{movie|tv}/{id}`、
`{append_to_response:'credits,similar,images'}`、
`imageSize:'original'`。运行器按当前设置补充语言、地区和成人选项；有效查询字段和图片尺寸属于缓存身份，不从展示快照伪造完整记录。
原生不再拥有独立的成功详情缓存或跨请求合并；当前页面仍可持有展示快照。
列表中可定位的坏条目不使健康兄弟丢失；真正缺失列表或非空列表全不可用仍报告失败，
不伪装成成功空页。豆瓣搜索只消费 `query`，额外材料不进入实际请求或缓存身份。

来源结果、完成页与来源缓存的交接还须证明来自同一个运行器 owner；Cat 的
generation 数值可能在新进程重新从 1 开始，不是跨进程授权证明。Windows 用仅在进程内
保留的 `DataOwner` 绑定原数据 producer，导航持久化不序列化它。换 owner 或缺少证明时，
原结果通过 `resultHints:[{sourceKey,items}]` 保留准确详情指针与原备注，按需读取新 owner
的 detail，并以真实返回记录重新匹配目标后才生成候选；不预抓全部详情。
元数据智能路径重验标题等匹配证据；站点精确路径仅核对真实来源、typed 详情及准确文件，
不将旧展示标题变成精确取址的匹配门禁。
旧搜索页完成状态和来源缓存不跨 owner；metadata 记录仍按原配置 revision、时间和完整度验证。
新 owner 绑定通过既有来源 owner 取得当前 ready 来源，只使用其与原授权范围的交集；
当前季集及原始单源选择不退回首集，不扩大为全站。普通 SSE 重连仍只取同一会话快照。
重开交集按 engine／installation／site 等授权身份判定，名称变化不撤销来源。
当前 generation／revision 用于新请求，原 producer 证据及旧数据代次不改；
group 仅移除已经不可授权的成员，仍可使用原范围内其余有效来源，
没有有效成员时明确失败，不追加新站点或降成代表 raw。

### 读取恢复

`session.open.restoreOnly:true` 表示只恢复业务会话与展示，不触发自动 `play.resolve`；该请求不接受旧的 `browsing` 快照作为目录恢复凭据。重开后的 `sourceMenu`、`lineMenu` 与 `directory` 从当下重新装配的来源及资料事实计算。尚未恢复上一次手选线路或资料浏览切片的实现差距见任务进度记录。

晚到搜索关联也检查 `restoreOnly`：可以补充已证明的元数据，但不把当前目录选择
切为智能播放目标，不触发自动播放／准备。真实 App 返回、重连及导航顺序仍需实际验收。

### 晚到搜索交接

当前卡片来源范围遵守[共同搜索契约](../common/film/search.md)。`sourceMenu.options` 是
当前已准入、可浏览的来源与资料项，不等同于完整原始搜索页。
Node在接纳初始结果、`search.update`和后续搜索页时统一核对内容归属；搜索owner已证明的
typed成员、准确原始单源以及同目标历史／人工关联保留各自身份依据，不改为标题猜配。
其他原始结果只留在既有data搜索缓存；搜索游标的前进／完成由原始页身份判断，
不能因本页没有当前作品就提前宣告搜索结束。同内容分季不按当前播放季集从菜单删除，
元数据智能播放仍另行核对该季集资格。客户端不再自行筛选来源。
已准入的当前owner搜索结果可复用稳定卡片／可靠carrier的元数据内容身份，但不因此免除
真实年份、季数、类型及显式provider ID冲突检查；未验证旧hint必须以当前详情重新证明。
仅由历史／人工关联加入的目录不因此获得独立内容证明；编辑或撤销关联后，
不能借用卡片身份继续智能选用旧目录，仍独立成立的搜索／typed成员证明不受影响。
内容准入计算属于页面会话；开始播放另一文件只撤销播放目标计算，
不取消在途的来源更新。停止或关闭页面仍撤销该会话全部计算。

搜索页的 `search.update` 命令携带 `searchReference` 与当前 `sources`；
装配层从 Node 搜索 owner 重读
`{selectionId,revision,selectionMembers,sources,results,resultHints?,search,cacheEntries?,metadataTarget?,metadata?}`，
而非采用客户端上传的同名事实。
交接顶层 `selectionId` 是初始稳定 target.id，而 `searchReference.selectionId`
是搜索投影的 opaque `displayKey`，两者不要求相等；revision 为 Node 搜索会话的单调发布代次；
只接受同一选择、原 scope 和 generation，不能追加授权来源。
跨 owner 仍降 hints，不传旧游标和来源 seed。已停止／释放的会话不产生新请求。

更新只合并已经取得的成功页、成员和已证明的元数据关联，不自动重搜或预读全部详情。
`metadataTarget` 必须来自共享搜索的真实承载卡，包含 movie／tv、provider 和 ID，
完整资料由统一 data owner 读取。原 group 尚未用户选集、且没有 pending／current 时，
可保留 selectionId 升为真实元数据目标，并按平台触发规则继续；已有媒体则仅补充展示资料
及可明确选择的 metadataSources，不能猜当前季集、替换 occurrence 或重启播放。
raw 保持准确单源／详情，不接受关联扩大。页面重进保当前已选 target，
包括 raw 的 opaque candidateId，不回初始请求闭包的目标。

## 匹配与页面命令

- 两类业务分派、默认选择及智能净化作用域遵循[共同交接契约](../common/film/search.md#搜索到播放详情的交接)，
  不以入口 displayKey、成员数量或自动触发判断智能播放。
  - 客户端在会话打开后按各端策略启动 `play.resolve`；iOS 读取本地 `iosAutoPrepare` 决定是否自动准备，Windows 自动入口直接请求 resolve。`restoreOnly` 不自动取址。
    Resolve 同时选择来源／候选并调用 Cat `play` 或 `pan.play`，返回标准 `play` 包；请求中的 `mode:'direct'` 和精确来源／详情／线路／playId 描述用于目录文件直连，跳过智能匹配。
    `smart` 模式按有效候选、历史、人工匹配及来源搜索策略选择；只有同一真实内容和集身份才承接位置，电影不造集号。
- 元数据智能阶段：可用候选 → 历史 → 人工匹配 → 已得结果与增量搜索。`play.resolve`
  等候运行器本轮实际解析结果；输出首帧／媒体失败由客户端内核 owner 管理。candidate 身份
  防止运行器重复尝试同一失败资源。
  已过期元数据可以继续展示，但不能据此解析／播放新候选；先刷新当前准确资料，
  刷新失败保留展示及真实错误，不把旧资料标为 fresh，不影响已提交的当前输出。
  站点目标先建立准确来源与必要目录，直接沿现有 detail／expand／resolve 取所选文件，
  不进入上述智能阶段；缺失的准确文件返回 `NOT_FOUND`，真实取址错误原样保留，
  不重新匹配、继续全站搜索或替换其他文件。
- `search.more` 只加载尚未完成来源的下一页；菜单打开不产生请求。
  `browse.source {sourceId}` 只读取所选站点 detail／必要的分享目录；`sourceId` 也可指向
  `sourceMenu` 中已证明关联的 `meta:<provider/id>` 资料入口。选站点后发布 `lineMenu`，
  `browse.line {lineId}` 只展开当前选择的线路；`browse.season {season}` 读取该来源／资料的
  季目录，`browse.refresh {refresh?}` 刷新当前所选目录。初始读取在 `directory.loading` 发布，
  成功空目录不造候选，失败发布 `directory.error`，不把未解析分享当作成功文件。
  切回已加载线路沿用上次选择，网盘列表有效命中不重复请求上游。两端按来源、typed
  线路、资料和季度保留成功展示切片，正常切回不发送 browse RPC，不另建业务 TTL。
  目录浏览仅更新展示，不改变当前 occurrence 或自动策略，浏览加载／错误也不覆盖播放状态／错误。
  关联查询不阻塞主资料匹配。
  同一作品的豆瓣 subject 按已确认分季归入一个豆瓣选项，各季保留原 subject 身份。
  可靠豆瓣资料和选项不因季度坐标／集数与 TMDB 相同而删除。可信 `doubanSeasons` 优先于
  豆瓣原始 `seasons` 关联条目。季度划分相同时按季／集映射，否则只按可靠全局
  集号映射；已对应集复用真实 TMDB 集名、剧照、简介、时长及播出日期，未对应集
  保留豆瓣坐标与原生封面回退。映射不替换豆瓣身份／总集数，也不重排原始文件。
  切回 TMDB 按当前真实季度读取 owner 已缓存的完整季资料，不能以集数占位覆盖它。
  TMDB 补充季资料的真实失败通过 `metadataError` 报告，已有旧资料仍可展示；
  不把可用的豆瓣主资料变为空列表，也不以主资料成功掩盖辅助资料刷新失败。
  `browse.season {season}` 按需真实分季；映射无证据时不造季或集。
- `browse.refresh {refresh?}` 默认显式刷新当前元数据及所看季、或准确站点详情／线路目录。
  `refresh:false` 用于普通页面恢复，仅让owner判定是否过期／缺资料，不强刷。
  snapshot 的 `error` 非空且 `errorStage` 表示运行器业务初始化失败时，显式刷新重跑对应资料读取；成功前不允许基于过期资料启动新媒体。初始化失败没有可重试的媒体候选，不能用取址重试恢复。
  保留旧成功展示并报告刷新错误，不更换当前播放文件或目标坐标。
  已加载目录在校验期间以 `directory.refreshing:true` 保留 rows，不先发布空目录再还原。
  新成功资料已删除的线路／文件不能因随后扩展失败而回滚复活。
  `work` 保持稳定主作品身份，资料入口在 `sourceMenu`，所选季度及目录在 `directory`；资料刷新失败不替换已确认的主身份或季集。
- `play.resolve {mode:'direct',direct}` 接收从目录项原样传递的 Cat 来源键、详情 ID、线路 ID、
  `playFlag` 与 `playId`，可附文件名和路径作为精确对应信息；Node 对照已读详情与线路／episode
  验证后调用对应底层 `play`。缺项、旧目录身份、伪造线路或文件返回失败，不降级为智能搜索。
  兼容的 `itemId` 解析也只按当前 session 已知 candidate 或 raw 目录身份识别。
  普通 `group` 保留真实成员，用户仍可精确选择 owner 已提供的其他合法目录文件，
  不将其冒充原组成员；伪造候选与失效来源仍拒绝。
  `next/previous` 使用实际播放资料映射与真实列表，不读取正在浏览的另一套资料。
  同集换源保进度和暂停意图，新集从正确起点，替代失败保留可用旧流。
  旧流结束只负责其历史与释放，不能覆盖后发的选集／换源意图。
  当前尾部无下一集或所选季缺失时先让owner检查相关资料／目录，仍无真实记录则结束／报错，
  不凭总集数造下一地址，也不全站重新搜索。
  Windows 原始来源续播按已保存的稳定候选身份恢复文件；文件已不存在时不把旧进度套给其他文件。
- `play.resolve {action:'pan',pan}` 固定标准盘族；`action:'quality'` 固定质量并保持另一维偏好。
  `action:'switch'` 临时排除准确失败／当前 candidate 并重新调用取址；`play.block {occurrenceId}`
  持久保存目标＋站点详情＋线路屏蔽项，确认框捕获的 occurrence 若已变化则返回 `STALE_SESSION`。
  写失败不得提前改变匹配结果。
  direct/current 的排除限定同来源详情与当前文件身份，不以标题或其他作品候选补位。
  smart 的失败候选通过 `failedCandidateId` 精确排除；筛选或失败后的重新解析刷新短效地址。
- `action:'retry'` 重新取同一失败／当前 candidate，恢复其位置与暂停意图。客户端不发送媒体内核 attempt ID；
  运行器通过当前 session 的 `lastFailed` 管理失败候选与短期地址缓存。
- `preview {enabled}` 只切未播集显示／选择范围并按内容持久；不凭目录最大集号
  推已播。`shortvideo {enabled}` 控制短视频展示模式，不隐含预取或媒体租约。
- 人工匹配连续三次 bootstrap detail/list 请求失败可自动停用；取消与解码失败不计。
  修改引用／季线索或停用在保存成功后撤销旧关联及在途取址；旧在途
  不能覆盖新记录的失败状态。已知人工分享列表同样参与相邻取址／媒体缓存。
  设置包含三维规则顺序、盘序、关键词序、净化关键词、`iosAutoPrepare` 及
  `metadataViewProvider`（只接受 `tmdb`／`douban`，默认 `tmdb`）。
  资料视图偏好由设置 owner 持久化，用户手选视图由原生写入该偏好；浏览命令本身不写设置。
  新页面按偏好选择可用资料，仅有其一时临时使用该 provider，不覆盖偏好；
  已明确选择／恢复的本页资料身份不被迟到关联查询改回默认。顶部作品资料不使用此偏好。
  同值通知不重发状态；只改变显示偏好或 `iosAutoPrepare` 不重启在途取址、
  不切换当前 occurrence，自动准备开关只用于后续自动入口。
  净化只限制元数据智能选源，不限制普通 `search.more`、来源选择或精确文件。
  实际选路策略变化重核 prepared 与发现范围；来源改名仅在净化资格改变时触发重核，
  其他改名只更新标签，不强停此前已开始的 current 媒体。
  原生设置块通知与直接设置操作共用已观察的 provider 状态：
  `pan.accounts` 仅撤销实际 revision 变化的网盘 provider，`cat.sources` 仅撤销
  实际 generation／revision／执行状态变化或移除的 installation；网盘接管开关或别名
  变化会撤销 Cat 来源的旧目录与媒体，防止继续使用此前接管方式生成的结果。
  显式与主动账号同步收到脚本持久保存回执后，通过 installation／generation 的
  `script-account` 依赖撤销原始脚本目录、搜索、详情、取址和 handoff；脚本没有公开
  每项结果所用账号，因此该依赖覆盖对应实例的脚本结果。已交接的 pan 分享／文件、
  内置目录和当前媒体只消费来源身份及 pan 账号，不因脚本保存而撤销；同账号代次
  Cookie 轮换触发脚本同步时，正在执行的内置列盘／取址继续完成。混合详情撤销
  脚本部分并保留 pan 部分，后续脚本消费重新读取当前详情。
  未变化账号、来源的
  目录、候选数据和当前 occurrence 保留；真实撤权仍同时作用于 data、播放、
  搜索和清洗器 owner，发布失效并等待实际流请求排空，不以设置成功回执推测实际提交结果。

开启网盘接管后，脚本请求落入尚不支持的端点或无法确定分享身份时，不发送该网盘请求。
本次调用的明确接管失败以 `PAN_INTERCEPTION_UNSUPPORTED` 原样通过 film 返回客户端，
提示关闭对应网盘接管后重试；脚本返回空详情、原始 opaque ID 或另一成功分享都不能
掩盖该失败。无失败且准确交接的分享作为按需入口使用，占位响应不代表内置 pan 已列盘
或账号已验证成功。

## 观察与媒体反馈

GET `/v1/film/events/<sessionId>?after=<sequence>` 的帧编码由 `@meowfilm/runtime-bridge/sse` 提供，见[公共运行器](runtime-bridge.md)。

仅消费单值整数 `after`；未知查询项不参与观察位置，也不使有效订阅失败。

```text
id: sequence
event: snapshot
data: JSON
```

只保留当前状态并随背压合并，不积累无限事件历史。重新连接先交当前快照；
断开观察不关闭业务会话，也不停止实际媒体。snapshot 含 `sessionId`、`sequence`、`rulesRevision`、
`targetId`、`keyword`、`stage`、`error`、`errorStage`、`reportError`、`noSources`、`work`、
`sourceMenu`、`lineMenu`、`directory` 和 `player.current`（含 `occurrenceId` 与 `candidateId`）；
不含 URL、头、分享密码、playId 或 DRM key。
仍发送完整快照，sequence 语义不变；没有新增目录 revision 或差量协议。

`work` 是独立作品投影，包含稳定作品身份、标题及真实元数据；`sourceMenu` 中的
`meta:<provider/id>` 是已证明关联的 TMDB／豆瓣资料入口。已有真实 TMDB 资料时固定优先，仅简介为空时使用可靠关联的豆瓣简介；
无 TMDB 时使用可靠豆瓣资料，不采用站点简介。豆瓣多季总量只汇总已确认且不重复的季，
没有真实总量时计数为 null，不从所选网盘文件数猜测。`work.metadata` 提供所选作品的
完整 catalog 资料（包括图文、评分、类型、演职员、推荐及其稳定业务身份），不是浏览切片；
TMDB 空简介的可靠豆瓣填缺同步投影至该资料。收藏／页面入口身份仍使用 `targetId`，
不因关联 provider 变化改成另一作品身份。浏览站点、资料或季度不改变这一规则。

`directory.items` 是具体站源按可靠季映射过滤的选集；首次加载失败或线路真实缺失时为空，
已有有效展示的刷新失败不清空目录。错误由客户端
统一浮层显示，来源菜单仍可切换。`directory.rawItems` 保留完整所选线路供原始目录，
目录浏览不转存、不自动播放。资料入口的 `directory.items` 仅包含真实资料季集。
电影候选按质量排序；原生提供固定宽度、截断长文案。

`play.resolve` 返回标准 `play` 对象及 `sourceInfo`。多地址保留来源次序和标签，客户端
按该端内核依次尝试；失败反馈携带 resolve 返回的 `candidateId` 并重新解析，不共享
Windows／iOS 内部 decoder lease 身份。上游请求头随每个直接地址交原生内核消费；
  只有 HLS 清洗或 ClearKey CENC 才产生本地短期媒体 URL。Cookie／headers／DRM key
不进入公开候选或快照。
候选和公开投影保留实际存在的 `quality/resolution/fps/codec`；这些字段来自网盘／媒体
规整，不由客户端从站点名、线路名或标题猜造。

来源 `play` 若提供多候选地址，包内标签保留供客户端和诊断显示；运行器不假定一个地址是
HLS variant，也不从 Cat 私有 `_meow` 字段生成质量菜单。显式 `quality` 条件只作用于
候选真实提供的 quality metadata；普通 provider `play` 不增加 transcode 参数。

客户端以 `play.progress` 报告真实 position/duration/paused，并以 `play.block` 屏蔽当前
occurrence 对应来源／线路。Node 通过 `play.chapters` 按当前 occurrence 识别真实容器章节。
历史按真实播放回执与进度节流持久化；只有底层 `play` 明确返回 `watchReport:true` 时，
运行器才调用正式 report action，并保留原 Cat `flag/id`，拒绝任意回调 URL。错误单独显示在 `reportError`。

Node snapshot 的 `errorStage` 只描述运行器业务匹配或地址解析阶段，错误码来自对应 Cat／source 调用的有限业务分类；平台媒体内核失败由客户端 owner 管理，不通过旧 `media.failed` 回执上报。候选解析期间运行器继续发布真实来源／候选失败进展，但不反复发布临时 `session.error`；最终无可用结果才发布准确的运行器失败。不改变准确文件播放的匹配范围。

媒体内核的首帧、暂停／seek、实际失败与关闭由客户端原生媒体 owner 管理，
不向 Node 发送内核生命周期 ID 或媒体资源 lease。Node 只接受 session 中当前 `occurrenceId`
的 progress／block／chapters；过期 occurrence 返回 `STALE_SESSION`。

## 停止、撤权与本地流

普通停页停止新调度，有限在途数据可进入有效缓存，不回写旧 UI。账号／安装代次
失效及 runtime close 则取消 producer、撤销清洗器路由并等待实际 HTTP 资源请求排空。
会话向多步骤 data 调用传入 `canSchedule`，按该动作的代次在下一个上游请求前停止；
不把它接入已开始的缓存 producer。明确重新浏览／播放可开启新动作，最终观看上报仍独立排空。
系统 owner 或 PiP 可以要求 `session.release {keepMedia:true}` 保持业务会话，普通离页会停止
业务调度；各客户端仍独立负责本地内核暂停、继续及排空。该字段不转移原生媒体资源的所有权。
普通地址不经过 Node 媒体中转。
当 `play.resolve` 选择的根地址需要 HLS 清单重写或支持的 ClearKey CENC 解密，Node
`streamCleaner` 为该播放结果创建短期 localhost 流路由，负责子清单、segment／密钥映射、
Range/HEAD 和流背压。HLS、DASH manifest 与分片按流处理；progressive CENC MP4 会先完整读入内存并解密，之后才从本地响应支持 `Range`。路由不是通用带头直链 proxy，也不转码。
清洗路由及解密密钥随 provider/source/account 失效、空闲过期或运行器关闭撤销，并等待
全部在途响应退出。内核仍须管理自己的直连 HTTP、解码、surface、音频和系统生命周期。
