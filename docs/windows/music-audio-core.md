# Windows 独立音乐核心

音乐由独立的 `MeowFilm.Audio` 工程内 `NativeAudioPlayback` 管理，直接项目依赖仅 `MeowFilm.Core`（无 `MeowFilm.Threading` / WinUI 依赖），托管包直接依赖仅 `FFmpeg.AutoGen`（`9.0.1.1`，MIT 许可，无 `NAudio.Core` / `NAudio.Wasapi`）。电影由 `MeowFilm.Media.FilmPlayback` 中独立的 libmpv 播放器管理。`INativeMediaReadLease`、`ICancellableMediaReadStream`、`PlaybackError`、`NativeHttpMediaPolicy`、`NativeAvioHttpTransport` 与 `NativeHttpMediaTransfer` 归 `MeowFilm.Core.Media`；解码和输出分别归各端内核，不通过视频工程间接复用。

## 管线与依赖

`授权输入 → FFmpeg custom AVIO → 音频解码 → swresample 48 kHz 双声道 float PCM → atempo（非 1.0x） → 原生 C11 无锁 SPSC 环缓冲 → 事件驱动共享模式 WASAPI 渲染泵`

- `FFmpeg.AutoGen` 精确锁定 `9.0.1.1`（MIT 许可），仅提供托管 C API 绑定，不携带 FFmpeg 原生库。
- 音频原生闭包包含 5 个从签名校验过的 FFmpeg 9.0.1 精确源码构建的共享库（`avutil-61.dll`、`swresample-7.dll`、`avcodec-63.dll`、`avformat-63.dll`、`avfilter-12.dll`）及纯 C11 + `COBJMACROS` 编写的 `meowfilm_audio_wasapi.dll`（共 6 个随包原生 DLL 放入 `audio-kernel/win-x64/`）；版本、来源、树哈希、编译参数、ABI、架构和工具链见 `apps/windows/native/AudioKernel/audio-kernel.lock.json`。电影的独立 FFmpeg 8.1.2 静态闭包不参与此管线。
- FFmpeg 原生构建禁用 GPL、version3、nonfree、网络协议、自带程序及视频 decoder；只启用受控音频解封装（与 `audio-kernel.lock.json` 一致，包含 `iff`）、解码、重采样和必要音频滤镜，内置 URL 协议仅保留 `file`。`AudioNativeLibrary.EnsureLoaded()` 显式从 `audio-kernel/win-x64/` 加载 6 个 DLL 并校验导出主版本与 `meow_audio_wasapi_abi_version()` / `meow_audio_wasapi_build_identity()`；`DebugLog.IsEnabled` 开启时注册脱敏 FFmpeg 日志回调写入 `DebugCategories.MusicPlayback`，非 `--debug` 保持 `AV_LOG_QUIET`。FFmpeg 共享库采用 LGPL 2.1-or-later，来源、许可正文、附加声明及工具链运行库条款统一见[许可来源说明](../../LICENSES/NOTICE.md)。
- 准备入口为 `scripts/windows/build-audio-kernel.ps1`，拆分 `$FfmpegIdentity` 与 `$WasapiIdentity` 缓存键以保护 FFmpeg 编译缓存，并对全部 6 个 DLL 执行 `pei-x86-64`、系统导入白名单与导出/ABI 校验，生成 `namespace MeowFilm.Audio` 的 `AudioKernelBuild.g.cs` 与 `build-receipt.json`。

## 输入与安全边界

