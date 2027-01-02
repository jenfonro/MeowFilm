# Windows 系统媒体会话

`MeowFilm.SystemMedia` 将 App 当前获得输出准入的音乐或视频 owner 投影到 Windows 系统媒体传输控件。它不创建播放器、不选择来源、不访问账号，也不持久化系统会话状态。

## 装配

- App 窗口只附加一个 `SystemMediaSession` 和一个 `WindowsSystemMediaBackend`。
- `SystemMediaWindowAttachment` 保留中性窗口生命周期 owner，公开构造入口接收 `Window`、`ISystemPlayback`、`WindowsSystemMediaBackend`、显式注入的 `OwnerDispatcher` 和 enabled。App 的 `AppSystemMediaAttachment` 组合此 helper，自己持有 typed 音乐／电影投影；helper 负责真实 `Closed` 的会话 suspend、设置转发和实际 `DisposeAsync`，不依赖某个具体播放内核。
- `Program` 从 `ShellWindow.MediaControls` 获取启动时已恢复的设置，并显式调用 `music.Lyrics.AttachDesktopLyricsOwner(window)`；媒体动作统一交给 `ExecuteMediaShortcutAsync`，不创建第二播放器或隐式主窗口依赖。
- `AppMediaWindowAttachment` 统一持有系统媒体附件、快捷键附件和设置订阅；初始及后续 SMTC 开关为 `IsAvailable && Preferences.SystemMediaEnabled`，不受全局快捷键开关或录制状态影响。未完成装配时的附件仍由入口持有并清理。
- `ISystemPlayback` 投影当前播放器状态及 play、pause、stop、seek；外层附件持有 App 的 `AppSystemMediaAttachment`，以 App 输出协调器选中的 owner 选择独立音乐或视频来源。音乐来自 `NativeAudioPlayback`（通过 `(HasMedia || ContinuationPending) ? "music" : null` 暴露 owner 并订阅低频 `StateChanged`）；Film 使用 `FilmCapability.PlaybackSession` 所持有的 `FilmPlaybackSession.PlaybackMedia`，订阅会话的媒体身份变化与 `FilmPlayback.StateChanged`，读取状态时按需无锁读取当前原生输出的真实时钟与暂停状态。系统播放命令进入同一 `FilmPlaybackSession`。两个播放内核不共享解码／输出，SMTC 仍只有一个系统会话。
- `SystemPlaybackOwner` 按 `OwnerId` 注册 next／previous 和 audio／video kind，可提供 Play 回调执行业务恢复准入；提供后不再回退到原生 Play。音乐用此入口阻止恢复已排除的错源，未提供回调的 owner 保持原生恢复行为。未注册 owner 的媒体不会向系统控制面声明可操作。
- 系统只接收标题、音乐封面字节、播放状态、位置、时长、播放速率与能力标志（含 `CanSeek`）；不接收平台凭据、媒体 URL、文件路径或脚本状态。`WindowsSystemMediaBackend` 同步 `PlaybackRate` 并按 `elapsed * rate` 预测时间线，仅在曲目／状态／速率／时长／可定位性变化、播放态漂移达到 1.5 秒或暂停态位置变化达到 0.05 秒时推送 `UpdateTimelineProperties`，消除稳态 1 Hz WinRT 刷屏并确保暂停态细粒度定位即时同步；不可定位流将 `MinSeekTime`/`MaxSeekTime` 设为 0 并在会话层拒绝系统 Seek。错误与命令执行均经 `MeowFilm.Core` `DebugLog` 纳入 `--debug` 日志观测。

## 系统媒体快捷键开关

