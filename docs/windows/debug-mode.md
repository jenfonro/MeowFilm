# Windows 端 Debug 模式实现说明

Windows 支持 `GET /debug/v1/ui/tree?window=<name>` 检查主窗口以及桌面歌词、`novel_reader` 辅助窗；播放快照含 `activeWindow`，并支持影视 playback `panel`、`shortvideo_swipe` 命令，音乐 playback `source_picker` 命令，以及 `video.list` / `video.set_enabled` 视频源动作。

共同契约、启动参数全集、16 类 JSONL 结构、`$blob` 不脱敏外置规则及 `/debug/v1/*` 全部接口规范以 [跨端 Debug 模式与调试接口](../common/debug-mode.md) 为唯一来源；本文仅记录 Windows 端的具体分层、现行实现事实与本端差异。

## 1. 启动入口与零副作用边界

- **入口**：`apps/windows/app/Program.cs` 通过 `MeowFilm.Core.Debug.DebugLaunchOptions.Parse(args)` 解析命令行参数。
  - 未传 `--debug` 时直接返回 `DebugLaunchOptions.Disabled`，忽略所有 `--debug-*` 与 `--data-root` 选项，不创建调试目录、不绑定本地监听端口、不重定向 Node 子进程输出、不写入日志、不在握手 JSON 中发送 `debug` 字段，也不放开 `--data-root` 覆盖。
  - 参数非法（端口越界、非法分类名、缺值等）时直接向 `stderr` 输出错误并以退出码 `2` 终止，不进入应用主循环。
- **默认调试目录与重置隔离**：`AppDataPaths.DefaultDebugRoot(AppIdentity.StorageId)` 默认为 `%LOCALAPPDATA%\meowfilm\aggregate-debug`，与 `%LOCALAPPDATA%\meowfilm\aggregate` 平级；`UserDataDirectory` 整目录清除仅作用于数据目录，不会误删正在运行的调试会话。

## 2. 项目分层与依赖约束

遵循 `scripts/windows/verify-projects.mjs` 规定的单向依赖边界（不改动任何 `.csproj` 项目引用）：

