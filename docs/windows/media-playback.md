# Windows 原生媒体实现

音乐由独立的 `MeowFilm.Audio` 持有；电影由 `MeowFilm.Media.FilmPlayback` 持有。两个 owner 经既有 `AppPlaybackCoordinator` 互斥取得音视频准入，电影不借用音乐 PCM 或时钟。Node 持有影视业务会话和地址解析；Windows 客户端对 `play.resolve` 返回的标准 `play` 包进行内核播放，见[运行器影视契约](../runtime/film-playback.md)。本文记录 Windows 媒体实现方向；构建、渲染和真流验收须分别取得证据。

## 内核与构建

- Windows 电影内核锁定 mpv/libmpv 0.42.0，公开 C ABI 通过 `MpvNative` 调用。`MpvD3D11Renderer` 使用 D3D11 render API，将画面交给现有 WinUI `SwapChainPanel` 合成树；不启动外部 mpv 进程或 child-HWND 播放窗口。
- `apps/windows/native/MpvKernel/mpv-kernel.lock.json` 固定 mpv、FFmpeg 8.1.2、libplacebo、libass、dav1d、shaderc/SPIR-V 工具链及各源码归档、树和许可证身份。`scripts/windows/prepare-mpv-kernel.mjs` 检查锁定输入，`build-mpv-kernel.ps1` 驱动固定依赖和 libmpv 构建；`MeowFilm.Media.csproj` 将 `libmpv-2.dll`、生成身份与构建回执纳入应用输出。
- 该内核不属于 Node 载荷，不替换独立音乐内核。静态与打包检查见 `npm run verify`、`node scripts/windows/verify-projects.mjs` 和完整 `build-windows.ps1`；Windows 原生依赖与许可闭包以锁及实际 build receipt 为准。

## 播放输入与生命周期

`FilmPlaybackSession` 对运行器发起 `play.resolve`，收到 occurrence、候选、resume position、来源资料及 Cat 标准 `play` 包后，将地址按原顺序交给 `FilmPlayback`。`PlayPayloadResolver` 接受字符串 URL、URL 数组、`[label,url,...]` 数组、`{label|name,url}` 单对象或对象数组，并合并 `header`／`headers` 为媒体请求头。非 ClearKey DRM 且没有本地 `/cenc/` 清洗候选时直接返回 `MEDIA_DRM_UNSUPPORTED`；ClearKey 的首候选已是本地 `/cenc/.../stream.mp4` 明文流时移除后续 `raw` 密文候选。libmpv 原生完成 HTTP(S)、清单和媒体读取，不经过通用媒体代理。智能模式只在播放包的全部地址耗尽后以运行器 `candidateId` 发起新的智能 `play.resolve`；直接指定文件失败时保留该目标和真实错误，等待用户重试或显式换源，不自动跨源播放。跨集及换源后，`FilmPlaybackSession` 将当前 rate 和 aspect 重设到新内核 occurrence。候选解析和实际播放顺序仍须通过真实流验收确认。

`FilmPlayback` 为当前原生 occurrence 持有 libmpv handle、D3D11 render context 与帧事件循环。候选加载时保持暂停和静音；视频首帧成功 present 后取得 App 输出切换准入，应用解析快照中当前 occurrence 的暂停状态，再发布 `HasOutput`。准入只串行化切换提交；后续其他媒体取得准入前，协调器先停止并排空当前输出。`play.progress` 将真实位置、时长和暂停状态报告到 Node。页面携带当前 `occurrenceId` 调用 `play.block`；运行器以 `{blocked:true,snapshot}` 回执确认屏蔽，客户端随后按原失败 `candidateId` 请求智能换源。`play.chapters` 使用同一 occurrence，底层章节通过 libmpv 的 typed `mpv_node` 读取。停止、候选替换与关闭先取消并唤醒事件线程，等待其结束后释放 render context 和 mpv handle。

音乐与电影共用 scope 身份类型，但这不授予跨域读取、运行器来源权限或音乐输入权限。影视直接使用运行器播放地址和请求头，不经媒体字节桥接；音乐仍保留 `MeowFilm.Core.Media` 中它实际使用的输入与读取能力。

## D3D11 与画面输出

`FilmVideoSurface` 是承载 `SwapChainPanel` 与控制 Overlay 的 WinUI Grid。SwapChain 绑定、解绑与尺寸查询在 UI dispatcher 上执行；D3D11 render／present 在其专用线程执行，并以设备 multithread protection 同步 libmpv 和 GPU 调用。窗口尺寸、composition scale、跨屏和 DPI 变化触发缓冲目标重建。创建、调整、跨线程 resize 及关闭的 COM 生命周期仍需以 C# 编译与真实窗口运行为准。

按当前显示器高级颜色状态选择输出格式：启用 HDR 的显示器使用 FP16 scRGB SwapChain；SDR 显示器使用 BGRA8，并由 `libmpv`／`libplacebo` 输出映射。实现不请求开启 Windows HDR；实际色彩空间支持、HDR 观感、视频尺寸和 present 连续性还需在真实设备与媒体上确认。构建或静态检查不证明物理显示输出正确。

## 控制与诊断

媒体 owner 提供暂停、seek、倍速、画面比例、音量、视频／音频／字幕轨选择、章节读取、缓冲位置、输出观察和 mpv 诊断。`FilmPlaybackSession` 将低频业务 snapshot 与高频原生进度分开；页面按稳定 occurrence 和候选回执增量更新 controls。统一 `--debug` 播放诊断报告 renderer frame/drop 计数、demux cache、HDR 路径及有限错误码，不将上游 URL、headers 或 DRM key 添加到应用日志之外的业务快照。
