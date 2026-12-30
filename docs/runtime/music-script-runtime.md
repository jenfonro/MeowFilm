# 共用原始 LX 音源契约

## 工厂与身份

`apps/runtime/modules/music-script.mjs` 导出 `createMusicScriptModule({dataRoot, hostFactory, network, download, clock, setTimer, clearTimer})`，身份为 `music@0.8.0` / `music.script.v3`。通用 `apps/runtime` 入口提供本地 HTTP；构造时取得共享数据库租约并恢复安装关系，不执行脚本或检测；源码按需从 `<dataRoot>/music/sources` 读取。

成功响应为 `{ok:true,contract:"music.script.v3",value}`，失败为 `{ok:false,contract:"music.script.v3",code}`。错误只含固定分类，不泄漏源码、凭据或异常正文。音乐无需反向 callback 端点。iOS 薄适配与生命周期见[音源管理](../ios/music.md#音源管理)，Windows 的完整源码与原生消费者见[平台接入](../windows/music-sources-playback.md)。

## 完整 HTTP 输入与业务方法

文件先上传一次完整源码：

```text
PUT /v1/music/sources/{installationId}/{sourceRevision}?basename=fixture.js
Content-Type: application/octet-stream
```

首次文件导入的 `installationId` 由调用方预分配 UUID；`sourceRevision` 是正整数，只标识该安装的完整候选，与 catalog revision 或执行 generation 无关。完整接收、UTF-8 和源码边界通过后才替换待选候选；中断或非法上传不改变安装和既有完整候选。同身份重传必须保持源码及 basename 相同。管理精确选择候选；成功候选可重复选择以得到内容不变的结果，失败试运行释放其输入，后续已上传候选保持独立。

所有业务调用以 `POST /v1/music/<operation>` 发送完整 JSON；Node 调用端的方法前缀为 `music.script.`。

| 方法 | 输入与 `value` |
| --- | --- |
| `sources.list` | `{}` → `{revision,items}`；只读安装事实，不执行脚本；网络来源同时返回 `origin.host` 与 `origin.url` |
| `sources.detail` | `{installationId}` → `{item}`；网络源详情包含完整更新地址 |
| `sources.add` | `{installationId,sourceRevision}` → `{item}`；消费完整文件候选，创建停用安装 |
| `sources.download` | `{url,installationId?}` → `{item}`；未提供时运行器分配 UUID；提供现有 installationId 时在原安装上 reconcile 更新，保留身份并恢复 UUID 关联 |
| `sources.edit` | `{installationId,name?,url?}`；只改显示名与网络地址，不改变来源类型 |
| `sources.update` | `{installationId,sourceRevision?}`；文件必须指定候选，网络只从保存地址下载 |
| `sources.rollback` | `{installationId}`；交换 current 与 previous |
| `sources.enable/disable/remove` | `{installationId}`；启用成功才保存 enabled，停用/删除退休实例 |
| `sources.check` | `{installationId}`；独立轻量检测 |
| `resolve` | `{installationId,platform,quality,musicInfo}`；一次具体音质的媒体解析 |
| `invoke` | `{installationId,siteId,operation,payload}`；返回原始业务值 |
| `close` | `{}` → `{closed:true,cleanupComplete:true}`；停止接收并清理本模块 |

`invoke` 的 HTTP `value` 就是脚本结果，包括普通 `blob`、`token`、`value` 字段；不再包一层安装身份。调用选择当前启用内容，执行前捕获 generation，返回前核对未退休。命令按实际成员取值，普通额外字段不拒绝，也不授予外部 CAS、grant、config 或 permissions 能力；请求中的 generation 不选择退休内容。旧 load/unload/status 与手工分片接口不提供兼容路径。

`resolve` 的 `value` 包含 installationId、generation、contentHash、platform、quality、url、headers、expiresAt、duration。URL 必须为 HTTP(S)，拒绝凭据 URL、试听/加密标志、禁止请求头、过期时间及相反目标身份。脚本提供的正有限时长以秒返回；候选与已知录音时长均为正数时，绝对差不超过10秒通过时长校验，超过10秒返回 `RECORDING_MISMATCH`。未提供、null 或 0 返回 `duration:null`，任一时长未知时不判录音不匹配；非数字或负时长返回 `INVALID_MEDIA_CANDIDATE`。非有限数值先由原生 `RuntimeValue` 边界拒绝，不转换为未知时长。

时长独立于音质，无法确认实测音质时仍保留已知时长供原生媒体准入检查。`quality` 只回显请求档位，不代表已实测音质。不补搜、不换源、不降级；媒体回执的 10 秒边界与[元数据归并的固定五秒基线](../common/music/smart-playback.md#歌曲身份与唯一仓库)分别消费。

公开请求与业务结果遵守64层 JSON 契约，65层拒绝；控制信封和 KV 关系不占用业务值深度。完整 JSON 不设独立总字节上限，不使用应用层 stage/control/blob、Base64 分片或 TTL 暂存。

## 安装事实与私有 KV

音乐模块按[共享 SQLite 存储契约](../common/settings-storage.md)持有脚本安装关系与私有 KV；源码文件由 `PrivateSources` 管理，脚本的文件 capability 仍由脚本宿主管理。

- `music_script_installations` 及声明、检测子关系保存 revision、UUID、名称、origin、enabled、current/previous 与平台快照。
- `<dataRoot>/music/sources/<contentHash>.js` 保存按 SHA-256 定位的不可变源码文件。
- `music_script_kv_entries`／`music_script_kv_nodes` 按 installation、site、key 保存 typed value-tree；删除安装与 KV 的事务一并提交。
- 文件/网络来源由导入操作决定，不由脚本头推断。网络地址持久保存，列表只显示 host，详情返回完整 URL。
- 客户端可保存常用列表和检测结果等读取快照；运行器仍是安装事实所有者。不读、不迁移、不双写、不删除旧原生数据，不保存脚本执行内存快照。
- 按实际选中的安装、版本、site 和 key 解码；不预检未消费的兄弟材料，局部写回保留未变关系与第三方声明扩展。实际消费的损坏材料报 `CORRUPT_STORAGE`，I/O 写失败为 `STORAGE_ERROR`，不静默重置目录或发布未落盘状态。
- 源码严格 UTF-8、非空，不设人为字节上限；允许前导 BOM，文件名为平面 `.js` basename。脚本头只提供名称、版本、作者、描述和主页元数据，版本完整保留，不按字符数量截断。

脚本 `meow.config` 固定为空对象；处理器第二参数的 `context.storage` 提供私有 get/set/delete。请求内读写固定启用，每次操作检查 scope 当前性、installation、generation、声明 site 和取消信号。startup/background 无存储权限，旧 context 不能借用后续请求的权限。

KV 不设单值、site 或安装的字节/键数配额，也不设键字符串长度配额；逐值独立验证 JSON，不把 site/安装关系计入64层业务限制。读写仍检查请求有效性、generation、声明的 site 与非空字符串键，保持安装隔离和原子持久化。

## 声明、检测与生命周期

安装的 `capabilities` 返回全部站点及完整声明，包括扩展 site/action。`sites` 仅是五平台 actions/qualitys 的界面投影；执行和验收 CLI 使用完整声明，不据五平台投影截断能力。

轻量检测为五平台各一个固定公开样本，选择声明的基础音质调用 musicUrl，只校验取链契约，不下载音频。停用源临时加载后卸载，enabled 保持不变；检测和播放拥有独立请求取消信号。持久检测仅含内容身份、时间、样本、音质、状态和固定错误码，不保存媒体 URL、请求头或凭据。内容变化使旧结果失效，不后台复检。

同安装生命周期顺序执行，catalog 提交为短同步操作；A 的下载、初始化和退休不阻塞 B 管理、调用或列表查询。有效替换、停用、删除在等待队列前取消被捕获的真实初始化/下载 owner，迟到取消不选择后继实例。LX 更新试运行失败保留原 generation 和状态；候选发布后的清理或持久化失败会退休未确认代次并明确报错。

冷启动只恢复目录，启用来源在首次 invoke/resolve/check 时惰性加载。同进程失败的 owner 或失败恢复记录不会被普通调用静默重建；列表报告 failed，可由显式 enable 或更新重试。每次调用结束且 `activeCalls` 归零时立即 retire 实例，模块级网络连接池与 SQLite 声明保留；不使用闲置定时器。

调用方取消只让调用方停止等待，调用的 scope 与能力保持到引擎调用结束；仅停用、重启、外部关闭、退出与调用方声明的截止才终止执行。网络任务仍登记到实际完成。关闭先终止真实 owner，再排空安装事务与源码下载；清理不能确认时报告 `SCRIPT_CLEANUP`。停用/删除后旧 generation 的结果和 KV 操作不能发布。

## 网络与承载

源码下载默认使用 `createSourceDownload()`（默认 `maxRedirects: 5`）。保留 HTTP(S) `.js` URL、无凭据/fragment、重定向目标沿用同一 `sourceURL` 校验、只接受200、30秒期限。源码实际传输及显式解压不设人为字节配额；取消等待 request/response/socket/解压流的真实完成。

普通 guest 网络仍使用 `createNodeNetwork`，只验证 HTTP(S) 语法，不设域名或私网授权名单，不设响应字节配额。LX request 的回调、字节和取消语义保持；followRedirect=false 禁止跳转，true 与 follow_max 遵守既有重定向上限，retry 不启动宿主重放。

LX timer、microtask 和 request 回调的调用、返回值吸收及同步／异步异常分类均受活跃来源的原执行控制；正常回调异常只诊断，退休来源的晚回调保留 session 语义且不能重新取得存储权限。网络 I/O 仍由 session 持有，失败跨线程只传安全分类，进入可信回调后才构造公开 Error；成功响应不额外包装或复制字节。

LX 使用逐实例原生线程及 QuickJS Runtime，脚本宿主来源策略为 [`scripts/script-host-native.json`](../../scripts/script-host-native.json)。客户端影视规则的独立 QuickJS 策略不属于本模块。其他来源的 [capability ABI](source-capability-abi.md) 是独立输入契约，不互换 site/action/quality 或数据权限。生命周期边界见[共用核心](script-runtime.md)，外部脚本验收见[动态验收](source-acceptance.md)。


`sources.download` 的可选 `installationId` 用于原安装的原位下载协调，不创建替代安装身份；源定义下载并提交后仍使用该 UUID。省略时才分配新 UUID。

脚本模块关闭时停止准入，排空脚本操作与下载，再物理关闭模块拥有的网络连接池。连接池释放完成才算模块关闭完成。

## 下载与最终启停意图

`music.script.sources.download` 可选接收布尔 `enabled`。替换或重新下载时，该值代表最终启停意图：明确停用的来源直接退休并提交停用状态，不先加载候选脚本；省略时沿用现有启停状态。网络来源导入不因内容未变化而绕过最终停用处理。
