# 文档

## 系统架构全景

meowfilm 由两端原生应用和同机内嵌的共享 Node 运行器组成。原生端拥有界面、用户资产、播放输出和系统媒体会话；运行器拥有外部协议、脚本执行、纯规则计算与媒体流规整。两者按 owner 职责访问同一对 SQLite 数据库，原生播放协调器将解析后的媒体交给独立音视频内核。

```mermaid
flowchart TD
    IOS["iOS 原生 UI 与外壳 (UIKit + MeowKit)"]
    WIN["Windows 原生 UI 与外壳 (WinUI 3 + MeowFilm.*)"]
    DATA["永久数据 SQLite (meowfilm-data.sqlite3)"]
    CACHE["可重建缓存 SQLite (meowfilm-cache.sqlite3)"]
    RUNTIME["内嵌共享 Node 运行器 (10 模块)"]
    SCRIPTS["脚本执行 (QuickJS-NG 0.18.0 / Cat Worker 沙箱)"]
    IKERNEL["iOS 输出内核 (AudioKernel / KSPlayer / AetherKernel)"]
    WKERNEL["Windows 输出内核 (AudioKernel / MpvKernel)"]
    IOS <--> DATA
    IOS <--> CACHE
    WIN <--> DATA
    WIN <--> CACHE
    RUNTIME <--> DATA
    RUNTIME <--> CACHE
    IOS <--> RUNTIME
    WIN <--> RUNTIME
    RUNTIME --> SCRIPTS
    IOS --> IKERNEL
    WIN --> WKERNEL
```

图中的双库分别存在于各端自己的应用数据根，不是跨设备共享文件。运行器返回媒体地址或受控本地流，由原生端管理输出生命周期；运行器不直接拥有音视频设备。

## 文档分层导读

| 文档层 | 定位 | 阅读入口 |
| --- | --- | --- |
| `common/` | 跨端唯一共同契约：业务身份、所有权、异步生命周期与播放规则 | 首先阅读[架构与工程设计理念](common/design-philosophy.md)，再按[共同契约索引](common/README.md)进入业务契约 |
| `runtime/` | 共享运行器、脚本宿主与共享包的协议和资源边界 | [公共核心与平台边界](runtime/script-runtime.md)、[Runtime HTTP](runtime/runtime-bridge.md) |
| `ios/` | iOS 架构装配、UIKit 呈现、存储实现事实与平台差异 | [架构与模块职责](ios/architecture.md)、[本地存储](ios/storage.md) |
| `windows/` | Windows 架构装配、WinUI 呈现、存储实现事实与平台差异 | [App 结构与能力划分](windows/app-structure.md)、[本地存储](windows/protected-storage.md) |

- [第三方许可](licenses.md)

## 共同契约

- [架构与工程设计理念](common/design-philosophy.md)
- [共同契约索引](common/README.md) — 按页面、设置存储、多端同步、音乐平台和验证职责维护，端侧 API、存储与实现差异仍在各端文档。
- [多后端多端同步与多用户共享](common/sync-multiuser.md) — HTTP v1 / OpenList / WebDAV 三后端契约、共享权限边界、脏指针出箱触发与安全迁移状态机。
- [跨端 Debug 模式与调试接口](common/debug-mode.md) — Windows、iOS 与共用 Node 运行时的运行期 `--debug` 开关、分类日志、本地 Control API、底层诊断与跨端 CLI 共同契约。

## 共用脚本运行时

- [公共核心与平台边界](runtime/script-runtime.md)
- [原始 LX 音源契约 music.script.v3](runtime/music-script-runtime.md)
- [CatNode 脚本契约 cat.script.v2](runtime/cat-script-runtime.md)
- [Reader 书源契约 source.runtime.v2](runtime/reader-source-runtime.md)
- [小说书源仓库、图片与交互](runtime/source-library.md)
- [来源 capability ABI（共同契约唯一来源）](runtime/source-capability-abi.md)
- [Runtime bridge](runtime/runtime-bridge.md)
- [TMDB／豆瓣只读数据、持久设置与图片流](runtime/metadata-data.md)
- [网易订阅实时 token](runtime/netease-token.md)
- [共同音乐平台请求 music.platform.v1](runtime/music-platform.md)
- [内置网盘能力 pan.runtime.v1](runtime/pan-runtime.md)
- [本地影视会话、智能匹配与媒体流 film.playback.v1](runtime/film-playback.md)
- [外部 LX、CatNode 与 Reader／CatVod 来源动态验收](runtime/source-acceptance.md)

## iOS

- [架构与模块职责](ios/architecture.md)
- [音乐能力与统一音源管理](ios/music.md)
- [音源管理与选源](ios/music-sources.md)
- [独立音乐核心](ios/music-audio-core.md)
- [系统媒体、锁屏歌词与耳机控制](ios/system-media.md)
- [网易云漫游、心动与队列推荐](ios/music-recommendations.md)
- [影视首页、详情与原生播放](ios/film.md)
- [影视设置、播放器控制与来源管理](ios/film-settings.md)
- [影视搜索](ios/film-search.md)
- [小说、书架与原生阅读器](ios/novel.md)
- [本地存储](ios/storage.md)
- [Debug 模式与调试接口](ios/debug-mode.md)
- [构建、发布与安装](ios/release.md)

## Windows

### 架构

- [App 结构与能力划分](windows/app-structure.md)
- [Debug 模式实现说明](windows/debug-mode.md)
- [桌面壳](windows/desktop-shell.md)
- [影视首页](windows/film-home.md)
- [影视播放页](windows/film-playback.md)
- [影视设置、客户端规则与来源管理](windows/film-settings.md)
- [影视搜索](windows/film-search.md)
- [小说、书架与原生阅读器](windows/novel.md)
- [本地 SQLite 与资源存储](windows/protected-storage.md)
- [原生设置与运行器消费](common/settings-storage.md)
- [公共图像](windows/artwork.md)
- [系统媒体会话](windows/system-media.md)

### 媒体

- [原生媒体播放](windows/media-playback.md)
- [原生媒体输入归属](windows/scoped-media-resources.md)
- [本地媒体文件授权](windows/granted-media-files.md)
- [选择文件快照](windows/selected-files.md)

### 音乐

- [音乐模块、目录、搜索、曲库与呈现](windows/music.md)
- [账号、平台上下文、同步与播放反馈](windows/music-accounts-sync.md)
- [音源、选源、缓存与播放恢复](windows/music-sources-playback.md)
- [首页推荐与持续推荐会话](windows/music-recommendations.md)
- [独立音乐核心](windows/music-audio-core.md)

### 脚本运行时

- [启动与命名管道](windows/app-runtime.md)
- [脚本连接恢复](windows/runtime-recovery.md)

### 打包

- [应用构建、安装与卸载](windows/runtime-packaging.md)
