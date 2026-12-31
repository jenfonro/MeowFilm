# 网易订阅实时 token

`netease@0.1.0`／`netease.token.v1` 只提供 Watchman Web SDK 的实时 token。平台 wire／HTTP 请求由共同 `music-platform` 执行；原生账号和曲库同步所有者仍负责账号安全保存、最终授权发布、本地同步计划及未知写结果围栏。

## 契约

- `tokenProvider.get` → `POST /v1/netease/get`，不消费请求数据；额外成员不改变 provider 调用。
- 成功：`{ok:true,contract:"netease.token.v1",value:{token}}`。token 非空且为合法 cookie-octet；不消费或透传请求中的 Cookie、账号标识、SDK URL 或脚本材料。
- 失败码：`INVALID_REQUEST`、`CLOSED`、`CANCELLED`、`TIMEOUT`、`NETWORK_ERROR`、`UPSTREAM_HTTP`、`UPSTREAM_FORMAT`、`SDK_FAILURE`、`SDK_CLEANUP`。不返回 SDK 异常文本或原始响应。
- iOS／Windows App 按 `music,cat,source,pan,tmdb,douban,film,netease,music-platform` 顺序精确装配九模块；追加本模块，再供[音乐平台](music-platform.md)借用 token 能力。受信装配可使用导出的 `createNeteaseTokenModule()`；不隐式启用 token，也不接受旧 App 清单回退。

## 生命周期与信任边界

`@meowfilm/netease-token` 在首次调用时才创建 Worker、载入 `jsdom@24.1.3` 并获取 `https://acstatic-dun.126.net/tool.min.js`；App 启动、脚本列表和普通曲库操作不初始化 SDK。SDK 按固定产品和业务标识加载官方资源，不传用户账号 Cookie。它可以发送自己的设备／浏览器环境信息；这是官方 SDK 的远端执行依赖，不是离线加密，也不将 jsdom 宣称为安全沙箱。

Watchman 脚本拉取通过 `@meowfilm/runtime-bridge/transport` 使用 10 秒预算跟随最多 5 跳重定向，并在请求后立即关闭传输连接；不依赖嵌入 Node 18 的 `fetch`／WASM。SDK 内的 DOM 网络由 jsdom 承载；整次初始化和取 token 仍受下述 Worker 预算约束。

同一运行器复用 SDK 实例，取 token 串行执行，但每次调用 SDK 生成新 token，不缓存 token、不落盘、不记录 SDK 控制台。排队取消只移除该请求；执行中单个调用方取消只解除其等待，不终止共享 Worker；45 秒超时、SDK 失败或协议异常会终止所属 Worker，实际退出后才处理下一项。关闭拒绝未完成请求并等待 Worker 释放；清理失败不继续复用资源。下次合法请求可以重新初始化，原生不得自动重放已派发订阅。

## 业务消费

共同音乐模块在网易 `sync.prepare` 中借用本 owner，token 留在 Node，原生只取得短期 preparationId。订阅／退订使用真实歌单 ID，token 进入 EAPI 加密 `header["X-antiCheatToken"]` 及对应 Cookie 头。实际写入仍关联原账号、同步授权和取消；派发前失效不发送写请求，已派发写操作由事务 owner 读回目标状态，HTTP 成功不代替订阅确认。


Debug 诊断不记录 token、Cookie、授权头或 SDK 凭据，秘密字段输出前脱敏。`retryAfterSeconds` 是限流回执的可选秒数提示，不触发自动等待或重试；歌曲 hash 对齐与并发读取策略归共同音乐平台契约。
