# 原生音乐账号契约

共同请求及授权交接见[平台请求](../common/music/platform-client-context.md)，Windows 接入见[平台客户端](music-platform-client-context.md)，外部文件见[账号文件](../common/music/account-transfer.md)。

## 所有权与装配

`MusicAccountOwner` 是 `music.accounts.v1` 的唯一原生 writer，拥有三平台账号会话、登录交接与资料展示。`MusicNativeApplication` 将唯一 `MusicPlatformClient` 注入 `MusicAccountProtocol`，通过 `account.verify`、`account.profile`、`qr.create`、`qr.poll`、`qr.cancel`、`sms.send` 和 `sms.login` 消费共同结果。原生不拥有平台 HTTP、签名、QIMEI 或匿名设备状态。

App 借出永久与缓存数据库，owner 构造本身不读盘或联网。页面不读取凭据，不建立第二份账号状态。

## 当前账号关系

`MusicAccountRepository` 位于 `Music/Accounts/Storage/`，直接异步读写永久库 `meowfilm-data.sqlite3` 的 `music_accounts`。每个平台 `wy`、`tx`、`kg` 一行，保存单调 `generation`、成组可空的 Cookie、scope、验证时间及资料列；登出保留 generation，置空凭据与资料，由表级约束保护。

凭据为明文 typed columns，不使用 DPAPI 或独立密钥仓库。仓库映射 `StoredAccount`、`AccountSnapshot` 和 `MusicAccountProfile`，事务通过 `StorageRevision` 及账号基线 CAS 核对。读取所请求平台，不预检无关账号；损坏当前字段明确失败，不迁移或重置。完整事务语义见[账号存储](music-account-storage.md)。

## 登录与扫码状态

`MusicAccountsController` 拥有平台账号行、登录浮层及唯一扫码工作。显式导入／验证、扫码和短信登录经共同 Node 完成真实认证，凭据 CAS 成功后才发布为当前授权；展示资料缓存失败不逆转凭据提交。

二维码读取的状态为等待扫码、等待确认及已认证／拒绝／过期终态。一次 `PollQrAsync` 只消费一次结果；控制器每次轮询结束后，按三秒和距离 `ExpiresAt` 的剩余时间中较短者等待，不在到期后继续派发。只有等待或确认状态继续轮询，已认证后回读账号。

切换登录、离开浮层、停用账号页或关闭时，控制器取消当前等待，同时经账号 owner 执行 `qr.cancel`，等待轮询与取消真实结算后释放二维码。协议按平台串行跟踪取消，新建／轮询先等待此前取消结束，迟到 handoff 不能提交到已退休登录。此状态机只覆盖当前 challenge，不通过额外过期票据重开轮询；Node 持有真实 challenge、冷却及协议终态。

PNG 由 `MusicAccountQrImage.DecodePng` 使用 SkiaSharp 解码，宽高各为 1–1024，再复制为本地 BGRA `WriteableBitmap`；URL 形态由本地二维码生成器转换为像素。页面不加载二维码网络图片或持久化二维码私有材料。等待扫码及确认状态只在登录浮层呈现，结果与错误走统一通知出口。

## 会话与消费者

`AcquireAsync`／`AcquireSettledAsync` 观察当前账号，签发带平台、用户、scope 与真实授权 generation 的借用会话。消费者在发布敏感结果或请求前通过同一 owner 的 `IsCurrent` 核对；账号替换、退出、可信认证失败或关闭撤销旧授权。

首次权威观察由 owner 单飞复用，等待者取消只停止自身等待。`Revoke` 只作用于传入的精确会话，不能按平台名撤销并发登录的新账号。无账号时只走明确支持的匿名请求，资料缓存和脚本不能伪造登录。授权通过唯一 `MusicPlatformClient` 发布到 Node。

## 资料与权益

