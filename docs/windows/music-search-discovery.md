# Windows 搜索发现

`NativeMusicSearchDiscovery` 拥有搜索空白页的热词、建议、推荐歌曲与榜单读取。展示生命周期见[共同页面契约](../common/pages/data-requests.md)，共同配方与字段消费见[平台请求](../common/music/platform-client-context.md)。

## 当前入口与数据

入口为 `ReadAsync(refresh)`、`Rotate()`、`Invalidate(platform?)` 和 `DisposeAsync()`。`MusicSearchDiscoverySnapshot` 包含 `Hot`、`Suggestions`、`Recommended`、`Charts`、`Failures` 和 `FetchedAt`。

服务借用 `MusicAccountOwner`、唯一 `MusicPlatformClient` 和 `MusicSongService`。它调用 `wy/searchDiscovery`，经歌曲仓库采用已取得的歌曲，再投影规范结果；原生不解析上游私有 envelope 或交接响应 Cookie。

## 读取和缓存

- 缓存与在途任务按实际账号 scope／userId 或公共身份区分。同身份读取共享在途任务；`refresh=true` 跳过已完成缓存，仍加入同身份在途读取。
- 等待者取消只停止等待。已派发短请求继续完成，服务跟踪其物理任务，账号仍有效时写入缓存。
- 缓存只在当前进程保存。`Invalidate("wy")` 或无参数失效清除展示缓存；旧账号回执不能写入新账号缓存，不使用额外失效票据。
- `Rotate()` 只在已有建议中本地轮换最多六个词，不发请求，不改账号或搜索历史。
- 共同结果中的局部失败直接映射到展示，不将普通内容变化归为认证错误。

## 页面消费与关闭

`MusicDiscoveryController` 在可见且有真实内容需求时读取；布局、集合通知和重绑不触发请求。页面按当前账号及内容身份接收回执。

关键词交 `MusicSearchController`，榜单交目录详情，播放／追加交内容操作边界及 `IMusicPlayIntent`。页面不持有凭据、平台 HTTP 或存储 writer。`DisposeAsync()` 等待已登记的在途任务自然结算后释放服务。
