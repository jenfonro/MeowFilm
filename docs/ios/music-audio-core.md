# 独立音乐核心

歌曲、取址、账号、引用队列、歌词和缓存策略仍归既有原生音乐 owner；共同业务语义见[播放来源与自动续播](../common/music/playback-sessions.md)。系统音频会话、后台声明和唯一 NowPlaying／远程命令 owner 见[系统媒体控制](system-media.md)。

## 依赖与数据流

音乐解码依赖链为 `MeowMusicFeature → MeowPlayback → MeowAudio → CMeowAudioKernel`；音乐目标的依赖闭包不包含 `MeowPlaybackVideo` 或 `KSPlayer`。应用显式注入 `makePlaybackVideoDecoder`，视频经 `MeowPlaybackVideo → KSPlayer`（或可选 `MeowAetherKernel`）使用现行核心，不共享音乐解码器或输出图。

音乐播放链为：

```text
受控本地文件 / PlaybackByteSource / HTTP / scoped HLS
→ custom AVIO → FFmpeg 音频解码与 swresample
→ 48 kHz 双声道 float PCM
→ 无锁 planar float SPSC 环形缓冲 → AVAudioSourceNode → AVAudioUnitTimePitch → AVAudioEngine mixer / 系统输出
```

`AudioDecoder` 是独立串行 worker，AVIO 块大小为 64 KiB，网络与解码不在主线程或实时 render callback 上执行；`meow_audio_set_log_callback` 仅在 `--debug` 时显式注册脱敏日志回调。C ABI `meow_audio_decoder_read` 直接输出 48 kHz 非交织双声道 float PCM（planar `left`/`right`），由后台 `actor AudioPlaybackSession` 写入预分配无锁 planar float SPSC 环形缓冲并驱动 `AVAudioSourceNode` 实时渲染（实时音频线程零锁、零 ARC、零堆分配）。`AVAudioUnitTimePitch` 在 0.5…3 倍速度内调整速率且不改变音调；媒体进度由原子渲染帧计数精确推进，不以墙钟伪造播放。音量属于原生输出图。

`native/AudioKernel` 按[构建与发布](release.md)锁定 FFmpeg 9.0.1 音频闭包。四个静态库在独立动态 framework 内隐藏上游符号，仅导出项目 C ABI；与现行视频 FFmpeg 8.1.2 共存，不升级视频来规避符号问题。没有 NAudio／WASAPI、AVPlayer 音乐回退或第二套音乐 decoder。


## 输入和准备

- 本地文件在 decoder worker 上读取；业务提供的 `PlaybackByteSource` 保持原顺序下载／读取租约语义。seek 只改变本端读取位置，不移动业务下载位置。
- 所有非 HLS HTTP(S) 音频（无论是否携带请求头）统一经单一流式 `PlaybackHTTPStreamInput` 读取，不再保留逐块 Range 双轨。支持开放式 Range `206`、CDN 分块子范围 `206`（段尾自动续拉）及 `200 OK` 顺序流，采用 O(1) 分块 FIFO 队列、缓冲命中快速 seek、单缓冲水位回压（256 KiB 暂停 / 128 KiB 恢复）、总长度一致性校验与惰性 `URLSession` 初始化；只有真实 `206` 响应允许 seek。非 HLS 与 HLS 响应均仅拒收 `text/html` 与 `application/json` 错误页（放行 `text/plain` 等音频流）。请求头快照（含 `Referer` 等自定义头）与标准 Basic userinfo 透传到根、重定向与子请求，限制最大跳转次数（10 次），不增加跨源剥头、域名白名单、内网 IP 封禁或全局字节配额。HLS 使用本地环回改写路由，将清单中的分片与密钥映射到本地回环并保留请求头，嵌套打开限制在当前路由根下；带 Range 的 HLS 请求仍严格拒收 `200 OK`（保护 `#EXT-X-BYTERANGE` 语义），同时允许上游 `206` 返回起点对齐的 CDN 子范围响应（按实际区间长度校验并转发）及 `416` 透传可选 `Content-Range`。
- 准备只打开输入、解码信息及第一块 PCM；FFmpeg 解码器在首帧解码与交接阶段导出实测流元信息（`codec`、`lossless`、`bit_depth`、`bitrate`、`sample_rate`、`channels`），用于运行时音质分类与 URL 缓存 `actual_quality` 回填，并以 50 ms（20 Hz）节奏上报播放位置。静音候选、暂停准备和缓存探测都不创建 AVAudioEngine 输出。音频准入成功并且当前播放意图仍有效，才创建并启动输出图。
- 定位能力由当前 decoder 的 seekable 与实际 duration 共同确认。准备前可排队；准备后确认不支持定位时，以 `seekFailed` 单次失败并释放当前媒体，不向 decoder 派发 seek。当前生产只在准备完成时取得时长，仍未知的可定位媒体按既有预算超时，不合成时间范围或声称具备后续时长订阅。
- `PlaybackPreparedReplacement` 保留独立无输出 decoder。定位以真实时间戳裁剪后的首帧为准；交接时长、15 秒预算和 0.25 秒差值政策见[音源管理](music-sources.md)，不是另建策略。
- 输入与 decoder 的失败统一由当前 `PlaybackAudioMedia` 记录；准备／同步／最终提交检查同一错误事实，提交后由该媒体回调当前 controller。

