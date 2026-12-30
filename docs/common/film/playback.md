# 影视播放架构与会话协议

运行器持有作品会话、候选发现、规则执行、取址、历史、人工匹配和错误片源屏蔽。双端通过 `film.playback.v1` 消费相同业务投影；原生 owner 持有解复用、解码、视图合成、音频输出和系统媒体会话。搜索身份与入口交接见[影视搜索](search.md)，运行器字段见[会话协议](../../runtime/film-playback.md)。

## 架构分层与边界原则

1. **流规整前置**：普通带 `Cookie`、`Origin`、`Referer`、`User-Agent` 的直链由原生内核连接上游。运行器处理非标清单、伪装头和受支持的加密输入，输出标准媒体；原生内核不承载特定采集站适配。
2. **平台无关的清洗基准**：以标准播放器 `libmpv` 原生能力为水位线，运行器不感知客户端平台或具体内核。能力差异通过同一 `play` 包的本地规整地址及原始地址候选表达。
3. **底层猫源与业务会话解耦**：标准 `home/category/search/detail/play` 能力保持来源协议，作品聚合、智能选集和失败排除由上层会话管理。未接管网盘沿原脚本 `detail`／`play({flag,id})` 执行。
4. **内置五盘惰性接管**：百度、夸克、UC、天翼、移动分享只在用户选择线路或智能选源需要时列盘，真实文件取流时再 `pan.play`。开关和账号归各自 owner。
5. **单往返多候选起播**：一次 `play.resolve` 完成业务候选定位与底层取址，返回标准播放包；原生按顺序消费地址并以真实首帧准入输出。视频表面内嵌宿主合成树，原生媒体身份不成为运行器租约。

## 会话身份与四阶段智能选源

作品持久身份为 `targetId = "work:<normalized>"`；所有历史、收藏、屏蔽与会话引用均使用该规范化 `work:` 身份，固定标准 `keyword`；TMDB／豆瓣是资料槽位，不替换收藏、历史或屏蔽的归属。`sessionId` 标识业务会话，`candidateId` 标识具体候选，`fileIdentity` 识别同一资源，`occurrenceId` 标识一次成功解析的播放实例。浏览来源、线路和季度独立于正在播放的目标。

`mode:'smart'` 接受目标季集及可选盘族／画质约束；`mode:'direct'` 按目录提供的准确来源、详情、线路和文件身份取址，跳过跨站匹配。明确目标缺失返回失败，不用其他同名文件补位。

```mermaid
flowchart TD
    A["目标作品与季集"] --> B["Stage 0：缓存候选与线路亲和"]
    B --> C["Stage 1：history_list → history_detail"]
    C --> D["Stage 2：manual 人工绑定"]
    D --> E["Stage 3：预排序结果与渐进搜索"]
    B --> F["候选解析与单次 play.resolve 返回"]
    C --> F
    D --> F
    E --> F
    E --> G["发现完成后解除早停高门槛；耗尽则明确失败"]
```

图中后续阶段仅在前阶段未成功时进入：

| 阶段 | 调度与命中规则 |
| --- | --- |
| Stage 0：`cached` | 默认策略先试当前 `(sourceKey,detailId,lineId)` 亲和候选，再试会话已识别候选；亲和详情尚未加载时先消费该准确结果，避免原始卡直选误读其他站点 |
| Stage 1：`history` | 有观看锚点时先执行 `history_list` 分享直展，无需站点详情；未命中再执行 `history_detail`，优先历史线路 |
| Stage 2：`manual` | 按持久人工绑定读取分享目录或站点详情；成功 bootstrap 清零失败数，连续三次有效 bootstrap 失败且 `autoDisable:true` 时自动停用，继续后续搜索。取消不计数，原生解码失败不计入人工绑定失败 |
| Stage 3：`searching` | 先预排并消费已有结果，再按 `sourceOrder` 让各合资格站点独立并发读取未完成站点，单站预算 15 秒；每个来源独立游标，取得一页即消费其结果；命中即停止派发后续站点，不等待已在途站点。浏览的 `episodes.more` 同样让各来源独立并发补搜，两处各自持有独立搜索令牌，互不取消 |