| 项目 | Debug 职责与核心文件 |
| --- | --- |
| `MeowFilm.Core` | 中性契约与接口位于 `Debug/`：`DebugControlContracts.cs`（`DebugCategories`、`IDebugShellHost`、`IDebugModuleAdapter`、`IDebugModuleAdapterSource`、`IDebugImageVisual`、`DebugImageSnapshot`、`IDebugRuntimeHost`、`IDebugStorageQueryHost`、`DebugApiException`）、`DebugLaunchOptions.cs`、`DebugLog.cs`（`DebugLog` 静态路由、`AsyncLocal` 关联上下文、`DebugLeaseRegistry`）、`DebugSnapshot.cs`（共享强类型快照、`DebugParams` 与 `DebugLookup`）；`Runtime/RuntimeHttpClient.cs` 与 `RuntimeHttpEvents.cs` 的 RPC/SSE 埋点（只写 `runtime-bridge`，业务分类由业务 owner 记录）、`X-Meow-Debug-Op`/`X-Meow-Debug-Trace` 透传及 `/v1/debug/*` 转发。 |
| `MeowFilm.Platform` | `Debug/DebugBlobStore.cs`（SHA-256 去重外置与原子写盘）、`DebugSession.cs`（会话目录、`active-session.json` / `session.json` 原子更新、基于 Win32 `CreateFileW(FILE_APPEND_DATA \| SYNCHRONIZE)` + 无缓冲单次 `WriteFile` 的 16 类惰性 JSONL 原子追加、进程隔离的 `TailLogs`、`log_event` 等待器、`--debug-keep` 清理）、`DebugDiagnostics.cs`（进程内存/GC/句柄/OS 线程/ThreadPool/UI 线程探活与堆栈、异常环形缓冲、独立后台线程调用 `dbghelp.dll` `MiniDumpWriteDump`）、`DebugControlHttpServer.cs`（零外部依赖 `TcpListener` HTTP/1.1 Server，`MaxDepth = 128`，承载全部 `/debug/v1/*` 路由含 `ui/images` 与 `ui/screenshot?window=`）；`Runtime/NodeRuntime.cs`（握手 `debug` 字段透传、stdout/stderr 落盘与 `runtime-node` 日志）；`Storage/Engine/NativeDatabase.cs`（事务耗时记录与双库独立只读通道 SQL 查询）。 |
| `MeowFilm.AppHost` | `AppLauncher.cs` 负责 `DebugSession` / `DebugDiagnostics` / `DebugControlHttpServer` 的完整生命周期（启动监听、运行期关联 `ShellWindow.DebugHost` / 双 `NativeDatabase`（`data` 与 `cache`） / `AppRuntimeClient`、退出写回 `status: "exited"` 与 `exitSummary`）；`AppRuntimeClient` 实现 `IDebugRuntimeHost` 并在运行时地址／PID 变更时更新会话元数据。 |
| `MeowFilm.Desktop` | `Shell/Debug/ShellDebugAdapter.cs`、`Shell/Debug/ShellDebugAdapter.Actions.cs`、`Shell/Debug/ShellDebugAdapter.Inspection.cs` 与 `Shell/Views/ShellWindow.xaml.cs`、`Appearance/GeneralSettingsView.xaml.cs`、`Artwork/ArtworkImage.cs` | 完整实现 `IDebugShellHost`（由 `ShellWindow.DebugHost` 暴露）：UI 线程安全调度、`nav/open`/`back`/`forward`/`refresh`、通用设置 7 区（`appearance`、`sources`、`cache`、`sync`、`data`、`window`、`shortcuts`）与模块/缓存/媒体控制/云同步直达（含 `settings.general.sync`）、按真实前台 Z-Order 分发的 `ui/content` 与 `ui/action`（含 `export_settings` 的 `includePersonalData`（默认 `true`）与 `includeMusicAccounts`（默认 `false`）过滤及 `sync.*` 调试动作）、`ui/state`（含 `header`/`activeDropdown`/`activeDialog`/`nonClient`）、`ui/tree`（WinUI `VisualTreeHelper`）、`ui/images`（扫描可见 `IDebugImageVisual`）、`ui/screenshot`（含辅助窗分发）、`ui/wait`（含 `images_settled`）、`playback/*`、`novel/*`；`Appearance/GeneralSettingsView.xaml.cs` 暴露 `SelectArea` / `DescribeDebugTabs` / `BuildDebugSnapshot` / `TryDebugSetAsync`；`Artwork/ArtworkImage.cs` 实现 `IDebugImageVisual`。 |
| `MeowFilm.Capabilities` | 各模块与公共页通过 `IDebugModuleAdapterSource` 暴露独立适配器实现语义导航、结构化页面投影、浮层投影/动作与辅助窗截屏：`Music/Composition/MusicDebugAdapter.cs` + `Music/Settings/Presentation/MusicSettingsView.xaml.cs`、`Film/Composition/FilmDebugAdapter.cs` + `Film/Presentation/Settings/FilmSettingsView.xaml.cs`、`Novel/Composition/NovelDebugAdapter.cs` + `Novel/Presentation/Settings/NovelSettingsView.xaml.cs` + `Novel/Presentation/Views/NovelView.xaml.cs`、`History/HistoryDebugAdapter.cs`、`Search/SearchResultsDebugAdapter.cs`。 |
| `MeowFilm.Audio` / `MeowFilm.Media` | `NativeAudioPlayback.cs` 与 `FilmPlayback.cs` 向 `DebugLeaseRegistry` 注册活跃会话与句柄诊断项，并在 `--debug` 下记录原生核心加载/状态/错误至 `music-playback` / `film-playback`。 |

日志事件等待由 `FileSystemWatcher` 的 Created／Changed 与应用内日志信号唤醒，按每个 JSONL 文件最后完整换行的字节游标增量解析，不定时轮询或重复全量读取。注册后补读已有内容，单一超时取消负责结束等待。

`DebugBlobStore` 直接递归消费 `JsonElement`，重复对象键按出现顺序末值覆盖，不经原文二次解析。长字符串与超限事件以 `$blob` 外置，保留完整原值、不截断、不脱敏；数字保留 JSON 表达。日志文件打开或会话元数据写入失败向 stderr 报告诊断。

## 3. 本端实现细节与差异

### 隔离维护态

