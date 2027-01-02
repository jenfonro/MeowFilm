# 系统媒体控制

音乐沿用 `AVAudioSession` 的 playback category 和 App 的 audio 后台声明。[独立音乐核心](music-audio-core.md)只负责解码及 `AVAudioEngine` 输出；`PlaybackOwnershipCoordinator` 统一管理活跃媒体 owner、`AVAudioSession` 串行准入与音量持久化，`MusicPlaybackCoordinator` 管理当前音乐播放尝试，`PlaybackSystemSession` 负责 `MPNowPlayingInfoCenter`、`MPMediaItemArtwork` 与 `MPRemoteCommandCenter`；`MusicSystemMetadataCoordinator` 将音乐资料映射到该会话，不另建播放器或系统信息写入者。

## 锁屏、控制中心与灵动岛

锁屏歌词开关默认开启。有当前原文歌词时，系统标题为该句歌词，副标题为“歌名 / 歌手”；关闭开关、没有歌词或尚未到第一句时，标题为歌名、副标题为歌手。沿用歌名上的收藏标记，歌手缺失时不拼空分隔符。歌词跟随原生播放时间，拖动及切歌使用当前播放尝试的资料。

这些是共享 Now Playing 字段，控制中心及使用同一信息的外设也可能显示歌词。它们不是只对锁屏生效的独立文案。系统音乐灵动岛使用同一会话和歌曲封面，不增加 ActivityKit 或 Widget extension。

应用提交完整文本、当前封面、时长、位置和播放速率；卡片布局、文字是否滚动、滚动方向及速度、灵动岛的紧凑与展开呈现由 iOS 决定。应用没有实现往返滚动动画，也不保证特定系统版本上必定滚动或灵动岛始终可见。

## 后台封面与身份

当前歌曲的系统封面发布不依赖前台界面渲染。后台切歌、图片在锁屏后完成以及缓存命中均可更新封面；界面绘制和配色采样仍按前台状态暂停。播放器各展示面复用现有图片请求、缓存和缩略图解码，歌词及进度更新不重复下载或编码封面。

封面和歌词归属于当前歌曲、队列条目、账号访问代次及原生播放尝试。换歌、失去访问权限、停止或关闭后，过期结果不能恢复旧信息；新歌没有封面或图片失败时不沿用上一首封面。图片传输、当前封面元数据与解码输入不设业务字节配额；缓存准入和渲染预算保留，系统封面仍生成最大 512 像素缩略图。

## 耳机及系统命令

系统命令进入当前 owner 的播放与队列流程：

| 命令 | 行为 |
| --- | --- |
| `playCommand` / `pauseCommand` | 明确播放或暂停，重复命令不反向切换 |
| `togglePlayPauseCommand` | owner 结合原生意图与尚在准入的播放请求，同步转换为明确播放或暂停；再次切换可取消待恢复 |
| `nextTrackCommand` / `previousTrackCommand` | 按当前队列能力启用，进入同一上下首流程 |
| `changePlaybackPositionCommand` | 仅在媒体可定位时接受；实际原生定位完成才更新完成状态 |

