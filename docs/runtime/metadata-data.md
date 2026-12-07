# TMDB／豆瓣数据运行器

本模块负责 GET 元数据获取、来源协议适配、设置消费和图片流转发；`configurationOwner: 'runtime'` 时也负责设置持久化。不做跨源匹配、智能搜索、账号收藏／评分写入或元数据／图片持久缓存。TMDB 和豆瓣保留各自数据结构；标准来源图片字段投影为稳定的运行器相对路径，其他 HTTP(S) 图片保持可用 URL。

## 装配与会话

从 `apps/runtime/entry.mjs` 导入运行器工厂，并从 `apps/runtime/modules/metadata-data.mjs` 导入模块工厂：

```js
import { createAppRuntime } from './apps/runtime/entry.mjs';
import { createTMDBDataModule, createDoubanDataModule } from './apps/runtime/modules/metadata-data.mjs';

const runtime = createAppRuntime({
  sessionId, // 宿主生命周期代次；不是 HTTP 或上游 API 凭据
  modules: [
    createTMDBDataModule({ dataRoot }),
    createDoubanDataModule({ dataRoot }),
  ],
});
await runtime.start();
// 宿主结束会话时：await runtime.close();
```

也可与既有业务模块一并传给 `createAppRuntime`，每个模块只能出现一次。模块由调用方显式装配。iOS／Windows 正式 App entry 在同一会话中按 music、cat、source、pan、tmdb、douban、film、netease、music-platform 顺序精确装配九模块；film 通过窄端口消费元数据能力。[网易 token](netease-token.md)随后追加，[音乐平台](music-platform.md)借用其能力，二者不参与元数据取数；provider 本身不创建业务缓存，[影视播放业务](film-playback.md)持有唯一业务数据缓存。模块源文件已纳入公共打包闭包；搜索交接见[共同契约](../common/film/search.md)，端侧事实分别见 [iOS 影视搜索](../ios/film-search.md)和 [Windows 影视搜索](../windows/film-search.md)。

| 模块 | 版本 | contract | 逻辑方法前缀 |
| --- | --- | --- | --- |
| tmdb | 0.1.0 | `tmdb.data.v1` | `tmdb.data.` |
| douban | 0.1.0 | `douban.data.v1` | `douban.data.` |

复用 [runtime.http.v1](runtime-bridge.md) 的开放 HTTP 入口；外部和浏览器请求无需启动凭据，`X-Meow-Request-Id` 可用于请求相关性，缺失时由服务端生成。业务路由 `POST /v1/{module}/{operation}`，正文 `application/json`。两模块没有源码上传能力。

成功为 `{ok:true,contract,value}`，value 是直接 JSON，不是字符串。失败为 `{ok:false,contract,code}`，不返回异常堆栈、供应方响应正文或认证地址。

## 设置与凭据

两模块均提供以下 HTTP 方法；`settings.update` 仅在`configurationOwner: 'runtime'` 时可写：

- `settings.get {}`：读取完整设置（包括明文凭据）和不透明配置代次 `revision`。
- `settings.update {…patch}`：原子更新指定字段；省略字段不变，凭据空字符串表示清除。成功返回与 get 同形的完整设置。

普通 HTTP 操作只消费各自定义的参数。`settings.get` 忽略附加参数，`settings.update` 只投影当前 provider 声明的类型化设置字段，普通未知字段被忽略且不持久化，不能覆盖 owner 生成的 `revision`；所选字段类型错误仍返回 `INVALID_REQUEST`。实际使用的设置值仍须满足 URL、凭据头等要求。数据、搜索、图片各自在实际请求处解释所需配置，错误不伪装为缺失或空成功。

`revision` 是设置 owner 从完整有效配置生成的不透明稳定身份；包括凭据在内的有效配置改变才换代，无变化更新和冷启动保持不变。调用方只比较是否相等，不解析其内容。影视业务缓存以此隔离配置，不复制或用明文凭据充当缓存身份。身份不另写第二套持久配置，也不包含明文凭据；业务元数据的持久化、组件完整度和定向刷新由 [film data owner](film-playback.md)统一处理。