Stage 3 的结果预排顺序是：有可用缓存详情优先、失败结果靠后；多季目标优先同季提示，再无季提示（目标第 1 季时 `seasonHint === 1` 权重高于无季标，目标更高季时显式同季优先于潜在合集）；更新进度未知或已达到目标集优先；原始标题规范键精确匹配优先；相关度降序；用户来源顺序。实际 `detail/expand` 前检查来源资格、净化词、人工绑定和屏蔽，不对不合格来源发请求。默认站点净化词为 `直播`、`体育`、`听书`、`舞曲`、`哔哩`；显式安装的短剧猫源正常参与智能搜索匹配。

`!discoveryComplete` 时还有早停高门槛：`pan` 约束只让 `8k/4k_hdr/4k_fps/4k` 候选立即起播；`quality` 约束在当前存在盘族时只让同一盘族目标画质候选立即起播，当前为普通站线路、没有盘族时不增加盘族门槛。全站发现完成置 `discoveryComplete:true`，解除此门槛，再从完整可用候选池按比较器选择。盘族／画质约束本身始终保留。

## 选集净化与季度映射

出厂默认唯一来自 `packages/film-rules/defaults.json`。原生持久化非空 `pattern` 及原始 `flags/replace`；运行器解析正则字面量、归一化文本、跳过空白行，在 QuickJS 执行。非法正则可保存，执行时返回对应规则错误。

| 规则组 | 责任 |
| --- | --- |
| `episodeCleanRegexRules` | 季集标记数字归一化后的累计文件名净化 |
| `episodeRules` | 净化结果的首个季集匹配与替换 |
| `movieRules` | 电影文件资格匹配 |
| `aggregateRegexRules` | 搜索标题聚合净化及查询尾数保护 |
| `seasonRules` | 从作品原始标题提取季度／年番线索 |

文件候选先取显式 episode，再文件名，再去 `@` 前缀的展示名。季度按下表顺序选取，`seasonRank` 表达三层置信度：

| rank | 季度证据与顺序 |
| --- | --- |
| `4` | 文件显式 `season` → 文件名季标 → 与集数无冲突的去前缀展示名季标 → 有集数时目录 `folderStats` 唯一季度；纯画质子目录如 `4K/` 可继承父目录季度 |
| `3` | 线路显式季号 → 详情显式季号／原始标题 `seasonRules` 线索 → 人工绑定 `manualSeasonHint` |
| `0` | 无季度证据；符合第一季范围时隐式第一季，或满足条件时按连续集号降级映射 |

元数据建立 `(season,episode)` 和 `globalEpisode` 唯一索引。普通季按季号升序累计，`globalEpisode = 前面普通季集数之和 + episode`；特别篇不计入累计。缺失前序季／集数或冲突记录不声明可靠全局偏移。只提供总集数的季可生成数字集号，不生成集名、剧照或日期。

先匹配明确全局坐标且核对局部坐标，再匹配严格季集。多季作品满足“基线资料只有一个普通季或无基线、第一季集数已知、当前目录最大集号大于第一季集数”时，才允许把文件集号当累计 `globalEpisode`，标记 `degraded:true`。无季号的降级候选 rank 置 `0`；有明确季度但严格匹配失败后降级的候选保留其证据 rank。无季号、未降级且 `episode <= 第一季集数` 时可作为 `implicitSeason:true` 的第一季 rank `0` 候选。没有元数据时保留识别出的真实局部坐标，无季标有效集号归第一季低置信度，不虚构跨季偏移。

多季判定综合 `requestedSeason > 1`、官方资料普通季数 `> 1`、非屏蔽且非仅展示站点结果的 `seasonHint > 1`，以及已识别（非 `implicitSeason`）候选跨越多个正季或存在 `season > 1` 的证据。智能列表在结果尚未加载详情、缺少识别缓存或仍含未展开分享时，把无季标结果预建到第 1 季桶，避免第 1 季缺失导致自动跳到第 2 季。多季目标下：未加载且无季标的结果，若同站源另有非屏蔽、非仅展示且 `seasonHint > 1` 的分季卡，直接视为第 1 季排除；同站源没有分季卡时保留为潜在单卡多季合集。已完整识别且无未展开分享的结果，只在已识别候选中存在匹配目标季的候选（显式季号或有效 `globalEpisode`）时放行。