永久库或缓存库任一启动校验失败时，`AppLauncher` 在装配业务模块与启动 `NodeRuntime` 前关闭已创建的数据库句柄，并挂载隔离维护窗口。该窗口的 Debug host 仅报告 `app.maintenance`，支持动作清单为 `maintenance.repair.preview`、`maintenance.repair.confirm`、`maintenance.repair.cancel`、`maintenance.category.toggle`、`maintenance.retry`、`maintenance.reset_all`、`dialog.action`、`window.close_request` 与 `app.quit`：`maintenance.repair.preview` 扫描到 0 条无法识别项时自动完成提交修复并重启进入主界面（返回 `autoCommitted: true`、`stage: "restarting"`），存在无法识别项时停在 `preview_ready` 并返回五大类汇总预览；`maintenance.category.toggle` 按 `category` 与可选 `expanded` 切换分类展开状态。`GET /debug/v1/ui/content` 的 `detail` 返回顶部提示（`header`）、当前阶段（`stage`）、双库错误码（`dataError`／`cacheError`）、`lastError`、`expandedCategories` 与五大类汇总 `preview`（不含旧恢复明细字段），`sections` 反映当前可见的 `unrecognized` 分类／展开子项与 `actions`。隔离态 `/health` 报告 `isolated: true`、`runtimeConnected: false` 和 `storageFault`；`storage/query` 与播放／小说命令返回 `409 INVALID_STATE`，运行器调用及 Node 诊断返回 `503 RUNTIME_UNAVAILABLE`。

