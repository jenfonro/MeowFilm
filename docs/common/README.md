# 共同契约

本目录记录跨端一致的业务含义、请求时机、身份、权限和完成语义，不统一界面技术栈、目录名、类型名或底层实现。文档总索引见[文档](../README.md)。

## 契约索引

| 范围 | 文档 | 维护内容 |
| --- | --- | --- |
| 架构与设计理念 | [架构与工程设计理念](design-philosophy.md) | 双原生与共享运行器分工、双库单一事实源、三层异步生命周期、媒体播放与 UI 投影准则 |
| 构建依赖 | [依赖缓存](dependency-cache.md) | 共享下载、已验证依赖成品、工具缓存与工作副本私有状态 |
| 校验与失败 | [拒绝条件与数据消费边界](validation-boundaries.md) | 构建／启动边界、按实际字段消费、覆盖旧值、错误传播及验证审查准则 |
| 业务页面 | [页面数据请求](pages/data-requests.md) | 展示数据复用、资源完整性、用户动作、展示／执行生命周期与读取恢复 |
| 共享存储与设置 | [共享 SQLite 存储契约](settings-storage.md) | 双库关系模型、owner、事务、故障边界、离线设置与运行器通知 |
| 多端同步与共享 | [多后端多端同步与多用户共享](sync-multiuser.md) | HTTP v1 / OpenList / WebDAV 三后端契约、权限隔离、脏指针出箱、业务触发与迁移锁 |
| 影视搜索与身份 | [搜索与播放交接](film/search.md) | 双端入口、稳定业务定位、参考整合规则、来源分页、稳定追加和活跃数据交接 |
| 影视播放与协议分层 | [影视播放架构与会话协议](film/playback.md) | 流规整与内核职责边界、`libmpv` 清洗基准、标准猫源与业务会话两层解耦及单次 `play.resolve` 契约 |
| 小说阅读 | [小说业务与阅读](novel/reading.md) | 来源与书籍身份、搜索／书架／历史、净化、阅读锚点、换源及资源生命周期 |
| 音乐平台 | [平台请求与上下文](music/platform-client-context.md) | 共同 Node 配方、参数／字段消费、匿名连续性、账号交接及保留边界 |
| 音乐账号 | [账号导入与导出](music/account-transfer.md) | 双端明文文件、凭据与设备关联、批次冲突选择和验证后保存 |
| 音乐播放 | [歌曲资料与智能播放](music/smart-playback.md) | 永久歌曲身份、来源唯一归属、逐记录事务、引用队列、来源发现及选源 |
| 音乐展示资源 | [共享图片与展示资源](music/presentation-resources.md) | 首页快照、封面引用、独立 URL 图片缓存、冷热读取及清理隔离 |
| 音乐设置 | [保存回执与未知结果](music/settings-receipts.md) | 提交后关页、稳定 owner 提示、后续同项成功及范围隔离 |
| 音乐队列 | [播放来源与自动续播](music/playback-sessions.md) | 全局循环、来源会话、候选与插队、续取、恢复和入口资格 |
| 音乐歌单 | [所有权与订阅关系](music/playlist-ownership.md) | 自管内容、网络引用、平台订阅及同步隔离 |
| 播放反馈 | [真实播放反馈](music/playback-feedback.md) | 共用事实、平台准入、计量、来源归属、结束与安全待发 |
| 音乐核对 | [逐端自查](music/self-check.md) | 调用链归属、请求分类边界与跨端一致性核对项，不另定义业务规则 |
| 来源宿主能力 | [capability ABI](../runtime/source-capability-abi.md) | HTTP、Cookie、存储、编码、加解密、Web 交互和虚拟路由的跨平台语义 |
| Debug 模式与调试接口 | [跨端 Debug 模式与调试接口](debug-mode.md) | 运行期 `--debug` 开关、Node 握手透传、16 类结构化日志与不脱敏 `$blob` 外置、本地 Control API、底层诊断与跨端 CLI 契约 |

每项共同规则在对应职责文件中维护；端侧文档引用该文件，保留具体 API、协议字段、系统生命周期、存储格式、预算数值与平台差异。

## 端侧实现与代码落点索引