`MusicAccountOwner.ReadDetailsAsync(platform)` 只读本地；`RefreshDetailsAsync(platform, expectedGeneration)` 是用户显式刷新，要求页面显示的授权仍当前。同身份刷新共享在途读取，页面退出停止等待，owner 继续跟踪读取并更新可选缓存。

缓存库 `windows_music_account_details` 通过 `account_scope` 和 `user_id` 绑定账号，`windows_music_account_audio_levels` 保存展示音质列表；缓存不复制授权计数或凭据摘要。读取和刷新仍检查实际会话与授权对象身份，换号后的迟到结果不能写入新账号。

登录资料和权益在凭据提交后进入展示缓存，页面只读取本地快照。会员权益通常保留到到期前一天，最后一天取得的结果不超过实际到期；明确非会员及没有可靠到期日的会员最多缓存 24 小时，更早的已知产品边界仍有效。缓存到期、页面显示和布局不自动远程刷新。

`Vip == null` 表示未知，`AudioLevels` 只用于展示，不授予播放或下载权限。网络或上游失败不伪装为非会员。`missing`、`fresh`、`stale`、`deferred` 只表达显示新鲜度。

## 平台账号呈现

音乐设置“平台账号”通过 `MusicPlatformSettingsRow` 投影本地账号、详情、同步及独立播放上报开关。三平台使用同一 `MusicAccountsController`；酷狗具有自己的上报开关。头像复用 App 注入的全局图片能力，平台标志和用户头像分开。

登录由统一模态宿主呈现；刷新复用原生详情入口。退出先确认，再由 `LogoutAccountAsync` 提交本地 CAS，不执行远端注销或删除曲库歌曲。页面离开收束扫码及详情观察，不撤销已保存账号或同步授权。

## 账号文件传输

`MusicAccountTransfer` 是独立账号文件与完整设置共享的唯一载荷编码器，数组格式为：

```json
[{ "platform": "wy", "userId": "<userId>", "credentials": { "MUSIC_U": "<credential>" } }]
```

示例仅表达结构。每项消费实际平台支持的凭据字段，未知嵌套字段不进入 Cookie 或导出。独立文件以 `format: "meowfilm.music-accounts"`、`version: 1`、`accounts` 包装该数组，用户文件不复制本地 scope、generation 或资料缓存。

`MusicAccountTransferFile` 持有显式用户文件字节，不设文件大小配额，不向普通 DTO 或调试字符串公开。`MusicAccountTransferPlan` 捕获各平台 `StoredAccount` 及实际授权对象身份，只向界面公开冲突摘要，计划只能消费一次。

准备完整解码文件后读取平台基线；跳过不联网、不写账号，取消停止后续平台。覆盖候选经 `MusicAccountProtocol.ValidateAsync` 核对真实 platform／userId，提交前重读 generation、scope、userId 并检查对象身份和存储 CAS。成功生成本机新 scope／generation，发布既有账号失效链；失败不覆盖当前授权，不重放写入，不建立跨平台事务。

导出只读取已保存且未撤销账号，不联网。完整设置恢复使用同一 `MusicAccountTransfer` 数组及 `ImportOfflineEntriesAsync`，离线保存凭据为未验证状态、清除详情缓存，并退出数组未包含的平台；不以恢复文件替代在线认证。

## 取消、关闭与隐私

尚未进入原子提交的工作可取消；已受理凭据写入等待真实结算。详情缓存独立于凭据事务，成功刷新先发布内存并安排持久化，缓存失败不隐藏账号。

关闭停止新调用，撤销会话并排空协议、网络、存储及通知；`MusicAccountProtocol.DisposeAsync` 同时收束所借平台客户端的实际候选工作。共享数据库由 App 在所有 owner 排空后释放。

Cookie、token、手机号、验证码、二维码私有材料、设备标识与上游正文不进入日志、普通 DTO 或异常文本。对外只暴露有限错误码和必要冷却时间，不透传上游 message、URI、header、body 或 cause。
