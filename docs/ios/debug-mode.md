# iOS Debug 模式与调试接口

共同契约、启动参数全集、16 类 JSONL 结构、`$blob` 不脱敏外置规则及 `/debug/v1/*` 全部接口规范以 [跨端 Debug 模式与调试接口](../common/debug-mode.md) 为唯一来源；本文记录 iOS 端显式 Debug 模式的实现边界、启动方式、目录隔离、Control API 端侧差异与底层诊断事实。

## 1. 模块与工程边界

- iOS Debug 支持 `GET /debug/v1/ui/images` 与 `images_settled` 等待，可巡检当前窗口内 Artwork、海报与小说封面加载状态；影视播放面板状态与控制通过 playback `panel` 命令提供；播放内核可通过 `switch_engine` 直控，播放状态包含 `preferredEngine` 与 `switchingEngine`（切换期间为目标内核，否则为 null）。

- **共享基础设施**：`native/MeowKit/Sources/MeowDebug`（零第三方依赖，仅依赖系统框架 `Foundation`、`CryptoKit`、`Network`、`Darwin`；UIKit 辅助代码以 `#if os(iOS)` 隔离以保持 `.macOS("15.0")` 兼容），登记于 `scripts/ios/check-source-scope.py` 的 `SHARED_TARGETS`；不反向依赖任何业务 target，不向音频/音乐依赖闭包引入视频内核依赖。
- **App 宿主装配**：`apps/ios/Debug/` 按职责分层为 `Host/`（`MeowfilmDebugHost.swift`，持有生命周期与诊断宿主）、`Navigation/`（`MeowfilmDebugNavigator.swift`）、`Inspection/`（`MeowfilmDebugInspection.swift`）与 `Actions/`（`MeowfilmDebugActions.swift`），通过 `scripts/ios/generate-ios-project.py` 的 `APPLICATION_DIRECTORIES` 纳入 `Meowfilm.xcodeproj`。
- **生产协议零放宽**：
  - `RuntimeHTTPClient` 生产 `request(...)` / `value(...)` 路径不变；Debug 专用透传位于 `RuntimeDebugBridge.swift`。
  - `SQLiteDatabase` 正常写入与事务契约不变；`storage/query` 位于 `SQLiteDebugQuery.swift`，支持 `db: "data" | "cache"`（默认 `"data"`）双库路由与 `maxRows`（默认 `200`，夹取 `1..5000`），返回统一信封 `{ db, columns, rows: [{ col: val }], rowCount, truncated, durationMs }`（BLOB 统一 raw base64），在独立只读连接（`SQLITE_OPEN_READONLY` + `PRAGMA query_only = ON`）上执行单语句只读查询。
  - `apps/ios/Info.plist` 声明 `NSLocalNetworkUsageDescription` 以支持真机 `--debug-bind 0.0.0.0`；非 Debug 启动不触发本地网络监听与系统弹窗。

## 2. 启动参数与零副作用约束

参数解析在 `MeowfilmAppDelegate.init()` 最前端执行（`DebugLaunchConfiguration.parse(arguments:)`）：

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `--debug` | 关闭 | 唯一总开关；未传入时忽略所有 `--debug-*` 与 `--data-root`，不创建调试目录、不写会话文件、不监听端口、不安装异常钩子 |
| `--debug-port <0..65535>` | `0`（自动分配） | Control Server HTTP/1.1 监听端口 |
| `--debug-bind <addr>` | `127.0.0.1` | 模拟器使用 `127.0.0.1`；真机局域网直连使用 `0.0.0.0` |
| `--debug-dir <abs-path>` | `<AppContainer>/Library/Application Support/meowfilm-debug` | 调试会话根目录（设置 `isExcludedFromBackup = true`） |
| `--data-root <abs-path>` | 默认应用数据目录 | 仅在同时传入 `--debug` 时生效，隔离 SQLite、资源缓存与复位标记，不影响真实用户数据 |
| `--debug-modules <csv>` | `all` | 16 个分类名子集或 `all` |
| `--debug-inline-limit <chars>` | `2048` | 单字符串超过阈值外置为 `blobs/<sha256>.txt`（`0` 禁用） |
| `--debug-event-limit <bytes>` | `16384` | 事件 `data` 超过阈值外置为 `blobs/<sha256>.json`（`0` 禁用） |
| `--debug-keep <N>` | `10` | 启动时保留最近 `N` 个历史会话目录 |
| `--debug-first-chance` | 关闭 | 开启关键/首机会错误堆栈记录到异常环形缓冲 |