- `SystemMediaSession` 只消费 `ISystemPlayback`，在 `dispatcher` 后接收 `bool enabled = true`；`SystemMediaWindowAttachment` 与 App 的 `AppSystemMediaAttachment` 在 `owners` 后接收同一可选参数，默认保持现有系统媒体行为。
- `SetEnabled(bool enabled)` 在窗口所属 dispatcher 调用；窗口附件直接转发给会话。此开关只控制 Windows SMTC 通道，与自定义全局快捷键开关相互独立。
- 初始关闭和运行中关闭都调用 backend `Disable`，立即撤销系统会话可操作状态，不停止当前播放。关闭期间拒绝系统请求，播放器状态更新不重新启用系统会话。
- 关闭期间拒绝新系统命令；`SetEnabled(false)` 不取消已在途命令，曲目身份发布也不取消当前命令，避免 Next／Previous 切歌取消自身。
- 重开重新读取并发布当前播放器状态、owner 能力和元数据；同一媒体的标题在禁用后也会重新发布。
- `Suspend`／`DisposeAsync` 永久关闭会话，后续 `SetEnabled(true)` 不恢复发布、事件订阅或命令执行。通用设置通过独立 `app.media-controls` 文档保存两个开关与键位，保存后的权威设置即时驱动窗口附件。

## 应用内与全局组合键

- `MediaShortcutWindowAttachment` 负责 WinUI 应用内组合键与真实 `RegisterHotKey`／`WM_HOTKEY` 通道，订阅 `DesktopWindow.NativeMessage` 统一接收窗口消息；默认 8 个应用内动作、7 个全局动作，译文显隐只有应用内键。
- 全局开关关闭、录制或设置不可用时撤销注册并清除占用状态，不探测抢键；实际键位／全局开关变化和显式重新检测会真实重注册。仅 SMTC 开关、busy、Status、注册错误及值未改变的属性通知不打断注册或已排队请求。
- 只有 `RegisterHotKey` 返回 1409 才显示“热键被占用”；拒绝访问、无效窗口／组合键、资源不足和其他失败分别映射固定错误，不暴露原始系统文本。释放失败保留真实所有权，宿主可重试清理。
- 本地输入保护文本框、密码框、可编辑 ComboBox、菜单和 Popup。全局输入先用 `GetForegroundWindow` 与自有 HWND 判断归属，仅保护本 App 当前前台输入；后台遗留焦点以及其他程序的编辑状态不会阻断用户启用的全局控制。
- 成功注册且同一动作的局部／全局组合键重叠时，由 `WM_HOTKEY` 唯一执行，WinUI 只消费对应按键，消息先后顺序不产生双执行。本地按下／释放及 `KeyStatus.WasKeyDown`、全局 `MOD_NOREPEAT` 避免长按重复。
- 注册 ID 按 DLL 的 Win32 全局 atom 范围分配；撤销后经窗口消息队列屏障才释放 ID。改绑、暂停或关闭后，旧消息不能命中新注册。

## 命令执行

所有系统传输命令统一经过串行命令门与单一在途 `CancellationTokenSource`。新的互斥命令（含 Pause／Stop）先取消旧命令等待，再进入命令门；Pause／Stop 不绕过命令门并发执行。发布新曲目身份和关闭 SMTC 开关均不取消当前命令，下一首／上一首的业务解析可以自然完成。

命令在 `OwnerDispatcher` 所属队列上消费当前播放所有者；seek 要求可定位且目标为当前时长范围内的有限非负值。未提供 next／previous handler 时不声明对应能力。系统媒体诊断按活跃播放类型记录：视频进入 `film-playback`，音乐进入 `music-playback`。

## 关闭

`Window.Closing` 是可取消的关闭意图，不终止系统媒体 attachment。关闭询问打开、取消询问、隐藏到托盘及恢复窗口均保持同一个会话，继续发布元数据和接收命令；这些操作不等于进入退出准备。

真正退出准备通过 App 已有 sharedParticipants 顺序执行，不在系统媒体层另建 preparation 所有者：

- 共享媒体设置先将 `IsAvailable` 置为 false；组合附件禁用 SMTC，快捷键附件释放注册并拒绝新输入，尚未执行的旧请求失效。此后不再接收任何系统媒体命令，包括路由到对应音乐／视频 owner 的 Pause／Stop／Seek，不停止已在播放的媒体。
- 音乐 owner 随后封闭业务命令并排空已接纳工作；之前已开始的系统命令继续遵守原有取消与实际排空语义。
- 准备失败后取消退出，业务 owner 恢复后共享设置恢复 `IsAvailable`；两个通道依当前权威开关重新启用，保留的订阅继续生效。