## 画质与确定性候选比较器

画质是来源标签／真实媒体元数据的规范投影，不能凭标签证明实际 HDR 输出效果。未知画质保留其展示值，排序权重为 `0`。

| key | 显示 | 权重 | 识别 |
| --- | --- | --- | --- |
| `8k` | `8K` | `7` | `8k/4320p`，长边至少 7000 |
| `4k_hdr` | `4K·HDR` | `6` | 基础 4K 加 HDR／DV／Dolby Vision 证据 |
| `4k_fps` | `4K·60帧` | `5` | 基础 4K 加高帧率证据，HDR 优先 |
| `4k` | `4K` | `4` | `4k/2160p/uhd`，长边至少 3000 |
| `2k` | `2K` | `3` | `2k/1440p/qhd`，长边至少 2400 |
| `1080p` | `1080P` | `2` | `1080p/1080i/fhd`，长边至少 1800 |
| `720p` | `720P` | `1` | `720p/hd`，长边至少 1200；文件名推断使用 `720p` |

规范画质字段优先，其次文件名／去前缀展示名，再 `@` 元信息和目录画质。基础 `4k` 命中 `hdr:true`、`@HDR/@DV/@DOLBY`，或未显式 `hdr:false` 时文件名 HDR／DV／杜比视界／臻彩正则，升为 `4k_hdr`；否则 `fps >= 59`、`@60帧/@60FPS`，或 fps 未提供时的文件名 60 帧标记，升为 `4k_fps`。`@4K@HDR@60帧` 因 HDR 优先得到 `4k_hdr`。宽高按真实长边划基础档（>=7000 → 8K、>=3000 → 4K、>=2400 → 2K、>=1800 → 1080P、>=1200 → 720P），来源不提供的字段不猜造。定向网盘／画质切源是非致命操作：跨网盘或跨画质请求不将当前候选加入排除集合；若搜索以 `NO_MATCH` 结束，当前视频保持播放并恢复原播放意图，同时将失败结果作为选择错误返回。智能模式筛选菜单常驻服务器版 5 档画质（`4k_hdr`、`4k_fps`、`4k`、`1080p`、`720p`）与按用户顺序排列的 5 个网盘。

比较前先剔除不合资格、已排除、被屏蔽、旧来源、无效人工绑定、未展开分享，以及不匹配目标季集或当前筛选的候选。剩余候选按下列顺序决胜，前项有差异即结束：

1. 历史续播 `resumeCandidateId` 精确命中优先。
2. `action === 'default'` 时当前会话 `(sourceKey,detailId,lineId)` 亲和优先。
3. 当前盘族或画质约束命中优先；实际候选准入也要求命中约束。
4. 多季作品且目标季有效时，`seasonRank` 降序，即 `4 > 3 > 0`。
5. 筛选的对向维度粘性与主排序：指定 `pan` 时先保持当前画质，再按画质权重降序；指定 `quality` 时先保持当前盘族，当前无盘族则保持同一普通站来源／详情／线路，再按盘族顺位。
6. 按用户 `ruleOrder` 逐维比较，默认 `['quality','pan','keyword']`：画质比权重；盘族比默认 `['yidong','tianyi','quark','uc','baidu']` 或用户盘序，未知排末；关键词将 `[name,path,fileName,lineLabel]` 的字符串连接、小写后匹配，首个命中的非空偏好词下标为 `keywordRank`，无命中为关键词数量。
7. 严格匹配 `!degraded` 优先于连续集号 `degraded`。
8. 用户视频源顺序 `sourceOrder` 升序。
9. 站内目录原始 `episodeIndex` 升序。