iOS 端解析规则：
- 宽容忽略 Xcode / `simctl` / `devicectl` / UIKit 注入的系统参数（如 `-AppleLanguages`）。
- 传入 `--debug` 且任意 `--debug-*` / `--data-root` 非法时，向 `stderr` 输出诊断并立即退出（`exit(2)`），不静默回退为非 Debug 模式。

### 启动与访问示例

- **iOS 模拟器（Mac 宿主机直连 `127.0.0.1`）**：
  ```bash
  xcrun simctl launch <UDID> dev.meowfilm.aggregate --debug --debug-port 19777
  curl -s http://127.0.0.1:19777/debug/v1/health | jq
  ```
- **iOS 真机（局域网直连 + 离线容器拉取）**：
  ```bash
  xcrun devicectl device process launch --device <DEVICE_ID> dev.meowfilm.aggregate -- --debug --debug-bind 0.0.0.0 --debug-port 19777
  curl -s http://<IPHONE_IP>:19777/debug/v1/files/session.json | jq
  xcrun devicectl device copy from --device <DEVICE_ID> --domain-type appDataContainer --domain-identifier dev.meowfilm.aggregate --source "Library/Application Support/meowfilm-debug" --destination ./tmp/ios-debug-pull
  ```

## 3. 目录隔离与日志写入

- 调试根目录默认位于 `<AppContainer>/Library/Application Support/meowfilm-debug`，与业务目录 `Application Support/meowfilm` 平级；`MeowfilmUserDataReset` 清空本机数据时不会删除正在运行的调试会话。
- Swift 侧与同进程 `NodeMobile` 共享写入 `<sessionDir>/logs/<cat>.jsonl`（16 个分类：`lifecycle`、`ui-nav`、`ui-action`、`runtime-bridge`、`runtime-node`、`music-platform`、`music-account`、`music-catalog`、`music-library`、`music-playback`、`film-catalog`、`film-playback`、`novel`、`search`、`storage`、`diagnostics`），采用串行写队列 + 单次 `POSIX O_APPEND` 原子追加与 `CryptoKit.SHA256` 去重外置 `$blob`。
- 调试模式下不做脱敏，原始请求、响应、账号状态与规则报错完整记录（仅按长度阈值去重外置至 `blobs/`）。

## 4. Control Server 与 iOS 端侧路由差异

基于 `Network.framework`（`NWListener` / `NWConnection`）提供全部 `/debug/v1/*` 端点，支持统一 JSON 信封（`ok`/`ts`/`traceId`/`data` 或 `error`）与二进制响应（PNG 截图、Blob、会话文件下载）。

iOS `POST /debug/v1/ui/action` 通过 `capabilities.actions` 声明自定义弹出菜单动作：`menu.open`、`menu.action`、`menu.reorder` 与 `menu.close`。`menu.open` 可用 `source: "primary.leading"`，或用 `id`／`accessibilityId` 定位触发控件；菜单状态由 `ui/state.activeMenu` 暴露。`nav/back` 在执行页面返回前先关闭活动菜单。

搜索结果页的全栏位（音乐综合／单曲／歌单、影视、小说）支持以下 `ui/action` 动作：

| 动作 | 参数与回执 |
| --- | --- |
| `search.history.open` | 聚焦搜索框并打开历史层，返回 `open`、`count`、`items`；无历史或无法打开时返回 `409 INVALID_STATE`。 |
| `search.history.close` | 收起历史层及键盘，不改变当前结果；`closed` 表示原先是否展开。 |
| `search.history.select` | 以 `query`／`value`／`text` 或零基 `index`／`itemIndex` 指定条目，选择后提交搜索，返回 `selected`。 |
| `search.history.remove` | 按与 `select` 相同的参数删除一条，返回 `removed`、剩余 `count` 与 `open`。 |
| `search.history.clear` | 清空历史，返回 `cleared`、剩余 `count` 与 `open`。 |

`ui/content.extra` 的 `searchHistoryOpen`、`searchHistoryCount`、`searchHistoryItems` 分别表示浮层是否展开、历史总数和按最近使用时间倒序排列的完整关键词列表。删除最后一项或清空时收起浮层，不改变当前结果。

### iOS 特有 `nav/open` 映射与 `501 UNSUPPORTED_ON_PLATFORM`

