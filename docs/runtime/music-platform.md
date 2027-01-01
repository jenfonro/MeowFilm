# 共同音乐平台运行器 music.platform.v1

共同业务规则唯一来源为[平台请求与上下文](../common/music/platform-client-context.md)。本文件说明当前 Node 装配和公共 API。

## 装配与方法

`apps/runtime/modules/music-platform.mjs` 薄适配 `@meowfilm/music-platform` 的 `createMusicPlatform`。descriptor 为 `music-platform@0.1.0`／`music.platform.v1`，方法如下：

| 方法 | 当前输入及返回 |
| --- | --- |
| `music.platform.request` | `{platform,operation,params,candidate?}`；返回本次操作的规范结果 |
| `music.platform.session.update` | `{platform,session}`，session 为 null 或当前 `{scope,userId,cookie}`；等待实际失效工作结算后返回 `{published:true}` |
| `music.platform.cache.clear` | 可选 `{platform}`；仅清对应 API 结果缓存，不影响账号会话与进行中的登录流程，返回 `{cleared:true}` |
| `music.platform.describe` | 返回运行器能力与平台列表 |

以上返回沿现有 HTTP module envelope `{ok,contract,value}`；失败沿现有有限 code。`candidate` 仅允许显式白名单操作集合 `CANDIDATE_ALLOWED_OPERATIONS`（`account.verify`、`account.refresh`、`qr.create`、`qr.poll`、`qr.cancel`、`sms.send`、`sms.login`、`audio`、`audio.options`），用于候选账号认证交接及服务器模式共享 VIP 音源单请求隔离取链；任意非白名单操作（含 `vip.*`、搜索、目录、歌单、歌词及 `feedback.*`）携带 `candidate` 一律返回 `PERMISSION_DENIED`。session 材料不进入普通展示 DTO 或日志。operation 以 providers、accounts 和 mutations 的实际公开派发为准，不另建第二份配方表。