EarPods 和部分 AirPods 的单次、双次、三次操作由耳机与系统解释；App 接收语义命令，不计数物理点击。其他耳机或用户设置可能采用不同映射。播放恢复仍遵守[音源排除与准入](music-sources.md#错源)。

`MusicPlaybackCoordinator.pause(attempt:)` 的 Bool 表示当前尝试是否接受暂停意图，不表示媒体已可用或一定发生状态切换。当前 failed 尝试仍接收暂停，以撤销待交接媒体的自动播放；没有待交接媒体时保留失败、错误和身份，不发布新的暂停／播放事实。旧尝试不接受命令，失败媒体的 resume／seek 也不因此变为可用。

音乐与视频的定位命令均要求当前 decoder 的定位能力和有限时长，不能仅凭 duration 启用系统 seek。自然 EOF 后的被动尾帧采样不撤销 ended，也不发布暂停／播放事实；用户显式 resume 必须先完成回零定位才允许重播，无法定位则沿既有失败及释放路径终结。

耳机输出不可用时立即暂停，并撤销尚未完成切歌的自动播放意图，迟到的队列结果不能从新输出自动播放；已提交的队列内容无需回滚，后续明确播放可继续。输出断开属于环境事实，既有系统适配器在当前播放会话或有效 owner 订阅存续时持续监听，覆盖旧播放器已停止、新音源尚未准备完成的空档。该订阅本身不激活音频会话、不安装媒体命令或发布系统卡片；取消／禁用最后一个订阅且没有播放会话后释放监听。

## 音频中断与交接

原生播放尝试建立后，即开始接收音频会话中断，覆盖 scoped HLS listener 异步启动至音频 decoder 准备完成的等待期。只有系统允许、当前播放意图有效且恢复资格仍属于当前尝试时才自动恢复；中断期间的暂停撤销恢复资格，新歌曲不继承旧歌曲的自动恢复资格。实际中断结束后，用户仍可明确播放。

音频会话激活／停用由独立串行执行队列调用，阻塞的 `AVAudioSession.setActive` 不占用主线程。系统中断开始与媒体服务丢失／重置仅标记本地会话失活，不向系统发回 `setActive(false)`；暂停先停止实际输出并发布暂停事实，不等待系统会话停用；继续播放或处理挂起的定位须等待真实激活成功，再核对当前 attempt、播放意图及取消状态。远程命令回调不阻塞 `DispatchQueue.main.sync`，通过锁保护命令围栏按主线程同步／非主线程异步投递，异步封面完成复用内存快照 `lastNowPlayingInfo` 不做冗余 XPC 回读。迟到的激活／停用完成不能覆盖新 owner 的状态，停用失败保留可重试的实际会话事实。视频关闭／交接仍等待属于退休 lease 的释放结果，不把异步提交当作释放完成。

控制器的状态与清理资源由私有 MainActor lifetime holder 持有，正常停止和最终清理复用同一资源移除路径。控制器使用 nonisolated 析构，避开旧系统 runtime 的 isolated-deinit 回部署路径：主线程最后释放时同步清理；其他线程最后释放时，只把 holder 交给主队列，不捕获或保活控制器、不阻塞等待主线程。观察移除、媒体／系统会话释放提交先于未完成 seek 的单次终态回调，并在同一 MainActor 执行段内完成；内部会话、观察集合和 seek 回调集合也在 MainActor 同步释放并校验执行器。
owner lease 同样使用 nonisolated 析构：只转交初始化时建立的 MainActor 单次取消动作，弱引用路由器且按绑定身份移除；显式取消保持同步，迟到清理不能移除同 owner 的新绑定。

停止和关闭清理音乐命令、元数据与媒体资源。音乐（`MusicPlaybackCoordinator`）与影视（`VideoPlaybackCoordinator`）共用 `PlaybackOwnershipCoordinator` 和同一个系统媒体会话。详情页静默预热不打断当前音乐；用户实际进入视频播放器呈现入口时，壳层立即调用音乐单向暂停能力暂停活跃或待播音乐（不保存恢复状态、退出播放器后不自动恢复）。影视播放输出本身仍以真实首帧及音频准入成功后经 `PlaybackOwnershipCoordinator` 正式接管系统媒体所有权。

成功接管时撤销旧音乐待播放、恢复及导航请求，防止残留命令或迟到结果夺回视频的播放所有权。音乐队列保留，已接受的播放及退出事实继续按原身份和授权记账，但不能触发旧选择的自动续播。用户可随后明确播放音乐；视频关闭后不自动恢复音乐。

## 影视卡片与内核边界

影视无论使用 `KSPlayer` 还是 `AetherEngine`，都复用上述唯一 `PlaybackOwnershipCoordinator`／`PlaybackSystemSession`。`PlaybackVideoLease` 在候选准备时接收 `showsNowPlaying`，并在接管时应用卡片可见值；共享播放器偏好的后续变化经 `FilmPlaybackMedia` 调用 `setNowPlayingVisible(_:attempt:)`，只对准确的当前影视 attempt 生效。

「控制中心显示」默认开启；关闭只清除影视 Now Playing 卡片，内部授权元数据和耳机／系统语义命令保留，不停止音频、不撤销播放 owner，也不改音乐歌词设置。重新显示仍核对当前 attempt 与授权，停止或撤权后的迟到设置不能复活旧卡片。屏幕播放栏显隐是独立 UIKit 控制，开关不增加后台权限，系统最终外观仍由 iOS 决定。

Aether wrapper 明确关闭上游音频、原生视频及软件路径的 Now Playing owner／commands、renderer 音频激活和停止时停用行为，以 `hostManagedLifecycle` 补丁避免上游生命周期观察和全局音频 category 配置。宿主继续决定音频准入、后台保留与释放；补丁内容见[Aether 构建边界](../../native/AetherKernel/README.md#宿主适配补丁)。

PiP 适配源码同时接收 `AVPlayerLayer` 和 sample-buffer 输出，并向内核转交实际 PiP 活跃状态；这不证明系统 PiP 播放／暂停已完整回到唯一 Controller。Aether 原生 PiP 的播放意图桥接、两种输出的恢复／停止与资源排空仍待真实验证，不以 layer 存在或 ready 状态宣称 PiP 通过。

## 验证边界

元数据、身份、队列意图、系统媒体适配及播放策略通过 `--debug` 模式在真实运行期验证；模拟器和构建不能证明物理耳机点击、真实来电或灵动岛外观。系统滚动、支持机型上的灵动岛封面和指定耳机操作需要设备验收。

公开接口依据：[MPNowPlayingInfoCenter](https://developer.apple.com/documentation/mediaplayer/mpnowplayinginfocenter)、[MPRemoteCommandCenter](https://developer.apple.com/documentation/mediaplayer/mpremotecommandcenter)、[EarPods 操作](https://support.apple.com/guide/iphone/use-earpods-iph7a203b610/ios)。成熟播放器如 VLC for iOS 同样直接使用 MediaPlayer；本实现复用项目已有能力，没有复制 VLC 代码或增加其播放器依赖。
