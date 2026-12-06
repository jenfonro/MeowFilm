# Windows 原生搜索设置与历史

## 职责边界

- 搜索设置和搜索历史由原生 `MusicPreferencesService` 唯一持有，不经 Node、网页后台或第二个设置服务。
- 歌曲搜索与歌单搜索分别配置：平台启用与优先顺序，以及高级设置（单次请求页数、平台并发数、缓存时长）。没有搜索模式，搜索固定请求已启用的平台。
- 设置页修改后立即保存并立即生效，不维护页面草稿、保存按钮或重新读取按钮。
- 搜索发现页可展示与重开历史；全应用唯一「清空搜索历史」按钮位于音乐设置的「搜索与元数据」区块，不提供重复清空入口。

## 当前持久格式

两项数据由 `MusicPreferencesService` 读写永久库的强类型关系表；下列 schema 1 形态是命令投影，不是内部整份 JSON 存储。

### `native-search-policy`

```json
{
  "schema": 1,
  "revision": 0,
  "songs": {
    "order": ["wy", "tx", "kw", "kg", "mg"],
    "enabled": ["wy", "tx", "kw", "kg", "mg"],
    "pages": 1,
    "concurrency": 1,
    "cacheMinutes": 60
  },
  "playlists": {
    "order": ["wy", "tx", "kw", "kg", "mg"],
    "enabled": ["wy", "tx", "kw", "kg", "mg"],
    "pages": 1,
    "concurrency": 1,
    "cacheMinutes": 60
  }
}
```

- `order` 是五个平台中任意无重复子集，保存设置的显示顺序；设置页补全可选项只用于展示，不补写或启用。
- `enabled` 是已知平台的无重复子集，可以为空，与 `order` 的成员和顺序独立；执行搜索按 `enabled` 自身顺序使用平台。
- `pages` 为每轮请求的页数（`int` 范围内的正整数），每页条数由平台适配器决定；`concurrency` 为每个平台同时进行的请求数（`int` 范围内的正整数）；`cacheMinutes` 为搜索结果缓存时长（1–1440 分钟）。
- 全新文档尚未写入该区域时返回上述当前默认值，不产生写入。
- 已存在区域按 schema 1 和实际消费分支读取；所选分支损坏明确失败，不转换、不映射、不回退默认，也不预检或递归物化未请求的兄弟分支。完整覆盖两个分支时只读取旧 schema/revision，并校验本次提交内容。

### `native-search-history`

```json
{
  "schema": 1,
  "revision": 0,
  "items": [
    { "text": "关键词", "kind": "songs" }
  ]
}
```

- 关键词修剪后去重，新记录置顶，不按数量截断；由用户显式清空。
- `kind` 只接受 `local`、`songs`、`playlists`。
- 实际搜索文本的无效字符、控制字符或非法 Unicode 明确失败，不设本地文本长度配额；未消费字段不作为门禁，已有设置扩展保留。

## 原生协议

- `music.search.settings.get {kind?}`：读取唯一当前设置；指定 `songs` 或 `playlists` 时只返回对应分支及 schema/revision。
- `music.search.settings.save { ifRevision, songs, playlists }`：以完整当前状态执行 CAS。
- `music.search.history.get {}`：读取历史及 revision。
- `music.search.history.record { text, kind }`：由 owner 串行去重并置顶。
- `music.search.history.clear { ifRevision, confirm:true }`：清空全部历史。

写入回执不确定或 revision 冲突时，设置消费者只读取一次当前权威状态：

- 当前状态与本次完整请求一致时接受结果，不重放写入。
- 当前状态与请求不一致时显示保存失败或已被更新，并继续使用权威状态。
- 读取失败时关闭编辑准入；不得继续用未确认的内存状态派发搜索。

## 请求生命周期

- App 初始化只读取当前搜索设置，不预取搜索历史；设置页或发现页首次可见时按需读取历史，同身份单飞去重，返回复用已确认结果。
- `MusicSearchController`／`MusicSearchCoordinator` 管理活跃 `(Query, Tab)`；`SearchResultsPage` 常驻独立 `MusicSearchResultsView`，不与音乐首页共用控件或路由。
- 新搜索立即切换当前查询与类型，记录历史不阻塞首次结果。只派发当前可见类型及 `Enabled` 自身顺序中的平台，`Order` 只决定设置显示顺序；修改显示顺序不重建或改排启用数组。
- 离页、切词、切 Tab 或保存新策略只停发后续请求，不取消已在途短请求、不等待旧查询排空；旧回执正常进入所属缓存，仅匹配活跃查询、类型与账号的结果可更新当前页面。后续请求直接使用已保存新设置。
- 相同查询、类型、平台及游标合并在途请求；分页记录真实游标和结束状态，不重复请求已结束页。失败只影响对应平台与搜索类型，不触发全页重载。
- 结果按歌曲或 `Card.Key` 稳定身份增量更新，保留未变集合、卡片、资源与选择，布局和滚动不触发搜索。
- 关闭设置页不取消已发出的保存；保存前捕获窗口根，`COMMIT_UNKNOWN` 或关页后失败由 `NoticeOutlet.PostPersistent` 送达顶栏，后续同项成功清除。