`manual` 为作品持久来源绑定，不因绑定就跳过季集、屏蔽或来源有效性判断。`blocks` 按目标＋来源＋详情保存；有 `lineId` 为单线路屏蔽，`wholeItem` 为整条目屏蔽。`play.block` 在真实落盘成功后清除命中的会话亲和并更新候选资格；客户端停止被屏蔽输出，再请求换源，耗尽时保持停止。

## 猫源分享拦截与惰性网盘接管

```mermaid
sequenceDiagram
    participant Film as 影视会话
    participant Cat as 猫源脚本
    participant Bridge as 宿主协议桥
    participant Pan as 内置网盘
    Film->>Cat: detail（携带已启用的 panShares 作用域）
    Cat->>Bridge: 分享链接相关请求
    Bridge-->>Cat: 不发外网；提取 shareId + passCode，占位响应
    Cat-->>Film: 平台名-分享码线路及标准分享 URL
    Note over Film,Pan: 用户选择线路或智能选源需要时才展开
    Film->>Film: data.expand
    Film->>Pan: pan.list（5 分钟目录缓存）
    Pan-->>Film: 真实文件树与内部凭据
    Film->>Pan: pan.play（选中文件；必要时转存、刷新失效凭据）
    Pan-->>Film: 标准多候选播放包
```

占位拦截与详情返回后的分享标准化共同完成交接，不预先列盘。接管开启但端点不支持或分享身份无法确定时，返回 `PAN_INTERCEPTION_UNSUPPORTED`，不发送该网盘外网请求，也不让空详情或另一成功分享掩盖失败。未启用的盘保持脚本原始详情与 `cat play`。网盘凭据只由 data／账号 owner 消费，不进入公开目录或 snapshot。

## 单往返起播与本地流生命周期

| operation | 输入与结果 |
| --- | --- |
| `play.resolve` | 会话、`mode`、动作、准确目录身份或目标季集／筛选；失败回执可带 `failureStatus`（仅 401／403／410）以失效持久路由 → `{sessionId,occurrenceId,candidateId,mode,play,sourceInfo,resumePosition,snapshot}` |
| `play.progress` | 当前 `occurrenceId`、秒级位置（含第 0 秒）、时长与暂停态及可选 `ended:true` → snapshot，并更新真实观看历史／完播状态 |
| `play.block` | 当前 `occurrenceId`、可选 `wholeItem` → 持久屏蔽及 snapshot |
| `play.chapters` | 当前 `occurrenceId` 与真实章节 → 标准片头／片尾区间，不自动 seek |

详情页通过 `session.command` 的 `select.item` 预览选中目录项，不启动播放。智能季集（`ep:`、`smart:`）按季集或总集号匹配历史；指定文件（`cand:`、`raw:`）按候选、季集或文件匹配。命中未结束的记录才续播。后续 `play.resolve` 的 `play`／`prepare` 未显式指定模式或季集时沿用选中项，指定文件保持 `direct`，不回到智能匹配。

播放准备、缓冲和取址不改变 `DesiredPlaying` 暂停意图；播放器可在 `DesiredPlaying=false` 时继续准备与缓冲，但只有显式播放意图才允许输出。

详情预热使用 `play.resolve(prewarm:true, paused:true)`。`player.current.prewarm` 为真期间，换选、停止或释放只回收预热流，不保存历史或上报 `stopped`。以 `paused:false` 起播或收到真实进度后退出预热态。`player.history` 投影最近已保存的 `{candidateId,fileName,season,episode,globalEpisode,position,duration,ended}`，无记录时为 null；返回详情时直接使用最新记录，删除历史同步清空续播信息。

切换到不同目标季集（显式 `(season, episode)`、`next`/`previous` 或 `direct` 改变目标）时立即释放旧 `current` 并清空 `activePlayIntent`、`lastFailed`、`actionCurrent`、续播位置、播放位置与时长以及排除集合，目标集立即进入干净加载态；`retry`／`switch` 才把旧 `current` 记为 `lastFailed`。显式传入的 `globalEpisode` 原样透传。请求被取消时立即撤销当前解析令牌并复位瞬态解析阶段，阻断后续调度与迟到解析提交。

