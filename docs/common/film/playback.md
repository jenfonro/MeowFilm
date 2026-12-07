# 影视播放架构与会话协议

Node 影视 owner 持有作品会话、来源解析、智能匹配、错误片源屏蔽、播放位置、历史与章节识别。Windows 与 iOS 客户端通过统一的 `film.playback.v1` 会话协议消费业务状态与解析结果；实际音视频解复用解码、视图合成与音频输出准入由各端原生播放器持有。

## 架构分层与边界原则

1. **前置流规整与播放内核职责分离**：影视播放以「前置规整播放输入、原生内核消费标准流」为基本边界。播放内核专注于标准音视频流解复用解码，以及携带 `Cookie`、`Origin`、`Referer`、`User-Agent` 等 HTTP 请求头的原生直连请求；非标准流清单与受支持的加密流由运行器前置转化为标准流后再交由内核消费，不在播放内核层堆叠面向特定站源的非标封装适配。本地运行器与原生客户端同机运行，普通带请求头直链直接交内核连接上游，不设通用字节中转代理。
2. **以标准播放器能力（`libmpv`）为流清洗基准，运行器平台无关**：运行器统一按标准播放器（以 `libmpv` 原生能力为基准）支持与不支持的输入范围划分「直连透传」与「本地流清洗／解密」边界。运行器内部不感知客户端平台（Windows／iOS），也不区分客户端具体采用的播放内核，输出结构完全一致。存在跨内核能力差异的场景通过 `play` 包的多候选地址表达（同时保留清洗后的本地流地址与带 `headers` 的原始地址），由客户端按候选顺序与自身内核支持范围选用。
3. **底层标准猫源协议与上层客户端业务协议解耦**：
   - **底层源能力层（`home`／`category`／`search`／`detail`／`play`）**：统一使用标准猫源协议。普通采集站、第三方脚本以及未开启宿主五盘接管的网盘脚本原生直通其 `vod_play_from`／`vod_play_url` 与 `play({flag,id})` 调用，不做五盘假设或结构改写；内置五大网盘（`baidu`、`quark`、`uc`、`tianyi`、`yidong`）及开启宿主五盘接管时的分享展开与多候选 `play` 返回值同样采用同一标准猫源结构，与普通站源保持一致的底层契约。
   - **客户端 ↔ 运行器业务协议层（`film.playback.v1`）**：原生客户端不编译或执行正则匹配规则；搜索聚合、详情选集、无元数据智能列表与多阶段智能选源属于客户端与运行器之间的业务会话协议，与底层源能力协议正交解耦。
4. **统一作品会话与单次 `play.resolve` 取址**：智能播放（`mode:'smart'`）按作品身份、目标季／集及网盘、画质筛选条件由运行器自动匹配候选；指定播放（`mode:'direct'`）传入明确的来源、线路与目录条目身份，仅跳过智能匹配阶段。运行器在统一作品会话内维护已加载站源、目录、选中上下文与失败排除集合，完成候选定位并调用底层 `play` 后，在同一次 `play.resolve` 中直接返回标准 `play` 数据包与命中的片源元信息；会话协议仅标识业务 `occurrenceId` 与 `candidateId`，不持有客户端原生解码器或媒体资源的生命周期租约。
5. **宿主原生视图树内嵌合成**：视频输出表面直接内嵌于各端宿主原生视图合成树中，与页面布局及覆盖控制层同树合成，不拆分为外部独立播放窗口；解码器生命周期、首帧渲染准入、播放控制与错误态呈现由客户端原生媒体 owner 管理，各端具体内核与界面实现见对应平台文档。

## 播放地址、请求头与前置流清洗

底层来源统一提供标准猫源的 `detail`／`play({flag,id})` 结构。影视业务在运行器内将作品、来源、线路和剧集映射为候选，调用对应脚本的 `play`，或按已启用的内置五盘接管调用 `pan.play`。客户端不持有脚本执行权限，也不自行拼装底层取址参数。

`play.resolve` 返回的 `play` 包保留单地址或多候选 `url`，以及 `header`／`headers`、`format`、`drm` 和可选 `watchReport` 字段。多候选地址支持 URL 数组、`[label,url,...]` 交替数组、单地址对象或带 `name`／`label` 与 `url` 的对象数组；客户端按原顺序依次尝试其内核支持的候选地址。HTTP(S) 请求头按 `header`（基础）→ `headers`（高优先级覆盖）顺序归一化合并，允许同名或大小写重复键按确定性顺序覆盖，严格校验 RFC 9110 头名语法与拒绝控制字符并剥离传输层自管头后交由原生内核发送。公开会话 snapshot 不包含播放地址、请求头、Cookie、分享口令或 DRM 密钥。

超出标准播放器直连范围的媒体输入由运行器 `streamCleaner` 前置转化为短期本地标准流入口：
- **非标 HLS（`m3u8`）清洗**：补全相对 URI，将上游请求头注入子清单、媒体分片与密钥请求，并在识别到有效传输流同步包边界时剥除伪装为 PNG、BMP、GIF 或 JPEG 的前置图片头。
- **ClearKey／CENC 解密**：ClearKey CENC DASH 按分片解密并移除加密描述后输出明文流；progressive CENC MP4 读取完整媒体并完成解密与 box 规整后，提供支持 `Range` 的本地明文响应。
- **直连与错误边界**：标准播放器可直接消费的流地址原样返回，不做通用直链代理；不支持的封装或非 ClearKey DRM 按实际错误码向上传播。

