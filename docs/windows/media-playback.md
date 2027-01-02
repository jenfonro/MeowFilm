# Windows 原生媒体实现

音乐由独立的 `MeowFilm.Audio` 持有；电影由 `MeowFilm.Media.FilmPlayback` 持有。两个 owner 经既有 `AppPlaybackCoordinator` 互斥取得音视频准入，电影不借用音乐 PCM 或时钟。Node 持有影视业务会话、前置流清洗与地址解析；Windows 客户端直接消费 `play.resolve` 返回的标准 `play` 包，跨端架构分层与会话协议见[影视播放架构与会话协议](../common/film/playback.md)及[运行器影视契约](../runtime/film-playback.md)。

## 内核与构建

- Windows 电影内核锁定 mpv/libmpv 0.42.0，公开 C ABI 通过 `MpvNative` 调用。`MeowFilm.Media` 不依赖 WinUI 或 `MeowFilm.Threading`，通过中性 `IFilmVideoTarget` 端口将 `MpvD3D11Renderer` D3D11 render API 输出交给上层 `FilmVideoSurface`（WinUI `SwapChainPanel` 合成树）；不启动外部 mpv 进程或 child-HWND 播放窗口。
- `apps/windows/native/MpvKernel/mpv-kernel.lock.json` 固定 mpv、FFmpeg 8.1.2、libplacebo、libass、dav1d、shaderc/SPIR-V 工具链及各源码归档、树和许可证身份。`scripts/windows/prepare-mpv-kernel.mjs` 检查锁定输入，`build-mpv-kernel.ps1` 驱动固定依赖和 libmpv 构建；`MeowFilm.Media.csproj` 将 `libmpv-2.dll`、生成身份与构建回执纳入应用输出。
- 该内核不属于 Node 载荷，不替换独立音乐内核。静态与打包检查见 `npm run verify`、`node scripts/windows/verify-projects.mjs` 和完整 `build-windows.ps1`；Windows 原生依赖与许可闭包以锁及实际 build receipt 为准。

## 播放输入与生命周期

`FilmPlaybackSession` 对运行器发起 `play.resolve`，收到 occurrence、候选、resume position、来源资料及 Cat 标准 `play` 包后，将地址按原顺序交给 `FilmPlayback`。`PlayPayloadResolver` 接受字符串 URL、URL 数组、`[label,url,...]` 数组、`{label|name,url}` 单对象或对象数组，按 `header`（默认）与 `headers`（覆盖）顺序交由 `NativeHttpMediaPolicy.NormalizeHeaders` 完成 RFC 9110 头名校验、控制字符防注入与同名键覆盖；`FilmPlayback.Configure` 在装配 `libmpv` 请求头前再经 `NativeHttpMediaPolicy.ValidateRequest` 校验并大小写无关提取 `user-agent`/`referer`。非 ClearKey DRM 且没有本地 `/cenc/` 清洗候选时直接返回 `MEDIA_DRM_UNSUPPORTED`；ClearKey 的首候选已是本地 `/cenc/.../stream.mp4` 明文流时移除后续 `raw` 密文候选。libmpv 原生完成 HTTP(S)、清单和媒体读取，不经过通用媒体代理。智能模式只在首帧提交前的初始选源或非 Seek 播放失败时以运行器 `candidateId` 发起新的智能 `play.resolve`；一旦首帧已提交进入播放，用户流式 Seek 被取消或失败（含上游断流触发 `MPV_EVENT_END_FILE`）时锁定保持在 `LastConfirmedPosition` 并单次报错，即使 `smart` 模式也不自动换源或重试；直接指定文件失败时保留该目标和真实错误，等待用户重试或显式换源，不自动跨源播放。跨集及换源后，`FilmPlaybackSession` 将当前 rate 和 aspect 重设到新内核 occurrence。