电影模式候选目录只纳入当前有效来源、非仅展示、未整条目或单线路屏蔽的候选，按 `(站点顺序升序, 画质权重降序, 线路顺序升序, 目录索引升序)` 排序；画质权重沿用 `8k > 4k_hdr > 4k_fps > 4k > 2k > 1080p > 720p > 未知`。同 `(画质, 站源)` 重复项追加 ` 2`、` 3` 序号，标题为 `{画质} - {站源}{序号}`（无画质时为 `{站源}{序号}`），副标题保留有效文件名，不使用作品标题占位。

`play` 保留单地址、多 URL、`[label,url,...]` 或地址对象数组，以及头、format、DRM 和可选 watchReport。共同请求头策略为 `header → headers` 大小写不敏感按序覆盖，校验 RFC 9110 名称和值并剥离传输层自管头。当前流清洗器的同名冲突差异见[运行器现状](../../runtime/film-playback.md#停止撤权与本地流)。公开 snapshot 不含播放 URL、头、Cookie、分享密码或 DRM 密钥。

`streamCleaner` 对 HLS 补全相对 URI、转发子清单／分片／密钥所需头；前 64 KiB 的探测窗口内，以连续三个 188 字节 TS 同步包定位伪装图片头后的真实起点，保持标准 TS、ID3 和 MP4 输入。受支持 ClearKey／CENC DASH 规整清单并解密分片；progressive CENC MP4 以 owner 为作用域单飞缓存一次完整读取并解密的内存明文，后续 GET／HEAD 与 Range 直接复用该缓存，撤销时中断在途读取并等待物理排空。不支持的加密结构明确失败，不转码。

本地回环路由绑定当次解析作用域，**不设空闲超时**。新选集／候选替换、`session.release`、来源或账号 invalidate、运行器关闭确定性撤销路由和密钥并排空在途流；客户端断开立即关闭对应流请求。上游请求自身的网络截止不构成路由空闲到期策略。普通带头直链不经运行器通用中转。

默认 `siteCleanKeywords` 不包含“短剧”。播放选择失败保留 `session.playback.error`，不将明确的 `NO_MATCH` 或 `NO_VIDEO_SOURCES` 改写为 `MEDIA_UNAVAILABLE`。`NO_MATCH` 表示候选查询未找到匹配项，`MEDIA_UNAVAILABLE` 表示已选媒体暂不可用，`NO_VIDEO_SOURCES` 表示没有可用视频源；三者不可互换。

## 首帧前后故障边界

| 时点与故障 | 行为 |
| --- | --- |
| 当前 occurrence 首帧前打开失败 | 先依次尝试单次 `play` 包内剩余地址；智能模式耗尽后调用 `play.resolve(mode:'smart',action:'switch',failedCandidateId,failureCode)`，精确排除失败资源并按真实媒体失败码选下一片源 |
| 首帧后用户主动 seek 失败或取消 | 保持当前 occurrence 和最后确认位置，单次报告真实错误，不自动重连或换线 |
| 首帧后非 seek 智能模式媒体故障 | 上报真实进度后携带 `failedCandidateId` 与真实媒体失败码执行 `switch`，按同集身份承接位置与暂停意图 |
| direct 模式媒体失败 | 保留准确目标与错误，显式重试重新获取该文件地址，显式换源才改变策略 |
| 本地播放器／渲染／设备故障 | 错误码属于本地播放失败（命令失败、渲染失败、设备丢失、音频失败、音频设备不可用、原生能力不可用、已释放、调度不可用、线程错误）时不触发 `smart` 换源，保留真实错误 |

地址准备后只有音频轨而无视频轨、非取消状态下尚未就绪，或首帧前正常 EOF 且未接收任何视频帧，均作为该地址的非取消媒体失败交给候选消费流程，继续尝试本次 `play` 包的剩余地址；智能模式按真实失败码排除该候选。只有实际 task／播放器等待撤销才映射为取消，不把无视频输出或 EOF 伪装成取消，也不对真实取消启动候选回退。

无可用视频源或从未匹配到可播候选时，快照与 RPC 一致报告 `NO_VIDEO_SOURCES`／`NO_MATCH`，客户端仅呈现无片源状态，不误报媒体不可用或重连恢复；已获得真实片源但打开、取流或解码失败时，`switch` 透传真实媒体失败码，快照与 RPC 对同一解析轮次按错误码双向去重，同一错误只发布一条通知，播放器呈现媒体不可用状态，不在画面内提供重连、重新加载或重新取址按钮。

运行器仅接受当前 occurrence 的 progress／block／chapters，过期返回 `STALE_SESSION`。`retry` 刷新当前／失败候选短效地址；新集清除旧集位置，同内容换源保留有效进度。浏览、刷新资料和迟到响应均不能改变正在播放的 occurrence。普通离页停止新调度、撤销旧 UI 发布；短请求自然完成，长连接即时关闭，撤权和关闭等待实际排空，见[设计理念](../design-philosophy.md#三层异步与资源生命周期)。

运行器接收初始猫源状态时将其作为已结算基线，不把首次状态通知误认为配置变更而使活跃播放会话失效。账号资料保存只使受影响来源缓存失效，不撤销无关播放流。对于当前已解析的同一播放候选，`play.resolve` 仅将 `paused` 从真切换为假时复用现有 occurrence 与候选，不回退解析阶段或重建流。同候选并发解析不重复发布相同失效轮次。上游播放包的 `header` 或 `headers` 若为 JSON 对象字符串，运行器先解析为对象再按请求头契约消费。


存在观看历史时，播放页首次目录投影立即按历史季集或来源／详情／线路／集身份高亮，不等待播放地址解析。短视频下一集预热只调用 `data.resolve` 填充其短效地址缓存，不改变当前播放、不创建流清洗路由且不写历史；`film.play.prefetch` 以非破坏方式维护当前集前后 `[-1, 0, +1]` 邻居环，不替换当前媒体或播放意图；停止或释放会话重置短视频状态。短视频仅允许剧集且存在来源时开启，首末集切换保持边界，不生成无效黑屏播放。

## 历史目录展示

历史记录按 `targetId` 绑定作品。TMDB 绑定存在时不展示站点副标签；无 TMDB 时仅展示 `sourceKey` 对应的实际视频站点名称，不展示网盘来源、线路或文件名。损坏历史必须以 `CORRUPT_STORAGE` 失败，不能静默跳过或伪装为空页。

### 历史页与设置页的读取边界

历史页只通过 `history.get` 分页，坏记录导致整页 `CORRUPT_STORAGE`，客户端保留上次成功集合与游标并呈现错误。`library.get` 仅承载人工匹配、屏蔽等设置资料；iOS 选片显式请求 `historyTargetLimit` 时只消费 `historyTargets` 的作品 ID 和片名，不依赖历史续播字段。历史删除以 `{removed:true}` 确认，屏蔽删除返回设置快照。

选源 Stage 3 对合资格站点独立并发，每站最多自动展开 3 页并受 15 秒逻辑预算约束；找到可播放候选即交付，不等待其他在途站点。候选按原顺序携带各自 `headers`；本地 HLS/CENC 路由不带上游请求头，直链与 `raw` 回退保留所属候选头。无后缀播放地址通过一次首包探测识别 HLS 或媒体流，`200` 与从 0 开始的 `206` 均复用当前响应。

### 播放路由与视频磁盘缓存

影视播放路由按来源、站点与账号 revision 持久记录于 `film_play_routes`，包含地址、请求头、格式、探测元数据及有效期；命中有效路由时可跳过重复取址，来源或账号失效会按作用域清理。明确的 HTTP(S) 直链不进入 Node 回环清洗器。双端视频字节缓存使用 `film_video_cache_*` 关系与 `<dataRoot>/resources-v1/film-video/` 目录，按块滑窗预读并以 LRU 淘汰；图片与视频容量设置分别由 `app_cache_settings.image_cache_limit_mb` 和 `film_video_cache_limit_mb` 管理。
