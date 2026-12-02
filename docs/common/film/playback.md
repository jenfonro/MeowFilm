# 电影播放

Node 影视 owner 持有作品会话、来源解析、智能匹配、错误源屏蔽、播放位置、历史与章节识别。Windows 和 iOS 客户端通过共同的 `film.playback.v1` 会话投影消费这一事实；实际视频输出与音频 owner 仍由各端原生播放器持有。此文档说明输入与协议边界，不代表媒体内核、完整构建或真流播放已经验收。

## 播放地址与请求头

底层来源遵循 CatPawRunner Cat 站点的 `detail`／`play({flag,id})` 结构。影视业务在 Node 中将作品、来源、线路和集映射为候选，调用普通脚本的 `play`，或按已启用的内置网盘接管调用 `pan.play`。客户端不获取脚本执行权限，也不猜取址身份。

成功取址返回的 `play` 包保留完整的单地址或多候选 `url`，以及 `header`／`headers`、`format`、`drm` 和可选 `watchReport` 等实际字段。多地址可为 URL 列表、`[label,url,...]` 对，或带有 `name` 与 `url` 的对象列表；客户端按原顺序逐个尝试其内核支持的地址。HTTP(S) 请求头随对应原生媒体请求使用，不经普通媒体代理重写。公开 snapshot 不含地址、请求头、Cookie、分享口令或 DRM key。

未符合标准播放器输入的 HLS 清单由运行器 `createStreamCleaner` 补全相对引用并生成短期本地流入口；清洗请求会将上游所需请求头传递到子清单、分片与密钥。伪装成 PNG、BMP、GIF 或 JPEG 的传输流头会在识别到真实媒体边界时剥除。ClearKey CENC DASH 由运行器逐段解密；progressive CENC MP4 目前先完整读取文件、解密后再提供支持 `Range` 的本地响应，不属于增量或按 Range 读取的流式解密。未实现通用带头直链代理；标准内核可直接消费的媒体地址继续原样返回。清洗不支持的格式或加密组合按实际失败传播，不伪装为成功。

运行器代理资源由 `streamCleaner` owner 持有，按会话失效、来源／账号代次变更、空闲回收或运行器关闭撤销。短期本地 URL 是媒体输入地址，不是新的业务授权身份。

## 会话与媒体解析协议

`session.open` 创建作品级业务会话并返回展示 snapshot。它不按 Windows／iOS 分流；平台自动准备偏好由客户端本地读取。正式播放及地址重新解析通过：

| operation | 输入 | 结果 |
| --- | --- | --- |
| `play.resolve` | `{sessionId,mode:'smart'\|'direct',action?,sourceKey?,detailId?,lineId?,playFlag?,playId?,itemId?,direct?,season?,episode?,failedCandidateId?,pan?,quality?,paused?}` | `{sessionId,occurrenceId,candidateId,mode,play,sourceInfo,resumePosition,snapshot}` |
| `play.progress` | `{sessionId,occurrenceId,position,duration,paused}` | 最新 snapshot |
| `play.block` | `{sessionId,occurrenceId,wholeItem?}` | `{blocked:true,snapshot}` |
| `play.chapters` | `{sessionId,occurrenceId,chapters:[{title,start,end}]}` | `{segments:[{kind:'intro'\|'outro',start,end}]}` |
| `session.release` | `{sessionId,keepMedia?}` | `{released:true}` 或 `{retained:true}`；只释放或保留业务会话，不管理原生媒体输入 |

智能播放让运行器根据当前作品、季度／集、来源资格、规则、历史及已排除项选择一个候选，并在该次 resolve 中调用底层 `play`。直接播放以明确的来源详情、线路、Cat `playFlag`／`playId` 或目录项 `direct` 描述解析，不进入全站匹配。直接播放的线路／文件必须在当前来源及详情中真实存在；未被识别规则提升为候选的目录项也可由精确详情描述构造播放候选。

每次 `play.resolve` 返回一次已解析结果；协议不创建会话级媒体 attempt、媒体资源 lease 或 `resourceId`，也没有 `session.media.release`。`occurrenceId` 标识本次真实媒体输入，`candidateId` 标识运行器候选；客户端播放内核可使用自己的内部标识管理资源，但不得替代运行器 ID。智能模式的媒体失败由客户端以 `failedCandidateId` 发起新的智能 `play.resolve`，运行器排除此候选并重新解析地址；直接指定文件的失败保留真实错误与重试资格，只有显式换源才改变选择范围。`retry`／失败续选刷新短效地址，同时保留有效的播放位置和暂停状态；换源、网盘与画质筛选在新 resolve 中完成。

Windows 与 iOS 的同一业务流程均使用 `play.resolve`、`play.progress`、`play.block` 和 `play.chapters`。`session.command` 保留浏览、规则与显式 `stop` 等会话级动作，不管理原生媒体输入。SSE snapshot 始终发布当前完整业务状态，异步媒体输出状态由客户端按自己的 occurrence owner 管理。

## snapshot 事实源

`snapshot.player` 提供 `mode`、`current`、重试／换源／屏蔽能力、可选网盘和画质、当前线路标签及播放偏好。`current` 的媒体身份使用 `occurrenceId` 与 `candidateId`，另含进度、时长、暂停、来源和集标题。章节元数据由原生内核读取后，通过 `play.chapters` 按 occurrence 交给 Node 识别；识别结果只返回完整章节标签匹配到的片头／片尾区间，不猜区间、不自动 seek。

`play.progress` 只接受当前会话的 occurrence。播放位置以秒提交，位置更新及暂停变化由客户端 owner 按实际媒体状态上报；Node 以收到的播放进度更新历史。`play.block` 以 occurrence 捕获当前源，再将相应来源／线路或整条详情加入持久屏蔽，并返回 `{blocked:true,snapshot}`。

调试日志仍遵循[Debug 模式](../debug-mode.md)定义的本机明文记录规则；调试目录与 `$blob` 只限本机排查，不应提交或外部共享。生产业务 snapshot 本身不包含播放 URL 或秘密请求材料。

## 验证边界

清单清洗、ClearKey 解密、地址请求头传递、运行器 resolve、客户端内核逐地址回退、真实影音输出与 UI 分别需要相应的构建和 `--debug` 真流证据。契约文档、JS 静态校验或内核构建均不能代替真实播放验收。