| 领域 | Windows 代码与实现说明 | iOS 代码与实现说明 | 共用运行器与共享包 |
| --- | --- | --- | --- |
| 应用装配与外壳 | `apps/windows/{app,src/MeowFilm.AppHost,src/MeowFilm.Desktop}`（[结构](../windows/app-structure.md)、[桌面壳](../windows/desktop-shell.md)、[公共图像](../windows/artwork.md)） | `apps/ios/{Application,Composition,Navigation,Presentation}`、`native/MeowKit/Sources/MeowUI`（[架构与职责](../ios/architecture.md)） | `apps/runtime/{entry,bootstrap,channel-bootstrap}.mjs`、`apps/{windows,ios}/runtime/`（[脚本运行时](../runtime/script-runtime.md)、[Windows 启动](../windows/app-runtime.md)） |
| 存储、设置与账号 | `apps/windows/src/MeowFilm.Platform/{Storage,Files}`、`MeowFilm.Capabilities/Shared`（[本地存储](../windows/protected-storage.md)、[原生设置](../common/settings-storage.md)） | `native/MeowKit/Sources/MeowStorage`（[本地存储](../ios/storage.md)）；音乐账号凭据与会话归下列音乐模块 `MeowMusicPlatform` | `packages/storage/{schema,generated,src,native}` |
| 多端同步与多用户共享 | `apps/windows/{app,src/MeowFilm.Core/Runtime,src/MeowFilm.Desktop/Sync}` | `apps/ios/{Composition,Navigation}`、`native/MeowKit/Sources/MeowRuntime` | `apps/runtime/modules/sync.mjs`、`packages/sync-runtime`（[同步契约](sync-multiuser.md)） |
| 音乐 | `apps/windows/src/MeowFilm.Capabilities/Music`、`MeowFilm.Audio`（[音乐模块](../windows/music.md)、[账号与同步](../windows/music-accounts-sync.md)、[音源与播放](../windows/music-sources-playback.md)、[推荐](../windows/music-recommendations.md)、[音乐核心](../windows/music-audio-core.md)） | `native/MeowKit/Sources/{MeowMusicFeature,MeowMusicNativeService,MeowMusicPlatform,MeowAudio}`、`native/AudioKernel`（[音乐能力](../ios/music.md)、[音源管理](../ios/music-sources.md)、[音乐核心](../ios/music-audio-core.md)、[推荐](../ios/music-recommendations.md)） | `apps/runtime/modules/{music-platform,music-script,netease-token}.mjs`、`packages/{music-platform,netease-token,script-host}`（[音乐平台](../runtime/music-platform.md)、[LX 音源](../runtime/music-script-runtime.md)、[网易 token](../runtime/netease-token.md)） |
| 影视与网盘 | `apps/windows/src/MeowFilm.Capabilities/{Film,Pan,Search,History}`（[首页](../windows/film-home.md)、[搜索](../windows/film-search.md)、[播放页](../windows/film-playback.md)、[设置与来源](../windows/film-settings.md)） | `native/MeowKit/Sources/MeowFilmFeature`（[首页与播放](../ios/film.md)、[搜索](../ios/film-search.md)、[设置与来源](../ios/film-settings.md)） | `apps/runtime/modules/{film-playback,cat-script,pan-runtime,metadata-data}.mjs`、`packages/{film-playback,film-rules,film-search,pan-runtime}`（[影视会话](../runtime/film-playback.md)、[CatNode](../runtime/cat-script-runtime.md)、[网盘](../runtime/pan-runtime.md)、[元数据](../runtime/metadata-data.md)） |
| 小说 | `apps/windows/src/MeowFilm.Capabilities/Novel`（[小说与阅读器](../windows/novel.md)） | `native/MeowKit/Sources/MeowNovelFeature`（[小说与阅读器](../ios/novel.md)） | `apps/runtime/modules/{source-runtime,source-library,source-rules,source-web}.mjs`、`packages/{source-runtime,novel-rules,script-host}`（[书源契约](../runtime/reader-source-runtime.md)、[书源仓库](../runtime/source-library.md)） |
| 视频内核与系统媒体 | `apps/windows/src/{MeowFilm.Media,MeowFilm.SystemMedia}`（[原生媒体播放](../windows/media-playback.md)、[原生媒体输入归属](../windows/scoped-media-resources.md)、[系统媒体](../windows/system-media.md)） | `native/{KSPlayer,AetherKernel}`、`native/MeowKit/Sources/{MeowPlayback,MeowPlaybackVideo}`（[系统媒体](../ios/system-media.md)） | `packages/runtime-bridge`（[Runtime bridge](../runtime/runtime-bridge.md) 媒体清单与受控流） |
| Debug 与底层诊断 | `apps/windows/src/{MeowFilm.Core/Debug,MeowFilm.Platform/Debug,MeowFilm.Desktop/Shell/Debug}`（[Windows Debug](../windows/debug-mode.md)） | `apps/ios/Debug`、`native/MeowKit/Sources/MeowDebug`（[iOS Debug](../ios/debug-mode.md)） | `apps/runtime/debug.mjs`、`scripts/debug.mjs`（[共同 Debug 契约](debug-mode.md)） |

## 共同契约与端侧事实边界

共同契约定义跨端一致的目标行为，不替代各端现行实现说明。尚未落地的设计不得写成现有类型、namespace、存储成员或已完成能力；平台差异与未落地项由对应端侧文档说明。

修改共同契约时，须同步更新受影响端的文档与消费者；行为缺口不得通过把错误改为空结果掩盖。