| 目标 / 端点 | iOS 行为 | 说明 |
| --- | --- | --- |
| `POST /debug/v1/nav/forward` | `501 UNSUPPORTED_ON_PLATFORM` | iOS 导航栈无前进历史 |
| `history` / `history.film` / `history.novel` | `501 UNSUPPORTED_ON_PLATFORM` | Windows 桌面专属公共历史页；iOS 请使用 `library` / `library.film` / `library.novel` |
| `settings.media-controls` | `501 UNSUPPORTED_ON_PLATFORM` | Windows 桌面专属快捷键设置页 |
| `settings.general` (`window` / `shortcuts`) | `501 UNSUPPORTED_ON_PLATFORM` | Windows 桌面专属窗口/快捷键分组 |
| `library` / `library.music` / `library.film` / `library.novel` | 打开底栏「我的」`MeowfilmLibraryViewController` 并切至对应子标签（可选 `section: "favorites" \| "history"` 直达二级网格） | 音乐曲库、影视收藏/历史、小说收藏/历史统一入口 |
| `music.history` | 打开 `MusicQueueViewController` 并切至 `songs` | iOS 历史单曲统一承载于队列浮层 |
| `music.archives` | 打开 `MusicQueueViewController` 并切至历史歌单卡片（空历史时落回 `songs`） | 对应已播队列记录 |
| `music.personal` / `music.favorites` | 映射至 `MusicLibraryViewController` 或收藏歌单 `MusicCollectionViewController` | 归并展示于曲库 |
| `settings.film` 各子页 + `cache` | 逐一推入对应子控制器并上报精确 `settingsSection` | 覆盖 `search-rules`、`rules`、`cats`、`videos`、`metadata`、`pan`、`pan-routing`、`preferences`、`preferences-detail`、`site-clean`、`auto-prepare`、`player`、`cache` |
| `settings.film` 播放器设置 | `setting.set` 接受 `backgroundPlayback`、`autoPictureInPicture`、`showsControlCenter` 布尔键 | |
| `settings.cache` / `settings.general`（`section: "cache"`） | 映射至 `MeowfilmCacheManagementViewController`（实现 `DebugPageInspectable` / `DebugPageActionable`） | 支持 `setting.set`（`imageCacheLimitMb`）与 `setting.action`（`clear_artwork_cache`） |

### 弹窗与 Sheet 操控（无私有 API）

- 全仓 `UIAlertController` 收口于 `PageAlertPresenter`，构造与呈现时自动向 `MeowDebug` 的弱引用公共表 `DebugAlertActionRegistry` 登记全部业务按钮回调（不触碰任何 `UIAlertAction` 私有 KVC 键），`dialog.action` 直接触发真实按钮动作或安全关闭。
- 全部居中卡片弹窗继承 `FloatingCardDialogController` 并实现 `DebugDialogControllable`（覆盖 `ManagementDialog`、音乐账号登录／详情、平台排序与网盘登录等），`dialog.action` 通过公开调试入口读写字段、提交或关闭。
- `apps/ios/Debug/` 按职责拆分为 `Host/`、`Navigation/`、`Inspection/`、`Actions/` 四个子目录，分别承载生命周期与诊断桥接、路由导航、内容与视图树检查、以及语义动作执行。
- **语义退出（`app.quit`）**：`POST /debug/v1/ui/action` `{"action":"app.quit"}` 在主线程执行 `MeowfilmAssembly` 完整拓扑排空（业务会话、内嵌 `NodeMobile` 与双 SQLite 库），并在 HTTP 200 响应发送完成后执行 `MeowfilmDebugHost.shutdown(...)` 将 `session.json` 更新为 `status: "exited"`（附带 `endedAt` 与 `exitSummary`）、刷盘关闭全部日志后退出进程。

影视详情页通过 `film.detail` 检查 `hasSeasons` 与 `seasonsCount`，并通过 `episodes.open` 和 `sources.open` 打开选集列表与来源选择。选集列表以独立的 `film.episodes` 页面呈现并实现 `DebugPageInspectable`；来源选择通过固定高度浮动对话框呈现，按通用 `dialog` 操控契约检查与操作。

## 5. 底层诊断与 Node 透传降级

