# Windows 原生媒体输入归属

Windows 影视不在业务会话协议中传递媒体租约或媒体字节。`FilmPlayback` 直接消费运行器 `play.resolve` 返回的标准 `play` 包和 `header`／`headers`；内部 libmpv handle 与 D3D11 renderer 由 `FilmPlayback` 生命周期持有，当前 Node occurrence 仅标识业务会话里的播放输入。音乐的不可变 read lease 仍由独立音频 owner 接管，见[音乐读取租约](music-audio-core.md#输入与安全边界)。

## 电影 occurrence 与释放

- `FilmPlaybackSession` 当前输入记录只绑定运行器返回的 `occurrenceId`、`candidateId` 与来源资料；播放包中的多个 URL 由 `PlayPayloadResolver` 转为输入候选，并交 `FilmPlayback` 按序调用本地 libmpv owner。
- 准确 `occurrenceId` 用于 `play.progress`、`play.block` 和 `play.chapters`，过期 occurrence 由运行器拒绝。它不是 URL 或内核 handle 的公开身份。
- `session.release` 只保留或排空 Node 业务会话。停止／切换／关闭时，客户端取消并等待当前 libmpv handle、render thread、SwapChain 引用及原生事件循环退出，原生资源由 `FilmPlayback` 自行释放。

## 音乐读取租约

音乐输入继续通过 Core 的 `INativeMediaReadLease` 表达只读、可定位字节流及读取撤权；其实际生命周期、打开与关闭由 `NativeAudioPlayback` owner 管理。该音乐能力不授权电影会话使用 read lease、resource receipt 或运行器媒体释放 API。
