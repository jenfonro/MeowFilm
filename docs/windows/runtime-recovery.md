# Windows 脚本连接恢复

## 契约与影响

- `IRuntimeRecovery` / `IRuntimeRecoveryScope` 是进程内生命周期契约；真实 `NodeRuntime.IsConnected` 报告实际连接。连接使用 `aggregate` 身份，按序核对 `music@0.8.0`、`cat@0.2.0`、`source@0.3.0`、`pan@0.1.0`、`tmdb@0.1.0`、`douban@0.1.0`、`film@0.1.0`、`netease@0.1.0`、`music-platform@0.1.0`；业务响应分别为 `music.script.v3`、`cat.script.v2`、`source.runtime.v2`、`pan.runtime.v1`、`tmdb.data.v1`、`douban.data.v1`、`film.playback.v1`、`netease.token.v1`、`music.platform.v1`。连接恢复重建进程和 HTTP 会话，不自动恢复旧影视 `occurrenceId` 的业务执行；影视恢复与媒体资源生命周期见[影视播放契约](../runtime/film-playback.md)。LX/source 的逐实例原生 QuickJS 线程、Cat 的逐实例 Node Worker 和按需 token Worker 由公共宿主管理。
- 当前只有唯一 App、AppHost/Core 和脚本运行时适配器。既有原生音乐账号、曲库、固定 API 和播放不以连接为前置条件；不向 Node 开放普通文档权限。Cat 的设置和私有卷由稳定 dataRoot 持久化，进程恢复后从共享 SQLite 关系与实际源码读取，不靠再次同步账号恢复状态。
- 首个脚本请求前显式注册 scope，不设置注册数量配额，重复/迟到注册拒绝。无全局事件总线、全局当前源或跨 App 进程共享。

## 实际链路

1. App 装配后等待 `AppRuntimeClient.StartAsync()` 首次启动及九模块 `/v1/describe` 校验结算，成功为 `Ready`，失败为 `Failed`；数据库正常时失败仍进入主界面并弹非阻塞提示，离线资源可用。`AppRuntimeClient` 统一持有唯一 Node 会话、恢复和通知，宿主启动本身不执行音乐脚本；影视随后恢复启用猫源，共享同一次连接。页面可见性不控制进程启动。
2. 非关闭期已建立的连接意外撤销时，App 静默发起单次恢复。只有拉起失败才通知，失败状态允许显式重试。主动退出时由关闭中的 owner 停止发布；用户操作遇到真实不可用时，`CLOSED`、`DISCONNECTED` 不是取消，保留明确错误。
3. 自动恢复与脚本页、猫源管理页的显式重试共用流程：退役旧 transport/进程、等待释放，再排空已接纳任务并撤销旧会话身份。
4. 音乐撤销旧执行身份，由公共音乐模块读取唯一脚本目录，不通过原生 Library 重写不确定数据，下次明确操作才装载指定音源。猫源管理刷新在恢复握手后重新读取运行器设置并恢复启用猫源；不重放失败的导入、更新或检测。
5. 新连接发布与准入原子化，按活动连接对象归属拒绝旧结果，不另设数字代次票据；多个重试共享同一恢复任务，恢复中的客户端请求等待恢复结算。连接中断的在途调用仅对明确幂等的读操作在新连接重试一次，写入与会话命令不重放。
6. 离页只取消 UI 等待，不丢失恢复归属；App 关闭取消并等待恢复及迟到 factory。退役失败仍是失败，不能并发启动第二套进程。

`ResumeAfterRuntimeRecovery` 只做同步非阻塞准入更新，不重入 runtime、执行 IO 或自动请求源。清理信号不等于资源释放。命名管道/PID/Job/会话检查不代表恶意脚本沙箱。

实例卡住、取消和实际资源退出遵循[共用运行时](../runtime/script-runtime.md#quickjs-执行边界)：source 初始化/请求60秒，清理3秒；LX/source 的原生执行线程观察取消，Cat 等待真实Worker退出。脚本业务错误不触发进程恢复。source capability 的物理任务和profile退休按[共同ABI](../runtime/source-capability-abi.md)继续跟踪，线程退出或signal触发不能冒充不合作I/O已完成。

音乐平台发布状态绑定实际连接；旧连接退役时清除发布状态，新连接首次请求前重新发布会话，只允许明确的幂等读取重试，包括 `dailyStyle.get`、`fm`、`heartbeat`。音乐脚本只读解析和歌词请求由适配器标识；书源混合入口仅为检索、详情、目录、正文、发现和发现栏目续接，恢复后按仍有效的调用恢复 Web 观察，不重放登录或购章。影视规则及分组预览、弹幕读取属于只读请求；绑定旧播放会话的调用仍受原连接与 occurrence 约束。

音乐音源设置先展示本地官方音源。脚本列表连接失败仅影响脚本区，官方开关仍可操作；运行器允许重试时可选择“恢复连接”，握手成功后重新读取列表。

## 影视路由与视频缓存恢复

运行器重启后，影视详情可从缓存库回灌 `film_play_routes`、目录结果与播放意图；失效来源／账号的路由不复用。视频分块缓存与路由记录均位于隔离 `dataRoot`，不会因为运行器短暂关闭将有效详情误报为「运行器已被关闭」或 `not found`。