`configurationOwner: 'runtime'` 时，独立运行器的 settings owner 将 TMDB／豆瓣配置字段和 revision 写入共享 SQLite schema 的 `tmdb_settings` 与 `douban_settings` 关系。首次缺少设置行时使用代码默认值；配置变更按字段更新和 revision 事务提交，不生成独立 JSON 文件。损坏或未知 schema 明确失败，不当成缺失、不静默重置。

此独立模式的凭据由运行器保存和使用，调用方不另建持久化事实来源或每次启动回灌；不向外部脚本实例授予此目录。

设置字段在当前数据库中纯明文保存，不使用 Keychain、DPAPI 或应用层加密。宿主必须提供应用专用 dataRoot 并负责系统沙箱／目录权限；数据库 schema、事务与 owner 规则见[共享 SQLite 契约](../common/settings-storage.md)。运行器只授予受信 owner 相关读写能力，不将权限开放给外部脚本。

### App 设置直读

`createTMDBDataModule`／`createDoubanDataModule` 可接收 `configurationOwner: 'native'`，经 `openDatabase` 直接读取共享 SQLite 的 `tmdb_settings`／`douban_settings` 单行快照。此时唯一持久值由原生 owner 保存，Node 不写独立设置关系；HTTP `settings.update` 返回 `PERMISSION_DENIED`，`settings.get` 仍返回当前快照。缺失使用默认值，损坏明确失败，不回退旧文件。