系统 Play／Next／Previous 走各业务 owner 的恢复与切集入口。App typed attachment 将 Film 的 Pause／Stop／Seek 交回准确 Film owner；Film 的 session／occurrence 围栏拒绝退休或替换后的操作。音乐直接控制交给 App 持有的 `NativeAudioPlayback`；两个播放器各自的命令门与 disposing 围栏继续管理原生操作。

真正退出准备按路径分离：正常进程退出立即隐藏窗口并释放系统媒体与快捷键附件，调用 `NativeAudioPlayback.StopImmediateForProcessExit()` 立即止声并并行排空 `NativeAudioPlayback.DisposeAsync()` 与 `FilmPlayback.StopForProcessExitAsync()`，随后顺序排空全部业务模块 `PrepareShutdownAsync()`（确保队列、历史与缓存状态落盘及临时文件释放）再关闭运行器与双库；同进程数据重置与启动失败回滚则经 `AppShutdown` 完成模块与共享参与者拓扑排空后，再释放系统媒体附件与 `NativeAudioPlayback`／`FilmPlayback`。准备失败后取消退出不会释放 attachment。

实际 `Closed` 或附件 `DisposeAsync` 才永久封准入并解绑。系统媒体附件的重复释放不重复释放 backend，实际关闭或会话释放调用不可恢复的 `Suspend`：

1. 停止发布状态；
2. 解绑播放器和 WinRT 事件；
3. 取消会话命令；
4. 禁用系统控制面。

组合附件清理时先封准入，等待已接纳的快捷键动作实际结束、完成原生注册释放，再释放系统媒体附件。子附件释放失败会向宿主报告；再次清理只重试未成功释放的资源，不永久缓存失败任务。

系统媒体会话 `Suspend`／`DisposeAsync` 立即解绑播放器与 backend 事件、取消当前命令和会话 lifetime、释放 backend 后完成，不另设超时排空门禁。业务和播放器资源的实际排空归各自所有者，系统媒体释放不将取消信号等同于底层业务完成。backend 释放错误保留错误码并记录诊断。

音乐 Play／Pause／Next／Previous 通过 `MusicPlaybackCoordinator` 的强类型播放意图与 `MusicQueueService` 协作，系统媒体暂停与恢复不旁路直调音频内核；两入口更新同一播放意图，恢复前由协调器复核当前媒体的排除与启用授权，失去授权则停止并重新选源；真实位置由后台采样发布到 `MusicPlaybackClock`；`MusicQueueProjection` 只投影状态。底栏与全屏共用单一 `MusicPlayerView`，系统媒体不依赖视图实例或 Catalog。切歌只停止后续取链、歌词等短请求，已在途请求自然完成且旧回执不能覆盖新曲；未完成 `.part` 音频媒体流在切歌或换源时立即关闭释放。

进入影视播放页（`film-playback`）时，应用装配层立即经 `MusicPlaybackCoordinator` 单向暂停活跃或待播音乐（不保存恢复状态、离开播放页后不自动恢复）；视频实际输出准入仍经 `AppPlaybackCoordinator` 完成最终所有权抢占。音乐 SMTC Stop 与影视输出抢占均经 `MusicPlaybackCoordinator.StopAsync()` 完成业务层停止及资源收尾；系统媒体附件不直接绕过协调器停止原生音乐内核。

## 次窗口快捷键接线

App 装配在创建每个受信 secondary `DesktopWindow` 后，显式调用注入的 `RegisterTrustedWindow`，将该窗口的媒体快捷键附件接入同一 `MediaShortcutWindowAttachment`；系统媒体会话仍保持单一实例，窗口关闭时移除对应句柄。该 DI 接线是唯一的次窗口媒体快捷键来源，不通过全局扫描或隐式注册。

旧的“媒体快捷键由系统媒体会话自动发现窗口”描述不适用；快捷键与 SMTC 开关分别由各自 owner 管理。