首页／频道等浏览操作由五平台 provider 直接输出[固定内容协议](../common/music/platform-client-context.md#固定内容协议)的规范 `sections` 与真实 `continuation`；`content.mjs` 为纯结果构造辅助（`browsePage`／`browseSection`／`browseCard`／`songCard`／`channelDescriptor`），非后置翻译垫片，且已移除无消费的 `browseCard.recommendationReason` 与 `previewSongs`。顶部入口是最终 `layout:"feature-rail"` 栏目，不额外返回 `entries` 或要求客户端拼固定列表。网易首页入口及 Cube 推荐组的 `requiresAccount/display/available` 取自当前已发布 session；显示声明不替代动作自身的账号准入。

网易每日推荐、心动与相似推荐（`similar`）入口要求已发布账号会话；无账号时 `requiresAccount:true`、`display:false`、`available:false`。网易风格日推保存（`operation:"dailyStyle.save"`）写入提交后仅按精准键前缀失效 `['daily', 'style']` 缓存，直接返回 `{status,errorCode}`（`status` 为 `confirmed`／`rejected`／`notSent`／`unknown`），不附带服务端强制回读；由调用方在确认后刷新风格日推列表。

`operation:"playlists", params:{ids:[...]}` 是客户端显式请求的网易集合摘要，内部按上游每批 100 个 ID 执行，返回规范 Collection 列表。首页／频道提取不主动调用该配方补图或标题。

FM 封面需求使用既有 `operation:"fm", params:{preview:true,...}`：网易频道／Cube 模块显式声明 `mode/subMode` 时统一产出模式漫游动作（仅缺显式模式时回退 `ruleId/tabTagId` 规则漫游），与首页漫游场景入口保持同一协议键；未登录场景漫游存在对应频道 `ruleId` 时走 `/api/tag/tab/fm/recommends` 取得真实曲风歌曲，已登录场景漫游走 `/api/v1/radio/get`。运行器不在首页／频道中触发它；客户端仅消费返回的 `cover`，按需与生命周期见[共同展示资源](../common/music/presentation-resources.md#缺少图片引用的按需读取)。规则 FM（`/api/tag/tab/fm/recommends`）与稀疏 radio/similar 返回仅含歌曲定位 ID 时，运行器统一按详情配方补齐歌曲资料，保留外层 `alg/source/sourceId`，未返回详情的无效 ID 不伪造为空歌曲。FM 首次进入与预览（无 `unplaySongIds`）按同一配置键共享 1 小时首批歌曲缓存（`3600000` ms）并以批次首曲封面作为 `cover`；首页、频道目录、频道页、榜单同样在当前会话作用域下缓存 1 小时（降级错误页不缓存）；FM 续播批次（带 `unplaySongIds`）绕过缓存实时获取随机歌曲。

`SCENE_RCMD` 接受具有官方 `ruleId` 映射的 32 个有效场景，或显式的 `ruleId/tabTagId` 规则选择；没有映射且未指定规则时返回 `INVALID_REQUEST`，不向上游发送无效场景请求。

`operation:"lyrics"` 保持 `{text,translation,romanization}`；QQ／咪咕附属轨失败时额外返回 `errors`，以 `translation`／`romanization` 为键、有限错误码为值。失败轨为空字符串，健康主轨及兄弟轨继续返回；没有任何可用轨的解析失败仍抛错。取消、超时、会话失效及资源超限不降级为轨道错误。原生可继续消费原三个字段，不能把 `errors` 中的附属失败解释成主轨失败。

## 官方音频错误分类

`music.platform.request` 的官方音频配方只在已消费上游证据后返回内容错误，不把缺少可选字段或网络失败推断为版权状态。以下分类是对外稳定 code，客户端按[共同智能播放契约](../common/music/smart-playback.md)将 `NO_COPYRIGHT` 视为当前平台内容不可用并继续其他官方平台、脚本或 discover；不得把该 code 当作账号鉴权失败或自动重试同一 URL。

- `NO_COPYRIGHT` 表示上游明确声明该曲目在当前平台无可用版权资源：网易行无 URL 且 `code` 为 `404`／`-105`，或 `freeTrialPrivilege.cannotListenReason === 1`；QQ 取链无 `purl` 且详情 `action.switch & 1` 未开启；酷狗无 URL 且命中 `20010`、`privilege` 含 `5` 或 `fail_process` 含 `12`／`15`。这些条件只在没有可用 URL 时消费，不能由普通 HTTP 错误或空响应替代。
- `TRIAL_ONLY` 表示存在资源但仅试听／付费权限受限：网易 `freeTrialInfo`、`code === -110`、`fee` 为 1／4 或付费标记；QQ `freeTrialInfo`、`trial`／`preview` 标记或详情 `pay_play === 1`；酷狗 `is_free_part`／`free_part` 非零，或无 URL 时 `fail_process` 含 `4`／`vip`／`svip`／`pkg`／`buy`／`pay` 或付费／权限值命中。该分类不等于无版权，客户端不应显示无版权文案。
- `MEDIA_UNAVAILABLE` 表示已消费响应但没有可播放媒体、非版权且非试听权限证据：缺失 URL／purl、QQ 非零 `result` 或 `ekey`、酷狗无 URL 时的非零付费／权限或其他 `fail_process`，以及网易未命中明确版权／试听条件的不可用行。上游传输、协议或认证故障继续使用各自的 `UPSTREAM_ERROR`、`AUTH_REQUIRED` 等 code，不降级为空内容。

错误只描述本次平台与请求音质的事实；原生播放 owner 负责去重提示、跨源回退及在全部候选耗尽时的用户文案，Node 不发布 UI 通知或自动跳播。

网易 `playlist` 先选择当前成员再消费详情；`tracks` 中只有定位字段、没有歌曲字段的成员引用不作为已取得的歌曲记录，仍按选中成员执行既有每批 100 个 ID 的详情读取。已包含歌曲字段的稀疏记录保持上游实际值，不因歌手、专辑、封面或时长等可选字段为空补读；详情未返回的成员不伪造为空歌曲。`memberIds`／`consumed` 保持真实成员顺序和重复 occurrence；`sourcePositions` 只对已关联成员给出位置，canonical 别名返回的未知关联仍为 null。`playlist.complete` 消费全集，不借分页清理省略完整成员。

两端 aggregate 按 `music, cat, source, pan, tmdb, douban, film, netease, music-platform, sync` 顺序装配十模块。音乐平台通过 netease 的 tokenProvider 能力获取 token；不创建第二个 SDK owner。

## 数据与生命周期

匿名协议状态保存在同一 App 数据根的 `music_anonymous_*` SQLite 类型表；原生凭据安全存储、永久歌曲仓库及图片字节不在此处。读取快照不预检未选平台：所选身份在实际消费前检查，缺失／损坏报 `CORRUPT_STORAGE`，不重新生成安装身份。普通扩展不阻断请求，写入只投影匿名协议字段；网易账号凭据不进入匿名 Cookie 表。CAS、未知提交回执后的重读与关闭排空保持原职责。包复用公共 `@meowfilm/runtime-bridge` 的传输、Cookie 与 JSON 能力，没有新增第三方 npm 运行依赖。

QQ 匿名 prepare 只保存实际请求使用的 q36 与保存时间，不要求或保存 q16；UID／SID、时效、保存确认和关闭排空保持原职责。

网易 VIP 页并发读取推荐与榜单，并等待两支全部结算后发布。任一分支的认证、权限、限流、验证或生命周期错误仍使请求失败；可隔离的内容读取错误以对应 section 的 `errorCode` 和空 `items` 返回，健康栏保持可用，两支均失败则报告错误，不发布成功空页。

API 缓存条目按只读值共享，调用方不得原地修改缓存返回值；HTTP 请求中的精确数字定位在音乐实际参数消费处转为字符串或协议整数，不对 rawJSON 使用 `structuredClone`。网易根业务状态仍要求数字整数；配方显式消费 `data` 状态层时检查该层，搜索等读取 `result` 的配方不检查未消费兄弟 `data.code`。已有根／嵌套字段选择的配方跟随实际使用层：仅使用根结果时忽略兄弟状态，使用嵌套字段或没有根结果时保留嵌套失败。真实认证、限流、业务拒绝及写入子回执继续按原错误分类返回，不能用空内容代替失败。

普通短读请求（目录、音频地址、歌词、高潮与资料查询）在调用方取消时仅脱离调用方等待并返回 `CANCELLED`；底层已发出的请求在自身超时内自然完成并可写入缓存。例外仅限带 `candidate` 的共享音源请求（`candidate !== undefined && (operation === 'audio' || operation === 'audio.options')`），调用方 `signal` 中止时会立即中止该单请求底层 `controller` 以支持共享池撤销/断开时的即时排空，不改变普通读与本人会话策略。未发出的写操作、二维码取消或替换、`session.update` 与模块 `close()` 会中止底层工作并等待物理排空；`cache.clear` 仅清理内存 API 结果缓存并放弃对应在途缓存写入，不中止账号登录或会话状态。`session.update` 等待应退休工作物理结算；`close()` 停止新准入并取消所有实际 transport，包括已向上游派发的写请求。派发不等于确认成功，这类中断保留 `unknown` 结果，不谎报回滚；模块关闭等待实际 I/O 结束，不等待远端 ACK。原生设置未知提示见[设置回执](../common/music/settings-receipts.md)。

## 打包与许可

公共打包器从实际静态导入和根 workspace lock 解析 `@meowfilm/music-platform`，复制 `src` 和薄模块；两端 wrapper 仅加入自己的启动文件。中央音乐许可和原始 notices 随公共载荷保存，实际文件及哈希进入 manifest。来源路径见 `LICENSES/NOTICE.md` 和[许可说明](../licenses.md)。

普通 HTTP 响应、歌词解压、歌单同步和播放反馈上传不设人为字节配额；API 缓存采用 LRU（128 项 / 4 MiB 估算上限），键由平台、当前账号 scope（缺失时取 Cookie，再缺失时为 `anonymous`）与操作参数组成，支持按单键前缀精确失效（`invalidateCacheKey`）与单次请求 `refresh` 覆盖；单曲详情与音质资源探测（网易 `song-resources`、酷狗 `song`、QQ `track-detail`）在当前会话作用域下缓存 1 小时；`session.update` 按 scope、userId、Cookie 判断会话是否变化，变化时失效对应平台缓存。网易 NCBL 播放日志按 Zstandard 128 KiB raw block 和 NCBL 32 KiB frame 分块，保留 UInt16/UInt32 字段的真实可表达范围，不按单条或总日志字节门槛截断业务内容。


## 同步与诊断边界

酷狗 `personalPlaylists` 将本人系统「我喜欢」识别为 `favorites`，将默认收藏作为可写 `playlist`，以 `systemDefault` 标识并统一显示「酷狗默认收藏」。目录、完整读取与同步目标保留该标识和名称。`sync.write` 对系统默认歌单的删除先完整读取成员，分批清空歌曲并失效缓存，不删除歌单本体；网络退订是独立的关系操作。QQ `create` 确认后除 `createdId`／`createdName` 外在可用时一并返回 `createdDirId`；QQ 增删歌单曲目按批次查询曲目信息；酷狗加歌在提示已含有效 `name`／`albumId`／`albumAudioId` 时直接组装请求体，缺字段时再查单曲与混音配方补全最新值。

网易云、QQ 音乐、酷狗的 `personalPlaylists` 与 `playlist.complete` 按真实分页进度、上游续页信号与可信总量判断完整性。仍有后续却无进展、满页终止与可信总量矛盾等截断不能视为完成；短末页不单凭估计总量拒绝。`sync.read` 对目录标记截断、仍有后续却无 continuation、完整集合未完成或仍有后续的结果报 `INCOMPLETE_PAGE`，不把不完整集合交付为删除依据。

Debug 日志对 credential、Cookie、token 与认证头进行脱敏，不记录可恢复秘密。`sync.read` 受明确请求期限约束并按账号／平台限定并发，超时以 `TIMEOUT` 结束，不重放读取。`songs[hash]` 与同步成员按同一 hash occurrence 顺序对齐，重复 hash 保持重复位置，不按对象键顺序重排。限流响应的 `retryAfterSeconds` 仅表示上游给出的等待秒数；调用方决定后续动作，运行器不自动重试。

同步分批读取、网易详情分块与搜索发现并发读取均等待同批已发请求全部结束，再按输入顺序报告首个失败。单个请求失败不代表整批完成；换号和关闭仍须等待其余请求物理排空。