`FilmPlayback` 为当前原生 occurrence 持有 libmpv handle、D3D11 render context 与帧事件循环，所有命令运行在非 UI 后台串行通道。事件循环通过 `mpv_set_wakeup_callback` 驱动 `AutoResetEvent` 唤醒，并使用类型化 `mpv_observe_property` 将高频进度（`ProgressChanged`：`time-pos`/`duration`/`demuxer-cache-time`，其中 `time-pos`/`demuxer-cache-time` 实时原子写入内部状态并按 ≤ 5 Hz 节流向外发布，`duration`/`eof-reached` 及显式 `SeekAsync` 立即发布）与低频状态（`StateChanged`：`pause`/`paused-for-cache`/`seekable`/`file-size`/`video-params/*`/`hwdec-current`/`video-params/gamma`/`track-list`/`chapter-list`）分流。候选加载时在离屏渲染上下文中保持暂停与静音；存在活体旧流接力时，旧流全程继续正常播放与渲染且并发控制零阻塞生效，新候选按旧流实时进度（含在途 seek 目标）开流并执行有界对齐收敛（容差、轮次、总预算、重复落点、漂移不可收敛与短文件越界上限）后确认对齐帧落位。需要启播时在触碰目标前经 `AppPlaybackCoordinator` 取得输出准入（暂停态视频转播及提交窗口内 `Pause → Resume` 均须完成输出准入，未持准入不以非暂停态提交；补准入在释放过渡锁后独立完成，避免锁序反转），随后按旧渲染器解绑目标、新渲染器不可取消提交 SwapChain、短持命令锁异常隔离静音暂停旧流并原子继承最新播放参数与所有权的顺序完成交接，旧实例转入受追踪后台退役而不阻塞提交返回，并在后续切换、停止或关闭时物理排空；候选失败或取消时不污染健康旧流状态。准入只串行化切换提交；后续其他媒体取得准入前，协调器先停止并排空当前输出。`play.progress` 将真实位置、时长和暂停状态报告到 Node。页面携带当前 `occurrenceId` 调用 `play.block`；运行器以 `{blocked:true,snapshot}` 回执确认屏蔽，客户端随后按原失败 `candidateId` 请求智能换源。`play.chapters` 使用同一 occurrence，底层章节通过 libmpv 的 typed `mpv_node` 读取。`MpvNative.MapError` 按 libmpv 错误码分类为原生能力不可用、请求无效、命令失败、打开失败、音频失败、渲染失败、格式不支持等稳定错误码。停止、候选替换与关闭先取消并唤醒事件线程，等待其结束后释放 render context 和 mpv handle；正常进程退出调用 `StopForProcessExitAsync()` 在后台快速停止输出而不阻塞 UI 队列。

影视与音乐共用 `MeowFilm.Core.Media` 的错误契约与请求头校验策略，但不共享解码、输出或运行器来源权限。影视直接使用运行器播放地址和请求头，不经媒体字节桥接；音乐仍保留 `MeowFilm.Core.Media` 中它实际使用的输入与读取能力。

## D3D11 与画面输出

`MeowFilm.Capabilities.FilmVideoSurface` 实现 `IFilmVideoTarget`，是纯 `SwapChainPanel` 视频承载单元，不挂载控制 Overlay；三枚 `FilmVideoSurface` 组成 `FilmVideoStage`，通过 `AttachTargets` 分别绑定活跃流与短视频 `-1`/`+1` 预览槽，通过宿主 `DesktopWindow.NativeMessage` 接收 `WM_DISPLAYCHANGE`/`WM_DPICHANGED`/`WM_SETTINGCHANGE`。SwapChain 绑定、解绑与尺寸计算在 UI 队列执行并缓存最新 `FilmSurfaceDescription`；D3D11 render／present 在专用后台线程由事件唤醒执行，不与 UI 缩放共抢 GPU 锁。渲染线程在每帧渲染前原子追平目标尺寸变化（`ResizeBuffers`）与显示器 HDR 状态变化。SwapChain 使用三缓冲 `DXGI_SWAP_EFFECT_FLIP_DISCARD`，D3D11 仅持有 `GetBuffer(0)` 返回的逻辑后缓冲；每帧以 `Present(0, 0)` 提交，由 DWM 按显示器原生刷新率合成。

显示器高级颜色状态通过 Win32 `MonitorFromWindow` 与 DXGI `IDXGIOutput6::GetDesc1()`（`DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020`）查询：仅在所属窗口、窗口跨屏原点或系统显示状态变更时刷新 HDR 能力，普通窗口缩放与会话初始化不重复全量枚举 DXGI 适配器／输出。启用 HDR 的显示器使用 FP16 scRGB SwapChain；SDR 显示器使用 BGRA8，并由 `libmpv`／`libplacebo` 输出映射。`ResizeBuffers` 与重建 SwapChain 前先经 `ID3D11DeviceContext::ClearState`／`Flush` 清空延迟上下文，避免残留引用阻塞缓冲区调整。跨屏或系统 HDR 开关切换时，渲染线程重建 SwapChain 并同步更新 `mpv` 的 `target-colorspace-hint` 与 `target-trc`。实现不请求开启 Windows HDR。