## 取消、恢复与释放

decoder 操作与输入撤权由同一锁核对：取消尚未执行的请求不打断当前执行者，旧取消不能晚到下一次已恢复读取。临时取消实际退出后清除 AVIO 的 error／eof，不丢弃已保留字节。seek 先撤销旧输出 callback、取消并等待 read pump，再定位及准备新 PCM。

输出 callback、准备、seek、配置重建和交接均受当前播放身份与 `attempt` 围栏保护；旧完成不能发布新曲状态，暂停态不会由已排缓冲误报自然结束，失败不再先发伪 buffering。已消费但取消未交付的 PCM 至多保留一块，普通 read 连续恢复，seek／close 清除。解码器保持 FFmpeg 默认容错配置（`error_recognition = 0` / `err_recognition = 0`），不启用 `AV_EF_EXPLODE`，也不因单帧 `AV_FRAME_FLAG_CORRUPT` 或 `decode_error_flags` 终止播放；解码循环遇单个坏包或尾部杂字节（`AVERROR_INVALIDDATA`）时跳过坏包继续读取直至 `AVERROR_EOF`（受单流连续无进展上限保护，首帧零有效 PCM 产出仍返回 `INVALID_MEDIA`）；非有限浮点采样在输出前原地置 `0.0f`，仍保留真实 I/O 错误、取消中断与格式参数非法判定。EOF 要求主 AVIO 与 HLS 嵌套分片 AVIO 均无传输错误，且 codec、重采样器及输出队列都排空，自然结束只交付一次，失败不会伪装为自然结束。自然播完排空后立即暂停 `AVAudioEngine` 并停止进度采样，后台自动切歌过渡期的系统会话保活由协调器统一通过 `transitionOwnership` 持有活跃 `AVAudioSession` 与有界 `UIBackgroundTask` 承担，不再让引擎在曲末空转输出静音。

输出配置重建经 100 ms 去抖，跳过中断态并从实际渲染位置保留并重排尚未消费的 PCM，不重开非 Range 输入；`setPreferredRate` 经 `drivePlayback()` 统一遵守音频激活与输出准入（启动输出前直接核查系统音频会话实际激活态），`cancelSeek` 标记解码器位置脏态以便恢复时重同步。系统中断与媒体服务重置不再调用 `setActive(false)`，由系统会话仅标记失活并决定是否恢复。

输出节点的 sample clock 按每块实际调度的 PCM 区间映射回媒体时间；欠载期间的静音空转不计入音乐进度，也不能令恢复后的 PCM 被误认为已经渲染。

Stop 先同步撤销输入及输出；`AudioDecoder.close()` 严格串行化为 `cancelReads → 串行队列执行 meow_audio_decoder_destroy → input.close()`，消除并发销毁与句柄关闭竞态。播放链路所有对象统一使用 `nonisolated deinit` 与显式主线程生命周期容器，不依赖 `isolated deinit`。协调器在音乐／视频交接前等待退休 owner 排空，已排空的单次释放失败可自动清理而不永久锁死会话。

## 缓存流元信息复用与驱动隔离

音频文件缓存落盘直接复用播放期实时解码器导出的 `AudioMeasuredStreamInfo` 进行纯内存归一化（容器、音质与估算 `decoded_frames`），不再二次打开文件或独立解码至 EOF；不将重采样后的 float 精度冒充源位深。缓存过期清理仅在目录初始化及写路径容量超限时执行，不在 `lookup`／`lookupBest`／`preparePlayback` 读热路径触发；可重建缓存文件封口依赖原子重命名与长度核对而不执行 `fsync`，`readAvailable` 对超过单次读取上限（64 KiB）的请求按上限钳制返回。

`MusicAudioDriver` 以会话所有权 token 隔离状态与进度监听。异步 detach 仅能撤销其所拥有的监听；旧会话的释放晚于新会话 attach 时，不得取消新会话的订阅或进度发布。


### 定位与交接实时状态

定位完成后以内核最新的恢复意图和速率决定是否恢复输出；定位等待可被调用方取消并中断 decoder。`AudioPlaybackSession` 暴露纯派生只读属性 `isAtEnd`（`EOF` 且环形缓冲已排空）；处于 `isAtEnd` 状态的回零或定位失败按既有失败及释放路径终结当前播放（回零失败时将恢复位置置为 `0`），不再回退调用输出启动以避免重复触发自然结束。替换媒体定位在返回和提交前复核同步 deadline，过期准备不得提交；提交时由播放 owner 显式提供最新 autoplay 意图。ownership actor 等待旧 owner teardown 后重新核对当前 owner 与 attempt，只有仍持有的请求才可开始系统媒体会话。