App 冷启动先读配置，活跃块通知调用模块 `settingsChanged(change)`，标记缓存脏并重读该行，再以 `onStateChanged` 发布配置 revision 供 film 更新；新请求使用新配置，已在途普通短请求自然结束。通知不携带凭据、不等待业务应用才结算本地保存。唯一事实来源与通知规则见[共同契约](../common/settings-storage.md)，iOS 的 SQLite 与生命周期见[存储](../ios/storage.md#数据模型与-owner)与[iOS 架构](../ios/architecture.md)，Windows 接入见[原生设置](../common/settings-storage.md)。runtime 所有权的独立入口继续保持上述独立模式。

### TMDB

| 字段 | 默认值 | 含义 |
| --- | --- | --- |
| `apiBase` | `https://api.themoviedb.org/3` | TMDB 数据代理地址，含 API 版本的完整基址 |
| `imageBase` | `https://image.tmdb.org` | TMDB 图片代理地址；缺少 `/t/p` 时按来源协议追加 |
| `apiKey` | 空 | 单一 API TOKEN 表单写入的 v3 key 或 v4 token，仅发 API 请求 |
| `accessToken` | 空 | 运行器直接调用方可显式提供 Bearer；表单保存时清空此字段，避免旧值遮盖新输入 |
| `language` | `zh-CN` | 元数据请求默认语言 |
| `region` | `CN` | search/discover 默认地区 |
| `includeAdult` | `false` | search/discover 的 `include_adult` 默认值 |

get 直接返回上述值。双端只有一个明文“TMDB API TOKEN”输入项；支持 v3 key、v4 JWT 和 `Bearer ` 前缀。保存空 TOKEN 即清除，不提供额外的清除按钮。数据／图片代理留空保存使用官方端点。地址使用 HTTP(S)，不允许混入控制字符、query 或 fragment；没有域名名单、Origin 检查或自动探测代理。

实际请求官方 TMDB API 时，缺少 TOKEN 与显式 `api_key` 返回 `NOT_CONFIGURED`，不先等待无鉴权的网络请求。显式配置的数据代理可以自行提供鉴权，因此不要求客户端额外填 TOKEN。此检查只发生在实际请求处，不影响离线设置或运行器启动。数据代理地址是 HTTP(S) API 基址，不是系统 HTTP CONNECT 代理地址；Windows Node 请求不自动继承系统代理。

例如与服务器同样使用多级部署地址：

```json
{
  "apiBase": "https://proxy.example.invalid/pan/tmdb/3",
  "imageBase": "https://proxy.example.invalid/pan/tmdb-img"
}
```

`request.path=/3/movie/42` 到 `/pan/tmdb/3/movie/42`，不会叠成 `/3/3`；图片到 `/pan/tmdb-img/t/p/w500/example.jpg`，已经填写 `/t/p` 时不会重复追加。API 基址带目录但未标版本时按服务器的完整 v3 基址语义拼接资源：`/custom/tmdb` 加 `/3/movie/42` 得 `/custom/tmdb/movie/42`；纯站点根基址保留请求中的版本。显式 raw `/4/...` 请求使用版本化基址的同一部署前缀，不变成 `/3/4/...`。不按代理项目名猜目录，也不从 API 地址推导图片地址；更换代理不改变客户端持有的 `/v1/tmdb/images/...`。

有效查询在 `film.data` 和原始 TMDB 适配中使用同一轻量归一化函数（`tmdb-query.mjs`，TMDB 适配直接使用，film 装配注入）：省略的语言、地区、成人选项读取当前配置，显式 query 可覆盖。缓存键、导出和 handoff 都使用有效查询，并按配置 revision 隔离；客户端不再硬编码语言覆盖用户选择。

### 豆瓣

| 字段 | 默认值 | 含义 |
| --- | --- | --- |
| `apiBase` | `https://m.douban.com` | `/rexxar/api/v2/...` 之前的基址 |
| `searchBase` | `https://search.douban.com` | `/movie/subject_search` 之前的基址 |
| `imageBase` | `https://img3.doubanio.com` | `/view/...` 等来源图片路径之前的基址 |
| `apiProxy` | 空 | 可选 URL 包装型数据中转前缀或模板 |
| `imageProxy` | 空 | 可选 URL 包装型图片中转前缀或模板 |
| `cookie` | 空 | 豆瓣请求凭据，不发给图片源 |

get 返回 Cookie 原值。域名替换／路径前缀型代理直接配置 base；URL 包装型代理可配置普通 HTTP(S) 前缀，或包含**一个** `{url}`／`{encodedUrl}` 的模板，例如 `https://relay.example.invalid/?url={encodedUrl}`。`apiProxy` 用于数据与搜索，`imageProxy` 用于图片；代理不参与稳定图片身份。将凭据发送到显式配置的数据代理意味着信任该代理，运行器不会替第三方代理保证保密。

双端“数据源”设置独立编辑 TMDB／豆瓣；iOS 保留同页 provider 切换。豆瓣数据代理、图片代理默认“无”，不提供服务器代理。数据选择包括 CORS 前缀 `https://ciao-cors.is-an.org/`、CMLiussss 腾讯云／阿里云 API CDN 和自定义包装前缀；API CDN 不伪造网页搜索 CDN，`searchBase` 仍为官方搜索地址。图片选择独立使用官方 `img3.doubanio.com` 直连（“无”）、CMLiussss 腾讯云／阿里云或自定义包装前缀。普通前缀按服务器语义接 `encodeURIComponent(targetURL)`；已有 `{url}`／`{encodedUrl}` 占位形式仍是原始运行器接口能力，不要求表单使用模板。

Cookie 和 API TOKEN 在设置表单中按原值读写，数据库以明文 typed fields 保存；保存失败保留输入和原 saved 快照，成功后回显实际保存值。界面不再维护 configured 占位或“清除意图”，留空保存就是清空。存储归属由 configurationOwner 明确指定，不复制第二份配置或在启动时回灌；预设只在保存时生效。Cookie 只参与豆瓣数据／搜索请求，图片不从表单附加 Cookie 或 TMDB token。

通用设置的“缓存管理”调用 `film.data.invalidate`，`domain` 分别为 `douban`、`tmdb`；“清空豆瓣与 TMDB 缓存”等待两次失效均结算，任一失败则报告失败。运行器处理内存／持久缓存失效与旧在途排空，客户端不直接删文件、不重启、不清配置／账号／历史／人工匹配／屏蔽／收藏，也不把清缓存冒充配置保存或自动重搜。

## 数据请求

### TMDB `request`

```json
{
  "path": "/3/search/multi",
  "query": {"query": "示例", "page": 1, "language": "zh-CN"},
  "imageSize": "w500"
}
```

接口使用上游 GET，不设业务路径或 query 字段许可表。请求仅消费 `path/query/imageSize`；额外的 `method/url/headers/body` 等参数不参与操作，不能覆盖目标、认证或传输选项。`path` 是追加到已配置 API base 的路径，不是完整 URL；query、fragment 不混入 path，参数单独放 query。URL 按标准规则解析与规范化。认证优先使用显式 accessToken，否则从 apiKey 中识别 v4 JWT／Bearer 或 v3 key；v4 发送 Authorization，v3 覆盖 query 中同名 `api_key`。其它 query 值按原文编码。`imageSize` 缺省为 `original`，支持 TMDB 的 `original`／`w<正整数>`／`h<正整数>` 格式；具体尺寸是否由上游支持仍由来源决定，configuration 返回的尺寸数组可供选择。

覆盖电影／剧集／人物／综合搜索、discover、trending、genre、configuration、电影与剧集列表／详情、季集、人物与合集详情及关联资源。未列出的 GET 路径同样交给已配置来源处理，是否支持由上游响应决定；没有新增任意目标 URL 或写入方法接口。

常用来源路径示例如下，`[]` 为可选，`id`／`n`／`key` 由来源协议定义；不是运行器准入表：

```text
/3/configuration[/{countries|languages|primary_translations|timezones}]
/3/genre/{movie|tv}/list
/3/search/{movie|tv|multi|person}
/3/discover/{movie|tv}
/3/trending/{all|movie|tv|person}/{day|week}
/3/movie/{latest|now_playing|popular|top_rated|upcoming}
/3/movie/{id}[/{alternative_titles|credits|external_ids|images|keywords|lists|recommendations|release_dates|similar|translations|videos|watch/providers}]
/3/tv/{latest|airing_today|on_the_air|popular|top_rated}
/3/tv/{id}[/{aggregate_credits|alternative_titles|content_ratings|credits|episode_groups|external_ids|images|keywords|recommendations|screened_theatrically|similar|translations|videos|watch/providers}]
/3/tv/{id}/season/{n}[/{aggregate_credits|credits|external_ids|images|translations|videos|watch/providers}]
/3/tv/{id}/season/{n}/episode/{n}[/{credits|external_ids|images|translations|videos}]
/3/tv/episode_group/{key}
/3/person/{latest|popular}
/3/person/{id}[/{combined_credits|external_ids|images|movie_credits|tagged_images|translations|tv_credits}]
/3/collection/{id}[/{images|translations}]
/3/credit/{key}
/3/watch/providers/{regions|movie|tv}
```

`append_to_response` 原样作为 query 值发送，不另设子资源名单。query 的值是字符串、数字或布尔值，语言列表／筛选组合按 TMDB 原有字符串语法填写。TMDB 图片路径字段 `poster_path`、`backdrop_path`、`profile_path`、`logo_path`、`still_path`、`file_path` 按来源路径规格改写，其它字段保持原数据。

例如成功 value：

```json
{
  "page": 1,
  "results": [
    {
      "id": 42,
      "media_type": "movie",
      "title": "示例",
      "poster_path": "/v1/tmdb/images/w500/example.jpg",
      "backdrop_path": null
    }
  ],
  "total_pages": 1,
  "total_results": 1
}
```

分页、ID、评分、类型和其他业务字段不重塑。图片沿元数据的 `results`、演职员、制作公司、季集、合集及 `images` 等来源结构投影，不递归扫描普通扩展分支中的同名键；未消费字段保留原数据。空图片值保持空值，不额外增加 `poster_url` 或第二套引用。`configuration.images.base_url`／`secure_base_url` 改成 `/v1/tmdb/images/`，尺寸数组等保持来源数据；上游返回的官方／CF 图片基址不会覆盖运行器显式 imageBase。

列表中可定位的坏条目（例如当前图片路径无法消费）只隔离该条，保留健康兄弟。真正请求的顶层列表原本非空但全部无法消费时报 `UPSTREAM_FORMAT`，不伪装成功空列表；原本有效的空列表正常返回。详情或列表条目中的可选关系／嵌套图片分支不可用时省略该分支，供消费层识别缺失，不因此丢弃可用的主详情或条目，也不把该分支标成 fresh／完整。根实体的实际图片字段损坏、坏 JSON、认证和上游协议失败仍明确报错。

### 豆瓣 `request` 与 `search`

```json
{"path":"/rexxar/api/v2/subject/recent_hot/movie","query":{"category":"热门","type":"华语","start":0,"limit":20}}
```

```json
{"path":"/rexxar/api/v2/movie/123"}
```

```json
{"query":"示例"}
```

前两个发往 `/v1/douban/request`，第三个发往 `/v1/douban/search`。Rexxar 以 GET 请求配置基址下的 `/rexxar/api/v2/...`，发送 `User-Agent: Mozilla/5.0`、JSON Accept、`Referer: https://m.douban.com/` 与对应 Origin，并按逻辑豆瓣地址附加 Cookie；返回豆瓣自身 JSON。网页搜索请求 `/movie/subject_search`，解析 `window.__DATA__` 并输出 `subjects.items[].target`，不执行页面脚本、不用搜索建议替代完整结果。

Rexxar 常用 GET 路径示例（以下均加 `/rexxar/api/v2/` 前缀，不是准入表）：

```text
subject/recent_hot/{movie|tv}
{movie|tv}/{categories|showing|recommend}
{movie|tv}/{id}[/{celebrities|credits|photos|recommendations|recommend|trailers|videos|episodes}]
celebrity/{id}[/{works|photos}]
subject_collection/{name}[/items]
```

`id`／`name` 沿来源协议。首页及分类沿用 server 的 `subject/recent_hot/{movie|tv}`，以 `category`／`type` 筛选，分类选项由响应 `tags`／`recommend_tags` 保留；不依赖独立 `/movie/categories` 接口。其它合法 GET 路径同样请求配置的来源；上游 404 仍返回 `UPSTREAM_HTTP`，不回退或伪造分类数据。

Rexxar 请求仅消费 `path/query`；query 保留豆瓣 `start`／`limit` 等原有参数，可使用标量或标量数组，不转换为 TMDB 分页。网页 search 只消费 `query` 文本，附加的 `start/count` 等参数忽略、不向网络透传，与参考实现一致不承诺分页。两种请求的额外 `method/url/headers` 等也不赋予传输或凭据权限。

网页搜索只读取构造结果所需的资料，不检查未使用的响应 `count/start`。坏 ID、标题、实际评分或图片材料等可定位到单条时隔离该条，健康兄弟继续返回；缺失有效 `items` 列表、所有条目均坏或真实页面解析失败仍为 `UPSTREAM_FORMAT`，不能当作搜索无结果。有效空列表与 `show_more_subjects` 的既有输出语义保留。

豆瓣字段示例：

```json
{
  "id": "123",
  "title": "豆瓣示例",
  "pic": {
    "normal": "/v1/douban/images/view/photo/s_ratio_poster/public/p123.jpg"
  },
  "rating": {"value":8.4,"max":10}
}
```

图片仅沿实体列表、详情关系及 `pic/cover/avatar/image` 等来源图片结构投影，不扫描未知扩展分支，也不因未知键的值恰好来自图片域名而改写。真正请求的顶层列表全坏仍失败；嵌套可选关系或图片描述符无法消费时省略该分支，保留可用主结果，不透传非法图片、不伪造空列表或完整状态；根实体直接使用的图片字符串损坏仍失败。照片实体可同时包含页面链接和图片：例如详情 `cover.url` 是照片详情页，保留为业务链接；`cover.image.*.url` 才改成运行器图片路径。不是把 `cover` 下所有 URL 都改写或拒绝。

不伪造 TMDB 的 `page/results` 包装、评分尺度或 ID；也不把 server 的数据库缓存、`cache_status` 和反爬挑战求解器移入本运行器。需要登录／网页验证时明确返回 `WEB_INTERACTION_REQUIRED`，由后续客户端提示用户，不返回虚假的空列表；正常搜索词回显包含“验证码”等文字本身不等于验证页。

## 图片与稳定缓存身份

- TMDB：`GET /v1/tmdb/images/{size}/{file}`。
- 豆瓣：`GET /v1/douban/images/{source-image-path}`，图片规格已在来源路径中。
- 豆瓣已知图片别名只用于生成上述稳定身份，不限制图片域名。其他 HTTP(S) 图片或带签名 query／userinfo 的图片保持完整 URL，按配置应用 imageProxy；不丢认证参数，也不新增任意 URL 的运行器代理路由。
- 图片请求使用与 JSON 相同的开放 HTTP 入口和请求相关性，不需要会话访问凭据；上游 API 凭据不附在图片 URL query。
- 成功 HTTP 200 为上游图片原始二进制流，保留必要内容类型／长度等头，不使用 JSON／Base64，也不返回外部 Location。错误在发图片头之前返回 HTTP 502 的模块错误信封；开始传输后失败则终止连接，不向图片字节混入 JSON。
- 图片入口核对 MIME 与内容前导，拒绝伪装为 `image/*` 的 JSON／HTML 错误页；前导字节放回流中原样发送，不先缓冲整张图片。探测窗口固定 4 KiB，在窗口内无法识别的无尽空白／未闭合 XML 序言返回 `UPSTREAM_FORMAT`，这是预读资源边界，不是图片总大小限制。SVG 的 XML 声明、注释及 DOCTYPE 只作文本识别，不加载 DTD 或执行实体。完整图片解码仍由原生图片加载器负责。
- 每个 metadata 模块持有仅用于上游图片 GET 的独立 HTTP／HTTPS keep-alive agents。完整流释放 request／response，不销毁已归还池的 socket；取消、失败及未读完的重定向响应撤销当前请求并等待资源实际关闭。JSON 业务请求经 `@meowfilm/runtime-bridge/transport` 的模块私有 keep-alive 传输。模块关闭先停止准入、关闭 JSON 传输并等待在途工作，再排空图片流并销毁 agents，等待两类连接池的 socket 关闭。
- 图片路径不含代理域名、运行器端口、会话 token 或内存随机映射。修改 imageBase 后，旧路径未命中缓存的请求立即走新配置；已开始的请求完成它自己的配置快照。重启后同一路径仍可还原，不依赖之前抓取的数据驻留内存。
- 原生客户端以相对路径为运行器图片缓存键；仅发请求时拼接当前运行器 baseUrl。不能用含临时端口的完整 URL 做稳定键。TMDB 尺寸或豆瓣路径规格不同的图片仍是不同缓存项。
- 原生缓存淘汰、资源内容变化和正常失效策略不改变。图片响应使用 `Cache-Control: no-store`，不把上游 HTTP 缓存规则当成原生资源缓存身份。

JSON 请求和图片流都可取消；模块关闭会取消上游，并等待已受理工作／图片资源真实排空。数据请求不自动重试；TMDB 跟随 HTTP 重定向并保留本次显式请求头。豆瓣由来源适配器逐跳处理、按 Cookie Domain/Path/Secure/expiry 选择 Cookie，最多五跳；仅真实响应的登录／挑战内容报告需要交互，不按目标域名或路径名称阻止请求。图片重定向由运行器内部处理，最多五跳；图片请求本来不使用 API 的 Cookie/token。HTTP(S) 目标允许本地、非回环、自定义主机与标准 URL userinfo，不按域名或降级拒绝访问。

Windows 运行器图片 GET 使用独立的可复用 handler；两个 `ReadImageAsync` 重载均沿用同一请求相关性、取消、超时和在途 owner，关闭时取消请求、释放两类 handler 并等待已受理工作排空。未读完的图片响应直接关闭连接，不在后台继续排空；业务 POST／上传继续使用禁止连接复用的 handler，保持防隐式重放边界。

## 错误边界

模块错误码：

| code | 含义 |
| --- | --- |
| `INVALID_REQUEST` | 参数、设置、路径或资源引用的格式不合法 |
| `CLOSED` / `CANCELLED` | 模块关闭／请求取消 |
| `NETWORK_ERROR` | 上游网络失败 |
| `NOT_CONFIGURED` | 请求官方 TMDB API 时未提供凭据 |
| `AUTH_FAILED` | TMDB 数据请求返回 HTTP 401／403；网页验证仍优先报告 `WEB_INTERACTION_REQUIRED` |
| `UPSTREAM_HTTP` | 上游 HTTP 失败或重定向未能终结 |
| `UPSTREAM_FORMAT` | 响应格式不符或图片入口返回非图片 |
| `WEB_INTERACTION_REQUIRED` | 豆瓣登录／网页验证要求 |
| `STORAGE_ERROR` | 数据库读写失败；失败后重新读取当前已提交行，不重放未知提交 |
| `CORRUPT_STORAGE` | 当前配置、数据库结构或 identity 损坏／不支持；保留现场 |
| `STORAGE_CONFLICT` | 设置写入或并发提交发生 revision／CAS 冲突 |
| `PERMISSION_DENIED` | native 所有权模式拒绝 HTTP 修改配置 |

协议／会话错误仍使用 `runtime.http.v1` 的错误码。来源独立；一方失败不隐式调用另一方或合并数据。

iOS／Windows 通过二进制图片通道消费稳定相对引用，普通外部 HTTP(S) 图片也不设域名／回环访问门禁；设置存储按上述所有权边界区分，不复制凭据持久化。douban provider 由正式 App 装配并供 film 复用；搜索范围以[共同契约](../common/film/search.md)及上述端侧文档为准。

## Film 元数据缓存边界

`film` 的 data owner 使用共享缓存 SQLite（`storage-v1/meowfilm-cache.sqlite3`）中的 `metadata_cache_entries`、组件槽、类型化实体、有序关系及受限扩展节点。按完整请求身份（含设置 revision、query、图片尺寸）异步查询；缺失或不可用缓存为 miss，正常回源，不识别、迁移或兼容历史文件。有效命中的组件完整度、TTL 和身份规则保持不变。

首次按需读取后，生产者的成功／失败结算只使用已捕获状态和当前内存；外部已取得的 seed 也只合并内存状态。成功结果和刷新失败的 stale/error 先在共享有界内存缓存结算，持久发布不参与请求结果等待。写入由 metadata owner 按 provider 排序，在单个事务中提交所选缓存项及其组件关系，失败仅输出不含请求／凭据的诊断；不是无主后台任务。失效按 provider 或缓存身份删除关系行，不遍历文件目录。缓存不授予权限，也不改变业务设置的严格事务错误语义。

配置变更更新当前配置 revision 与缓存复用范围，后续请求按新配置发起；已经发出的普通短请求自然完成，不因设置保存而中断或等待其排空。缓存行删除失败不否定已经成功的 provider 设置回执；删除失败后，本 owner 不再从该 provider 的持久缓存恢复数据，直到后续清理确实成功；期间只使用当前内存结果或回源，防止重读未删除的失效条目。显式 `film.data.invalidate` 仍报告实际删除失败，不能把未完成的物理清理宣称为成功。关闭先停止业务准入并撤销生产者，再排空已受理缓存发布；关闭不是清缓存，成功保存的结果可供新 owner 复用。
