# Windows 独立音乐核心

音乐由独立的 `MeowFilm.Audio` 工程内 `NativeAudioPlayback` 管理，直接项目依赖仅 `MeowFilm.Core`，托管包直接依赖仅 `FFmpeg.AutoGen`（`9.0.1.1`，MIT 许可）。电影由 `MeowFilm.Media.FilmPlayback` 中独立的 libmpv 播放器管理。输入租约、播放错误及受控 HTTP 传输归 `MeowFilm.Core.Media`；音乐工程拥有解码与 WASAPI 输出会话，歌曲、平台、录音及恢复策略由[音乐业务层](music-sources-playback.md)决定。

## 管线与依赖

`授权输入 → FFmpeg custom AVIO → 音频解码 → swresample 48 kHz 双声道 float PCM → atempo（非 1.0x） → 原生 C11 无锁 SPSC 环缓冲 → 事件驱动共享模式 WASAPI 渲染泵`

- `FFmpeg.AutoGen` 精确锁定 `9.0.1.1`（MIT 许可），仅提供托管 C API 绑定，不携带 FFmpeg 原生库。
- 音频原生闭包包含 5 个从签名校验过的 FFmpeg 9.0.1 精确源码构建的共享库（`avutil-61.dll`、`swresample-7.dll`、`avcodec-63.dll`、`avformat-63.dll`、`avfilter-12.dll`）及纯 C11 + `COBJMACROS` 编写的 `meowfilm_audio_wasapi.dll`（共 6 个随包原生 DLL 放入 `audio-kernel/win-x64/`）；版本、来源、树哈希、编译参数、ABI、架构和工具链见 `apps/windows/native/AudioKernel/audio-kernel.lock.json`。电影的独立 FFmpeg 8.1.2 静态闭包不参与此管线。
- FFmpeg 原生构建禁用 GPL、version3、nonfree、网络协议、自带程序及视频 decoder；只启用受控音频解封装（与 `audio-kernel.lock.json` 一致，包含 `iff`）、解码、重采样和必要音频滤镜，内置 URL 协议仅保留 `file`。`AudioNativeLibrary.EnsureLoaded()` 显式从 `audio-kernel/win-x64/` 加载 6 个 DLL 并校验导出主版本与 `meow_audio_wasapi_abi_version()` / `meow_audio_wasapi_build_identity()`；`DebugLog.IsEnabled` 开启时经 `av_log_format_line` 注册脱敏 FFmpeg 日志回调写入 `DebugCategories.MusicPlayback`，非 `--debug` 保持 `AV_LOG_QUIET`。FFmpeg 共享库采用 LGPL 2.1-or-later，来源、许可正文、附加声明及工具链运行库条款统一见[许可来源说明](../../LICENSES/NOTICE.md)。
- `AudioDecoder` 保持 FFmpeg 默认 `error_recognition = 0` / `err_recognition = 0` 容错解码：解封装或解码遇到坏包返回 `AVERROR_INVALIDDATA` 时跳过坏包继续读至 `AVERROR_EOF`（带单流连续无进展上限，零有效帧仍失败）；真实 I/O 错误、取消中断与参数非法按失败语义如实暴露。

## 输入与安全边界

跨 origin 重定向时移除请求凭据，避免将来源凭据转发到新 origin（``）。断连恢复采用有界重连，不无限重试。