- 本地 URI 只由原生打开为只读文件租约；缓存与授权文件直接转移 `INativeMediaReadLease`，具体约束见[读取租约](scoped-media-resources.md#音乐读取租约)。`GrowingStream` 实现 `ICancellableMediaReadStream`（基于 `ManualResetEventSlim` + `WaitHandle.WaitAny` + `RandomAccess.Read`），由 `AudioDecoderInput` 直接零拷贝同步读取，零额外 CTS 与 `byte[]` 分配。
- HTTP(S) 经 `NativeAvioHttpTransport`（单流 AVIO `Open`/`Read`/`Seek`，无多句柄字典、无 `_abortVersion`、无自动重试），请求头统一经 `NativeHttpMediaPolicy.NormalizeHeaders` / `ValidateRequest` 校验 RFC 9110 `tchar` 头名、拒绝非法控制字符并按确定性顺序归一化覆盖大小写/同名重复头、剥离传输层自管头。
- 撤销和取消先中断读取令牌并关闭 HTTP 请求、解除读取阻塞，再等待解码与输出线程退出，最后在 `AudioDecoderInput.Dispose()` 中释放 `INativeMediaReadLease`；暂停不豁免授权撤销，拒绝接收的 read lease 也必须释放。
- 每次打开/切歌在非 UI 串行执行器上先取消当前会话单一 `CancellationTokenSource` 并等待旧会话物理排空后再起新会话；阻塞式打开、Seek 与释放运行在会话专属可取消后台工作器上。

## 原生 WASAPI 渲染、时钟与生命周期

- `meowfilm_audio_wasapi.dll` 在非托管堆以 `_aligned_malloc` 一次性分配 48 kHz 双声道 float SPSC 环缓冲（`96000` 帧 = `768,000 B`，彻底脱离 .NET 托管堆与 LOH），并在独立 MMCSS `"Audio"` 实时线程上以 `WAVEFORMATEXTENSIBLE`（`48000 Hz`、`2 ch`、IEEE float）配合 `AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY`（`160 ms` 缓冲）驱动共享模式 `IAudioClient`。
- 实时渲染线程严禁加互斥锁、分配内存、访问 CLR 对象或 reverse-P/Invoke 回调托管委托：缓冲不足时补零静音、累加原子 `underrun_count` / `last_underrun_unix_ms` 与静音帧补偿，并用同线程 `IAudioClock::GetPosition` 扣除静音帧后写入原子状态槽；仅在 `state`、`is_buffering` 或 `first_frame_rendered` 发生边缘变化时通过 Win32 `SetEvent` 唤醒托管监控。
- `NativeAudioPlayback` 不持有 `OwnerDispatcher`、STA 断言、`200ms` 内部定时器、`INotifyPropertyChanged`、`OwnerId` 或 `generation` 票据：低频状态变化通过 `StateChanged`、`Started`、`Ended`、`Failed` 事件通知（业务层按需封送回 UI 线程），高频 `PositionSeconds`、`BufferedSeconds`、`UnderrunCount` 通过 `meow_audio_output_get_status` 原子无锁只读；提供 `StopImmediateForProcessExit()` 供正常退出毫秒级止声。
- 0.5–3.0 倍速中，1 倍完全旁路 `AVFilterGraph`，其余倍率经单次 `Reconfigure` 拆成两个参数为倍率平方根的 `atempo` 滤镜。换源交接（`PrepareHandoffAsync` / `CommitHandoffAsync`）在后台静默打开候选解码器并保持旧输出连续发声，就绪后原子切换并无缝起播。
- `AudioEndpointMonitor` 封装原生 `IMMDeviceEnumerator` + `IMMNotificationClient`（`eRender` + `eMultimedia`），在设备变更或拔插时向音频串行执行器投递通知并对比 `ActiveDeviceId` 就地重建 `AudioOutputSession`；全部输出设备移除时保留曲目并暂停上报 `MEDIA_AUDIO_DEVICE_UNAVAILABLE`。`audio.kernel` 调试租约按需实时采样输出状态与欠载统计。

## 缓存与验证

`MusicAudioFileCache` 的完整文件下载使用 `MeowFilm.Core.Media.NativeHttpMediaTransfer.CopyCompleteAsync`，独立实现 10 跳重定向透传规范化请求头、自适应清单 Content-Type 与前 512 字节嗅探拒绝、截短 `206` 续段与总长度一致性检查。

`NativeAudioCacheProbe` 在独立后台工作器上使用 `AudioDecoder` 直接解码原始帧计数至 EOF 校验时长与完整性（10 秒超时），零中间 PCM `float[]` 堆分配与无效 `swresample` 重采样，不创建 WASAPI 或 SMTC。

真实解码、WASAPI 输出与业务流程统一通过正常构建产物的 `--debug` 模式实跑验收（见[调试模式契约](../common/debug-mode.md)）。