`FilmSurfaceDescription` 同时携带 DIP 尺寸与像素缓冲尺寸（`Math.Ceiling(dip * compositionScale)`）。渲染线程以 `IDXGISwapChain2::SetMatrixTransform`（`swapChain3` 第 34 槽）把缓冲像素映射回 DIP，在创建 SwapChain、`ResizeBuffers` 以及 DIP 尺寸或合成缩放变化时重设；任一尺寸为零（尚未可见的初始建链）时不调用矩阵变换，避免 `E_INVALIDARG`。因此任意窗口尺寸与 DPI 缩放下画面严格贴合播放器容器边界，不出现黑边。`SeekAsync` 完成后立即补读一次 `demuxer-cache-time` 同步缓冲进度，拖动后缓冲条即时刷新。

SwapChain 绑定经 `swapChainGate` 串行并保持 COM 引用计数：首次提交和重建后的延迟绑定由持有引用的任务在绑定完成后释放，解绑只发生在已提交的句柄上；渲染失败经 `ClassifyRenderFailure` 将 `DXGI_ERROR_DEVICE_REMOVED`／`DXGI_ERROR_DEVICE_RESET` 归为设备丢失，其余归为渲染失败并记录调试日志。libmpv 渲染参数将 `BLOCK_FOR_TARGET_TIME` 设为 `0`，并配置 `video-timing-offset=0.005`，目标时刻等待由 libmpv 的 `vo_thread` 承担；渲染线程以 MMCSS `Playback` 任务优先级运行，并通过引用计数租约启用 1ms 高精度定时器、退出时对称归还。D3D11 输出使用 `bt.2390` 色调映射。

## 控制与诊断

媒体 owner 提供暂停、seek、倍速、画面比例、音量、视频／音频／字幕轨选择、章节读取、缓冲位置、文件总大小、输出观察和 mpv 诊断。`FilmPlaybackSession` 将低频业务 snapshot 与高频原生进度分开；页面按稳定 occurrence 和候选回执增量更新 controls。统一 `--debug` 播放诊断报告 renderer 提交帧与显示 FPS、丢帧、滑动窗口帧间隔与卡顿帧指标（`avgFrameIntervalMs`、`maxFrameIntervalMs`、`stutterFrameCount`）、当前硬解路径、视频像素格式与硬件像素格式（`videoHwPixelFormat`，如 `p010`／`nv12`）、A/V 同步偏差、demux cache、HDR 路径及有限错误码；帧事件只唤醒渲染线程，只有实际新帧或目标重建请求才提交重绘，不因窗口尺寸唤醒空转重绘。不将上游 URL、headers 或 DRM key 添加到应用日志之外的业务快照。

## 原生控制

影视与音乐控制统一使用共享 `SeekBar`，不保留领域专属滑块。准备阶段的暂停以 `DesiredPlaying` 记录并在输出提交后应用；短视频通过方向化槽位池维持当前槽及最多两个暂停相邻槽（开新槽或冷切前物理排空待替换实例，严守任意时刻 libmpv 实例不超过 3 个；磁盘缓存开启时预热槽收紧内存缓冲）。退场保留槽维持其专属预览槽绑定、原位暂停静音且不主动 `time-pos = 0` 归零；松手滑切采用非阻塞静音，命中已加载热槽晋升时不清空输出以实现零黑闪无缝交接，冷切则待目标首帧到达后自然呈现在目标槽，避免旧集画面回显。预热以已知总大小不超过 200 MiB 为门槛并限制缓存量；完整落盘播放可跳过新的远端取链。

## 播放路由边界

影视能力提供的明确 HTTP(S) 直链直接交给媒体内核；回环清洗仅用于需要 headers、清单或加密处理的路由。媒体层不访问 SQLite、不持有视频缓存，也不复制影视业务路由状态。

影视会话进行非短视频活体替换时，`FilmPlayback` 保持当前实例正常播放与画面输出；新候选在离屏 `MpvD3D11Renderer` 上准备首帧并按旧流实时进度完成有界对齐，经输出准入确认后，先由旧 renderer 调用 `DetachTarget()` 放弃目标所有权（不清除已绑定的 SwapChain），再由新 renderer 通过 `CommitToTargetAsync` 原子提交新 SwapChain 并交接音频与播放状态，旧实例转入受追踪后台退役并在后续切换、停止或关闭时物理排空；若新候选失败或取消，旧实例全程不受影响。不得在新实例就绪前清除目标，以维持切换期间的连续播放。