- 本地 URI 只由原生打开为只读文件租约；缓存与授权文件直接转移 `INativeMediaReadLease`，具体约束见[读取租约](scoped-media-resources.md#音乐读取租约)。`GrowingStream` 实现 `ICancellableMediaReadStream`（基于 `ManualResetEventSlim` + `WaitHandle.WaitAny` + `RandomAccess.Read`），由 `AudioDecoderInput` 直接零拷贝同步读取，零额外 CTS 与 `byte[]` 分配。
- HTTP(S) 经 `NativeAvioHttpTransport`（单流 AVIO `Open`/`Read`/`Seek`，无多句柄字典、无 `_abortVersion`），请求头统一经 `NativeHttpMediaPolicy.NormalizeHeaders` / `ValidateRequest` 校验 RFC 9110 `tchar` 头名、拒绝非法控制字符并按确定性顺序归一化覆盖大小写/同名重复头、剥离传输层自管头。
- 非播放撤权不打断正在播放的音频输出；活动渐进流脱离索引并继续供流后回收。撤销和取消先中断读取令牌并关闭 HTTP 请求、解除读取阻塞，再等待解码与输出线程退出，最后在 `AudioDecoderInput.Dispose()` 中释放 `INativeMediaReadLease`；暂停不豁免授权撤销，拒绝接收的 read lease 也必须释放。
- 每次打开/切歌在非 UI 串行执行器上先取消当前会话单一 `CancellationTokenSource` 并等待旧会话物理排空后再起新会话；阻塞式打开、Seek 与释放运行在会话专属可取消后台工作器上。

## 原生 WASAPI 渲染、时钟与生命周期

- `meowfilm_audio_wasapi.dll` 在非托管堆以 `_aligned_malloc` 一次性分配 48 kHz 双声道 float SPSC 环缓冲（`96000` 帧 = `768,000 B`，彻底脱离 .NET 托管堆与 LOH），并在独立 MMCSS `"Audio"` 实时线程上以 `WAVEFORMATEXTENSIBLE`（`48000 Hz`、`2 ch`、IEEE float）配合 `AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY`（`160 ms` 缓冲）驱动共享模式 `IAudioClient`；同时暴露 `meow_audio_output_flush` 控制命令，在渲染线程执行 `IAudioClient::Stop` + `IAudioClient::Reset`，清空 SPSC 环读写指针、提交标记、媒体位置、EOF 与首帧状态并同步复位渲染线程边缘追踪状态至 `PAUSED`。
- 实时渲染线程严禁加互斥锁、分配内存、访问 CLR 对象或 reverse-P/Invoke 回调托管委托：缓冲不足时补零静音、累加原子 `underrun_count` / `last_underrun_unix_ms` 与静音帧补偿，并用同线程 `IAudioClock::GetPosition` 扣除静音帧后写入原子状态槽；仅在 `state`、`is_buffering` 或 `first_frame_rendered` 发生边缘变化时通过 Win32 `SetEvent` 唤醒托管监控。
- `NativeAudioPlayback` 不持有 `OwnerDispatcher`、STA 断言、`200ms` 内部定时器、`INotifyPropertyChanged`、`OwnerId` 或 `generation` 票据：低频状态变化通过 `StateChanged`、`Started`、`Ended`、`Failed` 事件通知（业务层按需封送回 UI 线程），高频 `PositionSeconds`、`BufferedSeconds`、`UnderrunCount` 通过 `meow_audio_output_get_status` 原子无锁只读；提供 `StopImmediateForProcessExit()` 供正常退出毫秒级止声。
- 0.5–3.0 倍速中，1 倍完全旁路 `AVFilterGraph`，其余倍率经单次 `Reconfigure` 拆成两个参数为倍率平方根的 `atempo` 滤镜；切歌保持用户当前倍速，不重置回 `1.0x`。健康输出会话下的 Seek 与倍速切换通过 `AudioOutputSession.FlushAndReconfigureAsync` 就地复用同一 WASAPI `IAudioClient`、COM 渲染线程与生产线程（生产线程在 EOF 后等待 flush/dispose 信号驻留而不退出）：挂起生产循环→调用 `meow_audio_output_flush`→原地由解码器 Seek（变速保留当前逻辑位置 Seek 以防丢失超前缓冲并保持时钟基准精确，同时通过 `swr_init` 复用 `SwrContext` 且仅非 `1.0x` 时重建 `AVFilterGraph`）→复位等待器并唤醒生产预缓冲。不健康会话（`DRAINED`、`DEVICE_INVALIDATED`、`FAILED` 或 `flush` 返回错误）与设备热插拔一律回退销毁并完整重建 `AudioOutputSession`。换源在独立候选 decoder 上静默准备：`PrepareHandoffAsync`／`PrepareReadHandoffAsync` 仅在状态登记、旧候选抢占与结果挂载时短持串行锁，远端打开与解码探测在锁外可取消执行，不阻塞当前流的暂停、恢复、Seek、倍速与设备切换；`CommitHandoffAsync` 读取 donor 位置并直接 seek／prime，就绪后停止旧输出、原子交换会话并启动新输出；候选失败或被新准备／停止／关闭抢占时只取消并排空候选。初次打开在输出启动前读取最新暂停意图，准备期间先暂停后恢复不会被粘性暂停快照锁住。解码时长在首次输出及交接前由业务层核准（本地文件不套用跨平台时长匹配）；交接提交前旧渐进输入保持可读，交换后后台释放，释放异常在排空时汇总上报。具体交接与恢复预算见[准备与交接](music-sources-playback.md#准备与交接)。
- `AudioEndpointMonitor` 封装原生 `IMMDeviceEnumerator` + `IMMNotificationClient`（`eRender` + `eMultimedia`），在设备变更或拔插时向音频串行执行器投递通知并对比 `ActiveDeviceId` 强制完整重建 `AudioOutputSession`；全部输出设备移除时保留曲目并暂停上报 `MEDIA_AUDIO_DEVICE_UNAVAILABLE`。`audio.kernel` 调试租约按需实时采样输出状态与欠载统计。

Seek 与倍速重配置期间，`IsPlaying` 保持逻辑播放状态，`IsReconfiguring` 表示输出暂时重配置，`IsClockAdvancing` 仅在输出实际推进且不缓冲时为真；位置在重配置期间保持目标位置。共享模式 WASAPI 在 EOF 且环缓冲为空时停止提交新帧，待硬件 padding 自然排干后标记结束；最后一批帧以相同帧数调用 `GetBuffer` 与 `ReleaseBuffer`，不补尾部静音。

## 完整文件缓存提交

`MusicAudioFileCache` 的完整文件下载使用 `MeowFilm.Core.Media.NativeHttpMediaTransfer.CopyCompleteAsync`，独立实现 10 跳重定向透传规范化请求头、自适应清单 Content-Type 与前 512 字节嗅探拒绝、截短 `206` 续段与总长度一致性检查。

完整字节下载完成且播放确认后，缓存落盘直接复用实时播放期 `AudioDecoder` 已解析的 `AudioStreamInfo` 与有效时长进行音质分类并原子提交 `.part -> .audio`，不再二次打开或重复解码文件；若已落盘缓存文件在后续打开或播放期触发真实解码损坏，由业务层物理淘汰坏文件并回退在线选源。音频与图片的缓存所有权见[音乐总览](music.md#歌词元数据与桌面窗口)。