Debug 宿主在 `start()` 成功后注册 `UIApplication.didReceiveMemoryWarningNotification`；启动失败前尚未注册。告警时立即写入 `diagnostics` 分类、`memory` 子分类的 `warning` 事件，并携带同一时点的物理 footprint、可用内存估计及 resident 内存；唯一成功进入关闭的调用摘除观察者，已排队的回调在关闭后不再记录。共享 `MeowDebug` 的 macOS 编译分支将 `availableMemoryBytes` 输出为 `null`，不调用 iOS 专属 API。摘要、GC 前后及转储摘要各自在请求时采样，不使用定时器。猫源 Node 诊断透传真实 `liveWorkers` 与 `activeSockets`：后者由存活 Worker 的既有 `statsSnapshot.sockets` 汇总；无存活 Worker 为 0，存活 Worker 尚无统计为 null，读取不会创建或唤醒 Worker。

- **`diag/summary`**：通过 Mach `task_info(TASK_VM_INFO)` 报告真实 `physFootprintBytes`（iOS jetsam 计费内存）、`availableMemoryBytes`（`os_proc_available_memory()` 快照）、`residentBytes`、`virtualBytes`、`compressedBytes`、`task_threads` 线程数、`/dev/fd` 打开句柄数，以及 `native.leases` 下的 `playback`（`PlaybackController`）、三域图片缓存（`filmImagesCache` / `musicImagesCache` / `novelImagesCache`）、`artworkCache`（`SQLiteArtworkByteCache.debugStats()`）、`uiMetrics`（`DebugUIMetrics`：歌词动画重建次数、详情页渲染统计等）、`activeFilmModelsCount`、`musicAudioFileCache`（`NativeMusicAudioFileCache`）与 `runtimeSession`（`RuntimeSession`）活跃租约计数。
- **`diag/threads`**：枚举全部 Mach 线程状态与 CPU 时间，并采集主线程与当前线程符号化调用栈。
- **`diag/gc`**：清理 `URLCache` 与三域图片内存缓存、执行 `autoreleasepool` 排空，并转发 Node `/v1/debug/gc`，返回前后内存对比。
- **`diag/dump`**：在 `dumps/<timestamp>-ios-diag.json` 原子输出包含 summary、线程堆栈、Mach `vm_region_recurse_64` 内存区域分布、异常缓冲、UI 状态与播放态的完整诊断报告，并可通过 `GET /debug/v1/files/<relpath>` 下载。
- **`diag/exceptions`**：维护容量 500 的线程安全异常环形缓冲，串联 `NSSetUncaughtExceptionHandler` 与关键 Swift 错误。
- **Node 透传与降级**：`RuntimeEmbeddedLauncher` 在 Debug 启动时向 socketpair 握手首行附加 `debug` 配置块；`RuntimeHTTPClient` 透传 `X-Meow-Debug-Op` / `X-Meow-Debug-Trace`，与 Node 内置 `/v1/debug/*` 端点及 `scripts/debug.mjs` 统一 CLI 全链路联通。当内嵌 Node 尚未启动或已断开时，`diag/summary` / `diag/gc` 标记 `node.available = false`，`diag/node/heapsnapshot` / `diag/node/cpu-profile` 返回 `503 RUNTIME_UNAVAILABLE`，不影响原生诊断与离线会话拉取。

### 隔离维护

隔离页加载并挂载到可见窗口后，`health` 才报告 `windowReady: true`，同时返回 `isolated: true`、`runtimeConnected: false` 与按角色区分的 `storageFault`。仅可导航至 `app.maintenance`。状态与内容来自实际维护页及其确认弹窗，`ui/content` 的 `detail` 包含 `mode`、`stage`、`header`、`dataError`、`cacheError`、`lastError`、`expandedCategories` 与五大类无法识别汇总 `preview`（不含旧恢复明细），`sections` 仅反映当前可见分组与已展开明细；不通过业务协调器查询故障库。

维护页允许 `maintenance.repair.preview`、`maintenance.repair.confirm`、`maintenance.repair.cancel`、`maintenance.category.toggle`、`maintenance.retry`、`maintenance.reset_all`、`dialog.action` 与 `app.quit`。`maintenance.repair.preview` 在 0 条无法识别项时自动提交修复并触发重启，返回 `autoCommitted: true`；存在 ≥ 1 条时停在 `preview_ready`，可通过 `maintenance.category.toggle` 展开或收起非零分类。只有 `preview_ready` 且 `repairId` 匹配当前预览才可执行 `maintenance.repair.confirm`。直接清空必须传入 `confirm: "RESET_ALL_USER_DATA"`。退出先清理未确认预览。普通导航、其他业务动作、存储查询、播放与小说命令返回 `409 INVALID_STATE`；运行器调用与 Node 专属诊断返回 `503 RUNTIME_UNAVAILABLE`。
