# Windows 音源、播放交接与恢复

共同身份、音质策略与输出不变量见[歌曲资料与智能播放](../common/music/smart-playback.md)，顺序缓存见[播放会话](../common/music/playback-sessions.md#顺序播放缓存)。本页记录 Windows 当前选源时序、脚本接线、资源缓存及恢复；底层解码与 WASAPI 见[音乐核心](music-audio-core.md)。

## 官方录音与 LX 脚本

`MusicSourceResolver` 创建当前歌曲意图的 `MusicSourceSession`，自动播放、手动换档、来源列表、加载更多及故障接力共用尝试记录。`MusicOfficialAudioClient` 使用网易／QQ／酷狗官方配方；网易（`wy`）的 `128k`、QQ（`tx`）与酷狗（`kg`）支持官方游客取链，匿名租约按所属平台核对账号状态与授权范围，不代表登录账号。五平台目录录音也可交给声明该平台能力的 LX。官方源关闭只限制对应官方音频，不关闭该平台的搜索、账号、歌词或脚本录音。

`MusicScriptOwner` 借用 App 唯一 runtime，薄适配[公共 music.script.v3](../runtime/music-script-runtime.md)。本地文件由 Windows 选取只读快照，`ImportSourceAsync` 按 installationId／sourceRevision 完整 raw PUT，再执行 add／update；网络下载、源码、current／previous、检测、声明及 guest KV 都归公共模块。启动和列表不执行脚本，首次实际调用才惰性加载。启停／更新／删除成功后才发布 `SourcesChanged`，管理列表选择不保存全局播放来源。

`music.online.resolve` 只对明确 installation、platform、recording、quality 取链，音频字节不经过脚本控制协议；`music.online.lyrics` 使用 lyric invoke。脚本适配不设原生 25 秒硬超时。普通取链及匹配短请求在切歌、切源或已获结果后自然结算，停止后续派发；停用、撤权及模块关闭按所属执行边界排空。源管理与安装协议见[运行器契约](../runtime/music-script-runtime.md)。

## 当前匹配与候选构建

`MusicSourceResolver.CreateAsync` 读取当前歌曲、音质策略、官方启用、排除及脚本声明，构造当前播放档位与来源浏览档位的候选投影。起播、冷启动静音匹配、质量菜单和来源列表共用当前歌曲的单一 `MusicSourceSession`；会话先耗尽当前播放档缓存与已知录音候选，才单飞调用缺失平台的 `MusicSongMatcher.MatchAsync(contentFailed: false)`。加载更多仅在同一会话中按 `SourceTiers` 触发真实浏览匹配（`contentFailed: true`），不创建第二个可接管播放的会话；补搜后立即在对应档位探测新候选。

`MusicSongMatcher` 接收搜索、目录及曲库已有观察，状态保存在可重建的 `music.source-discovery.v1` 缓存中，仅含逐歌曲／平台查询、范围、时间及 matched／notFound／failed，不保存歌曲副本或用户排除。相同条件精确 notFound 在 24 小时内复用，failed 不是查空；七天只是内容失败后可重查的新鲜度，不删除正确映射。`MatchingObserved` 采用实际查询范围和原检查时间，不把宽泛搜索某页缺席视为精确查空。

实际歌曲及录音归 `MusicSongService`，其临时采用与永久晋升边界见[音乐总览](music.md#曲库歌单与歌曲持久化)。`music.official.candidates` 只投影映射及授权、不搜索；`music.songs.complete` 通过共享 matcher 补映射，脚本不各自重复搜索。补全不替换队列 occurrence，歌词、封面和反馈使用接受的歌曲／录音快照。

## 音质策略与来源会话

`MusicPreferencesService` 保存唯一 `MusicQualityPolicyRecord`，默认请求 `flac`。`MusicQualityPolicy` 的七类别为 `master → spatial → enhanced → hires → lossless → high → standard`；请求与类别映射见[共同策略](../common/music/smart-playback.md#自动与手动选择)。`qualityOrder/qualityEnabled` 与空间子类的 `spatialOrder/spatialEnabled` 分别保存，空启用集合不静默恢复默认。

自动 `Tiers` 从首选类别起沿已保存顺序遍历启用类别，`high` 含 `320k/192k`；当前类别穷尽后才降级。手动换档的 `Exact` 仅构造一个类别或空间子类，不能降级。来源浏览使用独立 `SourceTiers`，按高音质、无损、Hi-Res、母带、标准、空间、增强探索，包含 192k 与母带，不受自动默认档位裁剪。指定结果固定 provider、平台、录音、请求档及已知实测档，续链不能暗换。

每档先插入已有脚本完整文件候选组，再由 `MusicSourceSession` 对该档其余候选最多三路并发取链；官方候选在取链路径读取账号或游客范围 URL 缓存，选定结果后由播放协调器尝试打开对应完整文件。低档结果不能跳过未耗尽的高档候选。候选统一使用真实音源身份键 `(Provider, Platform, SourceKey, Quality)`，缓存与在线候选同键；`MusicSourceSession` 的取链任务与拒绝记录按 `(Key, Cached)` 分键，仅当该键已有解析结果或属跳过集合时才跳过同键在线候选，坏缓存失败后仍回退到同键在线候选；来源会话退休后立即停止新探测并释放活动渐进流；已派发的短请求仍自然完成，候选探测、补充发现与流工作全部真实排空后即释放退休持有，不把 `DisposeAsync` 当作排空完成。音源选择不展示「本地缓存」／「· 缓存」伪音源，也不产生缓存行与在线行重复。官方取链由真实账号、接口匿名能力及上游资源决定，不使用本地会员展示缓存拦截。网易与酷狗配方先识别试听、付费权限及无可用音频，再校验非权限类协议故障；缺省响应时长采用录音或歌曲的有效时长。脚本候选取启用安装、musicUrl／quality 声明与歌曲录音能力交集，关闭官方不阻断同平台脚本。

候选耗尽按已记录错误确定性归并：任一试听或会员／播放权限限制归为 `TRIAL_ONLY`；全部要求登录归为 `AUTH_REQUIRED`；全部要求验证码验证归为 `VERIFICATION_REQUIRED`；全部为网络失败或超时则优先 `TIMEOUT`，否则为 `NETWORK_ERROR`；全部为上游故障归为 `UPSTREAM_ERROR`；其余归为 `PLAYBACK_UNAVAILABLE`。目录与播放错误文案由同一 `MusicErrors` 映射提供。

`MusicSourceResolver` 维护官方平台短限流冷却（60 秒）：官方候选命中 `RATE_LIMITED` 时记录冷却，后续候选构建跳过该平台的官方候选，优先尝试其余官方平台与脚本；只有全部官方候选均处于冷却时才在脚本之后作为兜底尝试，脚本候选不受官方平台冷却影响。`MusicSourceSession` 遇单平台限流继续尝试下一候选，不因此中断当前播放；候选耗尽且全部失败均为限流时归并为 `RATE_LIMITED`，存在其他真实失败时按其余失败码归并，不被限流掩盖。

「音源选择」弹窗从音质菜单「查看更多」打开，采用响应式宽度范围与最大高度约束：顶部为「当前播放」摘要卡（音质徽标、音质名称与来源描述），下方为候选列表（紧凑音质徽标、音质名称与来源描述、激活态强调标识与右键排除）。来源列表只投影当前会话已解析及已升级实测回执的候选，按 `SourceTiers` 的浏览顺序和既有可见分组／去重语义增量更新，不暴露内部录音键。列表底部以单行居中占位呈现初始加载转圈／「加载更多」／「暂无更多」；滚动到底部或点击「加载更多」时在同一来源会话内按 SourceTiers 连续跨档探索（跳过已尝试候选与空档），直到本轮产生至少一条新的可见候选或全部档位耗尽，实时增量回显新候选并在按钮内嵌转圈，全部档位耗尽后显示「暂无更多」；关闭面板时取消浏览继续派发（已准入短请求自然结算）并复位选项与加载态而不退休当前会话，切歌时退休会话。当前 `MusicSourceCache` 的 URL 与历史指针上限均为 30 天；明确到期的 URL 提前十秒停止复用，无显式到期的 URL 使用该缓存上限。脚本返回请求头时不写 URL 缓存。

取链阶段由 `NativeAudioHeaderProbe` 对非网易已确认 URL（`tx`／`kg` 官方源与全部 LX 脚本源，含历史未验证缓存）做轻量 HTTP Range 音频头探测：5 秒总超时，读取最多两段 128 KiB 切片（必要时按 `NextOffset` 补读一次），纯托管解析 ID3v2／FLAC STREAMINFO／MP3（Xing／Info／VBRI 与多帧 CBR／VBR）／WAV／MP4／M4A／OGG／ADTS；跳过 `.m3u`／`.m3u8` 等未探测流。死链（4xx／5xx／HTML）直接报错并失效对应缓存；非估算时长与歌曲基准偏差超过 10 秒报 `RECORDING_MISMATCH`；测得参数经 `MusicAudioQualityClassifier.ApplyMeasured(..., "header_probe")` 回填 `ActualQuality`／`QualityVerified`／`Size` 并写回 `windows_music_playback_sources`。网易官方回执已确认的档位不重复探测。

实时起播、交接提交与本地完整文件封口校验时，从 `AudioDecoder` 解码流提取真实编码、无损属性、采样率、位深、声道数与码率（流头缺失码率时结合已知总字节数与有效时长补算），由 `MusicAudioQualityClassifier` 按物理音频参数判定并回填已确认实测音质与 `windows_music_audio_files` 证据列，并在确认来源时回填同签名 URL 缓存；官方接口已确认的平台专属档位直接保留。无法测得有效编码与码率时保持未确认并显示「音质未知」，绝不以请求档位冒充实测音质，也不展示「实际音质未确认」一类请求档位占位文案；播放器音质文案、徽标与音质菜单勾选均消费同一份已确认实测音质。

`MusicExclusionService` 在永久库 `music_source_exclusions` 保存来源通道及精确录音两层用户决定，并保护唯一主录音。解析会话构建时读取排除快照，并在会话内维护已排除录音与音源过滤，防止后续探测或恢复再次选中；设置恢复不自动播放。音源选择弹窗对满足唯一主录音保护的候选提供逐行排除错版录音，保存排除并从当前会话移除后，若被排除项正为当前在播录音则自动恢复切换至替代源。当前播放器报告错源或错版时，先保存排除，再在活动会话拒绝当前候选、释放渐进文件并调用手动恢复；这些入口未在最终交接重读排除。共同契约的先止声及最终排除复核要求与这一接线存在差异。

## 顺序文件缓存与输入租约

`MusicAudioFileCache.PreparedFile` 由一个 HTTP producer 从起点顺序写 `.part`，并以有序合并区间记录已写范围；`INativeMediaReadLease` 将同一文件交给 `NativeAudioPlayback`。`GrowingStream` 从已覆盖区间读取；seek 至未覆盖且领先顺序前沿超过 256 KiB 的位置时，若远端响应声明字节区间能力（`Accept-Ranges: bytes` 或带总长度的 `206`），按目标偏移发起独立 HTTP Range 读取，以精确偏移写入 `.part`、合并区间并立即唤醒等待中的读取。按需 Range 返回非 `206`、区间不符、失败或连接中断时只关闭区间读取能力并静默等待主顺序下载，不终止主顺序流或记为播放失败；新的目标位置取代先前的按需读取。未知长度先接收到 EOF 才提供真实长度；完整缓存要求合并区间恰为单一 `[0, 总长度)`，不采用文件系统长度或累计写入字节数；`PlaybackCacheFraction` 按从 0 起的真实连续前缀与最终提交事实发布。提交 `.audio` 前、或取消／释放／删除 `.part` 前，先取消并等待排空在途按需读取并释放写句柄。

暂停保留 producer；切歌、切源立即关闭并删除未完成 `.part`，关闭等待实际排空。只有真实 EOF、源结构／长度／哈希与静默完整解码通过后才发布完整文件。完整缓存由官方和已实际播放脚本音频共用 256 MiB 容量与 30 天未使用淘汰，不是下载任务。脚本文件保存原安装身份、名称、平台、录音及请求／实测音质，不保存 URL 或请求头；安装停用、删除及更新不撤销有效历史文件，但重新取链仍要求当前来源可执行。

官方完整文件保留账号 scope 与启用边界，不以会员展示期限另建离线许可，也不命中后联网再授权。持久错源和录音不匹配不能借文件绕过。文件损坏仅淘汰该副本，沿当前意图回源；缓存索引不可读按未命中处理，不掩盖真实业务存储或授权错误。活动读取租约保护已打开字节不被淘汰；清理缓存（含官方音频清理）只取消并排空投机预加载传输，对当前正在播放的非投机渐进缓存传输标记脱离并移出活跃索引，阻止其后续落盘发布，同时保持向在播解码器供流并在读租约关闭后回收临时文件。音乐清缓存覆盖音频、在线歌词等资源，保留全局图片，见[展示归属](../common/music/presentation-resources.md)。

## 播放中断隔离边界

音乐播放输出仅在用户主动播放／队列替换、视频播放抢占以及应用退出／数据重置时停止。视频抢占调用的 `StopAsync` 封送回 UI 线程，仅停止音频输出、预加载与活动渐进流，保留已落稳在线歌曲的音源会话与音质元数据（音质按钮不消失）；在停播态手动切源或换档时重新打开音频输出并完成缓存提交与来源确认。平台账号变更、整机设置导入、音源配置启停／编辑／删除以及清理播放缓存均不中断当前正在播放的音频：上述操作仅退休并排空下一首预加载、失效受影响的目录／来源缓存、先关闭当前与已退休会话对应音源／平台的后续准入，再移除会话内对应候选并并发等待在途发现、探测与流工作真实排空，下一首或手动切源时自动消费最新状态。

## 准备与交接

`NativeAudioPlayback` 分开 `PrepareHandoffAsync/PrepareReadHandoffAsync`、`CommitHandoffAsync` 与 `DiscardHandoffAsync`。候选使用独立无输出 decoder 准备 HTTP 或文件 read lease，原生准备不停止 donor 输出；准备失败或取消时丢弃候选。协调器在准备前后调用官方结果的授权检查。脚本取链回执时长与歌曲时长相差超过十秒会拒绝，完整文件封口也独立校验解码时长；当前协调器没有消费 `PreparedHandoffDurationSeconds`，尚未对每个静默候选执行共同契约要求的实际解码时长与固定歌曲基线复核。

当前 `CommitHandoffAsync` 读取 donor 的 `PositionSeconds`，调用 `ConfigureOutputAsync` 对候选直接 seek／prime，并继承当前 rate；该后台准备期间 donor 继续播放。候选就绪后停止 donor 输出、交换 session、同步提交业务来源，再启动新输出，旧输入后台退休。定位由 FFmpeg 时间戳、flush 与前置样本裁剪完成，不以字节偏移冒充媒体定位。本端没有 iOS 的循环追赶与 0.25 秒最终差值门禁；iOS 的 15 秒同步窗口也不适用于 Windows。

交接沿用当前歌曲、occurrence、暂停意图、倍速与音量。候选独立准备与 donor 输出分开管理。协调器恢复前会释放会话原有渐进文件，因此原生 donor 保持输出这一机制不等于所有输入类型都已满足健康旧流不中断的共同要求。成功交换不承诺相邻曲目交叉淡入或无缝切歌。

## 故障恢复与单截止时限

`MusicPlaybackRecovery.HandoffAsync` 为一次取链、原生准备及提交建立同一个 `CancellationTokenSource` deadline：自动意图总计 55 秒，手动意图总计 20 秒。它以单截止时限终止，没有指数退避，也没有额外固定切源次数上限。新意图退休旧 deadline；在途短解析自然结算，不让旧计时器或媒体错误覆盖新播放。

`AudioFailed` 将当前已接受候选加入会话拒绝集合、释放渐进文件，再以自动预算调用 `RecoverAsync`。同一 `MusicSourceSession` 复用候选和取链任务，各档内逐项记录可处理的取链失败，全部档位耗尽后直接报告归并错误；全档探索仅由来源列表「加载更多」在同一来源会话内按 SourceTiers 显式推进，不创建独立会话。当前入口没有先对失败 URL 精确刷新一次的独立分支；具体来源的手动点选通过传入已解析结果执行一次交接。

首次起播由 `PlayQueueAsync` 在同一来源会话内逐候选解析并打开；候选级媒体或业务失败释放渐进文件并拒绝该候选，推进至下一候选或报告耗尽，取消、授权变更、存储故障及设备／宿主故障直接向上报告。首次打开的同步异常仅交回等待方，原生层撤销播放授权与身份并发布状态变化，不重复触发后台 `Failed` 事件。运行中流故障仍经 `AudioFailed` 恢复：一次 `RecoverAsync` 取得一个解析结果，尝试完整文件或渐进／网络输入，然后准备、提交并确认来源。缓存专属候选的文件缺失可以拒绝后重新解析；原生准备或交接失败则释放候选并向上报告，没有包住原生准备的逐候选重试循环。新恢复会退休旧 deadline；在途短解析自然结算，当前也没有保留 B 准备并延后 A 故障恢复的独立仲裁。共同契约要求的活跃流连续恢复、候选耗尽后明确落入 `Failed` 并释放输出，不能由这些入口视为已完整实现。

音乐协调器通过准备、提交与丢弃交接 API 完成恢复，不另存内核续播能力。电影由独立内核及业务路径管理，System Media 仅转发当前 owner 命令，不持有另一份音乐恢复策略。

## 队列持久化与退出排空

非 FM 播放队列（含推荐队列及其检查点）引用的歌曲随队列事务持久保存到歌曲库，不创建集合成员；FM 队列保持不持久化。队列事务持久化后清理已无收藏、歌单绑定、队列、历史、本地歌词或推荐检查点引用的孤立歌曲。正常退出按固定次序串行排空：先停止播放，再排空各模块耐久状态（音乐包含播放协调器、音频渐进缓存与队列／历史刷盘），最后才释放运行器与数据、缓存存储。
