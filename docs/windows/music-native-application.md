# Windows 原生音乐应用边界

## 作用与装配

`MusicNativeApplication` 位于 `Music/Composition/`，是稳定领域服务的薄层容器。它借用 App 的永久库、缓存库 `IStorageDatabase` 和 `IRuntimeClient`，不拥有数据库或播放内核。`MusicCapability` 持有该容器，并装配页面、播放与推荐协调器。

永久数据由七个聚焦的异步服务拥有：

| 属性 | 服务 | 责任 |
| --- | --- | --- |
| `Songs` | `MusicSongService` | 永久歌曲、录音来源与资料采用 |
| `Collections` | `MusicCollectionService` | 收藏、歌单、网络引用与同步关系 |
| `Queue` | `MusicQueueService` | 队列 occurrence、推荐会话与 checkpoint |
| `History` | `MusicHistoryService` | 播放历史及历史歌单 |
| `Preferences` | `MusicPreferencesService` | 搜索、音质、元数据、外观及上报等设置 |
| `Exclusions` | `MusicExclusionService` | 持久错源排除 |
| `LocalLyrics` | `MusicLocalLyricsService` | 本地歌词与通用时间轴 |

服务直接使用共享数据库的异步快照和事务通道，按所需关系读取，按领域 revision CAS 提交；不建立统一曲库门锁。关系与写入语义见[原生音乐状态](music-native-library.md)。

## 其他领域资源

容器公开 `Accounts`、`Scripts`、`Feedback` 和 `LibrarySync`，分别由 `MusicAccountOwner`、`MusicScriptOwner`、`MusicFeedbackService`、`MusicLibrarySyncService` 承担。内部装配唯一 `MusicPlatformClient`、`MusicPlatformCatalog`、`MusicNativeCatalogOwner`、`MusicVipPageOwner`、`MusicSearchCoordinator`、`NativeMusicSearchDiscovery`、`MusicSongMatcher`、`MusicSourceCache`、`MusicLyricsCache` 与 `MusicLyricApplication`。

平台客户端绑定同一账号 owner。平台 HTTP、认证、私有响应转换及匿名协议状态归 Node；永久歌曲、队列、账号保存、偏好和原生播放归 .NET。共同边界见[平台请求](../common/music/platform-client-context.md)。

`MusicCapability` 装配 `MusicPlaybackCoordinator`、`MusicPlayIntent`、`MusicQueueProjection`、`MusicRecommendationCoordinator`、`MusicLyricCoordinator` 和页面控制器。推荐协调器直接借用歌曲、队列与账号服务，通过 `IMusicPlayIntent` 交接播放；不属于领域容器内部的推荐 API。App 注入唯一全局 `ArtworkService`，其缓存与歌词、音频缓存分离。

## 初始化与账号变化

`InitializeAsync` 初始化反馈待发状态、歌曲匹配状态，再启动曲库同步调度；构造本身不主动读取平台。

账号变化依次通知反馈、同步、目录、搜索、发现与匹配服务，再发布 `AccountSessionChanged`。每个真实平台请求捕获它实际使用的账号会话；旧认证失败只能撤销精确旧会话，不能撤销并发登录的新账号。

普通页面隐藏、换词与切源停止后续短请求，已派发短请求自然完成，并按当前资源身份决定缓存与展示；长连接的释放边界见[播放会话](../common/music/playback-sessions.md)。

## 关闭与释放

`PrepareShutdownAsync` 复用同一准备任务，停止同步、反馈、搜索、脚本及 VIP 工作，再排空匹配、歌词、平台和两个数据库的已受理操作。调用方停止等待不终止该共同准备任务。

`AbortAsync` 与 `DisposeAsync` 复用释放任务，在准备结束后退订账号通知并释放容器拥有的服务、协议与缓存资源；App 数据库始终由 App 释放。`MusicCapability` 负责先收束其页面、推荐和播放协调关系。正常整进程退出使用[App 生命周期](app-runtime.md)的退出边界。

## 数据格式

音乐沿用 App 的 `aggregate` 数据身份，永久关系与可重建缓存物理分库。内部状态使用当前 schema 1 的强类型 SQLite 关系，不保存整份业务 JSON，不探测或迁移旧格式；用户显式文件交换遵循独立契约。凭据使用明文类型字段，脚本私有运行产物仍由公共脚本模块隔离。