本地清洗路由由 `streamCleaner` 按所属作用域持有，随会话失效、来源或账号代次变更、空闲超时或运行器关闭自动撤销并等待在途流请求排空。短期本地 URL 仅作为当次内核媒体输入，不构成跨会话持久身份。

## 会话与媒体解析协议

`session.open` 创建或复用作品级业务会话并返回初始展示 snapshot，输入与返回结构不区分客户端平台。

`restoreOnly:true` 只恢复业务会话与展示，不触发自动取址；请求不携带旧 `browsing` 快照，来源与目录按当前事实重新计算。播放取址与会话反馈通过下表操作完成。资料浏览统一使用 `browse.source`，具体恢复语义见[读取恢复](../../runtime/film-playback.md#读取恢复)。

| operation | 输入 | 结果 |
| --- | --- | --- |
| `play.resolve` | `{sessionId,mode:'smart'\|'direct',action?,sourceKey?,detailId?,lineId?,playFlag?,playId?,itemId?,direct?,season?,episode?,failedCandidateId?,pan?,quality?,paused?}` | `{sessionId,occurrenceId,candidateId,mode,play,sourceInfo,resumePosition,snapshot}` |
| `play.progress` | `{sessionId,occurrenceId,position,duration,paused}` | 最新 snapshot |
| `play.block` | `{sessionId,occurrenceId,wholeItem?}` | `{blocked:true,snapshot}` |
| `play.chapters` | `{sessionId,occurrenceId,chapters:[{title,start,end}]}` | `{segments:[{kind:'intro'\|'outro',start,end}]}` |
| `session.release` | `{sessionId,keepMedia?}` | `{released:true}` 或 `{retained:true}`；仅管理业务会话保留与释放 |

智能播放由运行器综合当前作品、季度／集、来源资格、排序规则、观看历史与会话内已排除项选定候选，并在当次调用内完成底层取址。指定播放按显式传入的来源详情、线路、猫源 `playFlag`／`playId` 或目录项描述直接取址，不进入跨站智能匹配；目标线路与条目须在当前来源详情中真实存在。

每次 `play.resolve` 生成唯一 `occurrenceId` 标识当次业务播放实例，并返回对应 `candidateId`。智能模式下若当前播放包内的全部候选地址在首帧提交前均打开失败，客户端携带 `failedCandidateId` 发起下一次智能 `play.resolve`，由运行器排除失败候选后继续选源；一旦当前候选已完成首帧提交进入播放，用户流式 Seek 取消或失败（含触发上游 HTTP 错误或断流）时一律锁定保持在已确认正常位置并如实单次报错，即使在 `smart` 模式下也不触发跨源换源或自动重试；指定模式下播放失败保留当前目标与错误状态，仅在显式重试或换源时重新解析。重试与同集换源刷新短效播放地址并承接有效进度与暂停意图；网盘族与画质筛选通过新一次 `play.resolve` 完成。

`session.command` 承载来源／线路／季度浏览、目录加载、规则与显式 `stop` 等会话级展示控制。SSE 事件流持续发布最新完整业务 snapshot；客户端原生内核的缓冲、解码与渲染状态由客户端按当前 `occurrenceId` 独立维护。

## Snapshot 事实源与反馈语义

`snapshot.player` 提供当前播放模式、`current` 实例（含 `occurrenceId`、`candidateId`、进度、时长、暂停态、来源与剧集标签）、重试／换源／屏蔽可用性、可选网盘与画质集合及播放偏好。容器章节由原生内核读取后经 `play.chapters` 按 `occurrenceId` 交运行器匹配标准片头／片尾标签，返回有效时间区间供客户端按需跳转。

搜索和播放事件均以单一 `sequence` 表示快照顺序；搜索卡片通过 `selectionId` 交接准确选择，规则快照的 `rulesRevision` 与存储 CAS revision 各自独立。仅有豆瓣资料、无 TMDB 时默认浏览首个视频源，不提供智能列表；完全无元数据时的智能列表范围见[搜索交接](search.md#搜索到播放详情的交接)。影视与网盘共用 `@meowfilm/film-rules/quality` 的画质归一化，`2k` 显示为 `2K`，位于 `4k` 与 `1080p` 之间，识别 `2k`／`1440p`／`qhd` 及相应真实分辨率。

原生规则行只持久保存非空 `pattern` 与原始字段；运行器加载和预览时统一解析正则字面量、归一化文本并跳过空白行，执行契约见[运行器规则](../../runtime/film-playback.md#规则与搜索)。离页或切换仅停止新请求及旧 UI 发布，已在途短请求与图片自然完成并按所属缓存保存；SSE 和媒体流立即关闭，账号／来源失效及运行器关闭按所有者边界排空。

`play.progress` 与 `play.block` 仅接受当前会话活跃的 `occurrenceId`，过期实例返回 `STALE_SESSION`。客户端按实际内核播放进度与暂停变化上报秒级位置，由运行器更新观看历史。`play.block` 持久记录当前片源的线路或条目级屏蔽并返回更新后的 snapshot；客户端先停止已屏蔽片源的原生输出，再发起后续换源请求。