- **静默底层无焦点启动**：Windows 端在 `--debug` 模式下默认静默启动——启动过渡窗不弹出，主窗口通过 `DesktopWindow.ShowBackgroundInactive()`（`WM_WINDOWPOSCHANGING` 压至 `HWND_BOTTOM` + `AppWindow.Show(false)`）以正常可见尺寸落在桌面 Z-order 最底层，不抢占当前前台焦点、不遮挡用户当前窗口；窗口非隐藏/非最小化，WinUI 渲染与截图完整生效，用户可随时点击任务栏切回前台。`meowfilm.exe` 为 `WinExe` 且 `node.exe` 子进程以 `CreateNoWindow = true` 启动，本身不弹出任何控制台窗口；经 SSH／计划任务在交互桌面拉起时应直接执行 `meowfilm.exe --debug ...`，避免再通过交互 `cmd.exe` / `powershell.exe` 包装拉起而弹出控制台黑框抢焦点。未传 `--debug` 时保持原样前台 `Activate()`。
- **物理音频输出静音**：Windows 端在 `--debug` 模式下将影视播放、音乐播放与小说书源 WebView2 全部音频输出通道的物理输出保持静音，避免验证期间干扰宿主机；同时完整保留逻辑音量与静音状态、界面显示、`/debug/v1/playback/state` 快照汇报、SQLite 持久化设置以及真实音视频解码与 WASAPI 渲染时钟同步链路。未传 `--debug` 时保持零副作用。
- **跨进程原子日志追加与 `sinceSeq` 过滤**：`DebugSession` 通过 Win32 `CreateFileW` 以 `FILE_APPEND_DATA | SYNCHRONIZE`（显式省略 `FILE_WRITE_DATA`）打开各分类 `.jsonl` 句柄，并以单次无缓冲 `WriteFile` 写入整行 UTF-8 字节，由 Windows 内核保证每次写入原子定位至真实 EOF，与 Node 子进程 `O_APPEND` 共写同一日志文件时不会互相覆盖或撕裂。`TailLogs` 在处理 `sinceSeq` 时按进程归属计算起点，避免将 `app` 与 `node` 两套独立单调 `seq` 跨进程混比而漏读或重复返回事件。
- **本地 Control HTTP Server**：默认监听 `127.0.0.1:0`（支持 `--debug-bind` 与 `--debug-port`），使用纯托管 `TcpListener` 解析 HTTP/1.1 请求（请求头上限 64 KiB，超限返回 400；Content-Length 与 chunked 请求体均限制 16 MiB，超限返回 HTTP `413 Payload Too Large`；JSON 序列化 `MaxDepth = 128` 以兼容深层 WinUI 视觉树），避免引入额外运行时依赖或需要管理员 `netsh http add urlacl` 权限。
- **真实 Z-Order 前台分发与增强状态／动作**：
  - `Shell/Debug/ShellDebugAdapter.cs` 在处理 `GET /debug/v1/ui/content` 与 `POST /debug/v1/ui/action` 时按真实前台 Z-Order 优先分发：`_queueOpen`（`QueueSurface`）> `_playerDetailOpen`（`PlayerDetailSurface`）> 公共页 / 设置页 / 主页面，通过 `IDebugModuleAdapter.BuildDebugOverlayContentAsync` 与 `TryHandleDebugOverlayActionAsync` 路由至前台浮层，避免背景页面或设置页遮蔽前台播放器／队列。
  - `GET /debug/v1/ui/state` 额外返回：`notices`（直接读取 `NoticeStack.ActiveNotices` 返回 `[{ id, level, message }]`）、`header`（页头/搜索栏/搜索范围下拉/自绘三键主题与窗口状态，含 `searchHistoryOpen`、`searchHistoryCount`、`searchHistoryItems`）、`activeDropdown`（活跃 `ComboBox`/`EqualWidthComboBox`/`ShellSearchScope`/搜索历史弹层的选中值、选项及触发框/弹层坐标；搜索历史弹层以 `{ open: true, kind: "search-history", triggerBounds, popupBounds, items }` 快照表示，基于 `DropdownPlacement` 挂载注册表而非递归扫树）、`activeDialog`（当前唯一 `ModalHost` 栈顶 `UserDataResetDialog`/`CloseWindowDialog`/`DesktopModalDialogView` 浮层的 `visibleTitles`、`bounds`、`windowCenterOffset`、`stackDepth`、`buttons`）与 `nonClient`（`NativeCaption` 的实时 `EnumChildWindows` 子 HWND 列表 `childHwnds`、拖动区与 passthrough 控件快照）。
  - `POST /debug/v1/ui/action` 除共同动作外，在 Windows 端补齐：`dialog.action`、`window.close_request`（传入 `{ "exit": true }` 时绕过关闭询问与托盘偏好直接退出）、`app.quit`（强制退出应用）、`search.scope.open`、`search.scope.select`、`search.history.open`、`search.history.close`、`search.history.select`、`search.history.remove`、`search.history.clear`、`dropdown.open`、`dropdown.select`、`dropdown.close`、`header.action.invoke`、`section.page` 与 `nonclient.refresh`；`open film.home --param sourceId=...` 支持指定活动影视源打开首页；`search.history.select`／`search.history.remove` 按 `query` 或 `index` 定位顶栏搜索历史行，`search.history.clear` 清空共享搜索历史；`header.action.invoke` 通过 `index`、`id` 或 `label` 定位当前挂载的顶栏按钮，无定位参数时仅允许唯一动作，执行遵循当前页头生命周期；`section.page` 按栏目身份与 `direction`（`previous`／`prev`／`left`、`next`／`right`，缺省为 `next`）触发影视首页或音乐目录横向架翻页，经偏移提交事件等待落位并返回前后偏移与箭头可用状态；通用设置支持 `setting.set`（`imageCacheLimitMb`）与 `setting.action`（`clear_artwork_cache` 经 `IDesktopCachePreferences.ClearImageCacheAsync` 统一清空三域图片缓存并返回全局 `ArtworkService.GetStats()`，`export_settings` 支持可选布尔参数 `includePersonalData`（默认 `true`）与 `includeMusicAccounts`（默认 `false`），并返回两项实际值；`open_export_dialog`（`domain: "general"`）打开导出选项确认框）；云同步暴露 `settings.general.sync` 导航目标与 `sync.profile.get`/`sync.profile.save`/`sync.server.setup`/`sync.connect.resolve`/`sync.connect.cancel`/`sync.trigger`/`sync.disconnect`/`sync.password.change`/`sync.users.*`/`sync.package.*`/`sync.subdir.migrate`/`sync.handoff.probe`/`sync.music_cookies.get` 调试动作；音乐与网盘设置补齐 `account.login`／`account.logout` 命令；音乐播放态补齐 `desktopLyrics` 快照、`desktop_lyrics` 与 `source_picker` 控制命令；影视播放态补齐 `shortvideo_swipe` 手势切换命令；公共「历史」页暴露 `history`、`history.film` 与 `history.novel` 导航目标。
- **可见图像巡检与零轮询收敛等待**：`Artwork/ArtworkImage.cs` 实现 `IDebugImageVisual`，音乐、影视与小说三域图像统一经 `ArtworkImage` 巡检。`GET /debug/v1/ui/images`（对应 CLI `node scripts/debug.mjs images`）遍历当前可见视觉树汇总所有图像的状态分布（`idle`/`loading`/`loaded`/`failed`）、地址、像素尺寸与 `zeroSizeAnomalies`；`POST /debug/v1/ui/wait`（`WaitConditionOnUiAsync`）完全移除 `Task.Delay(100)` 轮询，改为订阅壳状态/路由、`ModalHost.OpenStateChanged`、`NoticeStack.NoticesChanged`、`ArtworkImage.DebugStateChanged`、模块属性变更、`LayoutUpdated` 与 `DebugLog` 日志事件驱动 `TaskCompletionSource` 即时唤醒。
- **截图策略（`GET /debug/v1/ui/screenshot`）**：默认截取主窗口，在 UI 线程优先使用 WinUI `RenderTargetBitmap.RenderAsync(Root)` 编码 PNG，若渲染缓冲不可用则回退至 Win32 `PrintWindow(hwnd, dc, PW_RENDERFULLCONTENT)`；支持查询参数 `?window=<name>`（对应 CLI `screenshot --window <name>`），经 `IDebugModuleAdapter.CaptureDebugAuxiliaryWindowPngAsync` 截取辅助窗口（如 `"desktop-lyrics"` 桌面歌词窗与 `"novel_reader"` 小说阅读器弹出窗）。`save=true` 时同步落盘至 `<sessionDir>/screenshots/` 并返回 `X-Meow-Screenshot-Path` 响应头。
- **只读 SQLite 查询（`POST /debug/v1/storage/query`）**：支持 `db: "data" | "cache"`（默认 `"data"`）分别路由至永久库与缓存库，`maxRows` 默认 `200`（夹取 `1..5000`），返回统一信封 `{ db, columns, rows: [{ col: val }], rowCount, truncated, durationMs }`（BLOB 为 raw base64）；在 `NativeDatabase` 独立只读通道（`SqliteOpenMode.ReadOnly` + 持久 `PRAGMA query_only = ON`）上执行，由 SQLite 引擎原生阻止写操作。
- **原生转储（`POST /debug/v1/diag/dump`）**：在独立后台线程调用 `dbghelp.dll` `MiniDumpWriteDump` 写入 `dumps/*.dmp`，支持 `mini` 与 `heap`（`MiniDumpWithFullMemory`）两种模式。
- **与 Node 侧 `/v1/debug/*` 的协同与降级**：Windows 原生宿主在握手 JSON 中透传完整 `debug` 配置并在 RPC/SSE 请求附带 `X-Meow-Debug-Op` / `X-Meow-Debug-Trace`。当连接的 Node 运行时尚未注册 `/v1/debug/*` 路由时，`/debug/v1/diag/summary`、`/debug/v1/diag/threads`、`/debug/v1/diag/gc`、`/debug/v1/config` 自动保留完整原生数据并将 `node` 段标为 `available: false`；`/debug/v1/diag/node/heapsnapshot` 与 `/debug/v1/diag/node/cpu-profile` 返回 `503 RUNTIME_UNAVAILABLE`。


音乐搜索的「综合」与「单曲」页在 `content.sectionActions` 中公开单曲标题行的「添加到播放列表」按钮，单曲行在 `actions` 中同时公开 `append` 动作。`list.item.invoke`（`verb="append"`）与 `section.action.invoke`（`sectionId=search-songs`、`id=append`）均复用 `MusicSearchResultsView` 的真实追加交互通路（含队列添加视觉反馈），其中批量追加返回本次请求的已加载歌曲数 `requested`、操作后队列总数 `queueCount`、不同歌曲数 `distinctSongCount` 和当前条目 `currentEntryId`。

搜索结果 Debug 与页面共用 `CatalogCard` 呈现和 `NovelSearchConsumer` 实际会话；RawList 动作只调用页面的同一项模式动作一次。

## 调试会话安全与动作边界

`active-session.json` 与 `session.json` 均写入当前运行器的 `sessionToken`；调试控制 HTTP 请求必须携带匹配的 `X-Meow-Debug-Token`，并严格校验 `Host` 为绑定的本地地址与端口，其他 Host 直接拒绝。请求体按 4 KiB 分块读取，单次 invoke 的服务端时限夹取到 180 秒；超限或不匹配不降级处理。

Novel 调试动作包含 `NovelReaderWindow` 的弹出／收回、手势翻页与 FPS 采样开关；动作只作用于当前阅读器窗口并返回实际状态，不通过控件树扫描猜测窗口。

## 播放偏好与状态

音乐设置读写支持 `showMainLyric`、`showTranslation`、`showRomanization`、`metadataPlatforms` 与 `lyricPriorityOrder`。影视设置支持默认倍速与 `danmaku.*` 偏好；播放器状态报告默认倍速、弹幕偏好、弹幕数量及智能目录是否可追加，面板状态区分设置和弹幕二级页。
