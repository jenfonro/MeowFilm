# Windows 音乐设置呈现契约

## 所有权与页面

`MusicSettingsPageController` 消费 `MusicPreferencesService`、`MusicExclusionService`、`MusicQueueService` 和 `MusicSongService`；`MusicSourcesSettingsController` 负责音源管理，`MusicAccountsController` 负责真实账号操作。视图只投影已确认状态并提交用户意图，不维护第二份偏好或持久化 writer。

`MusicSettingsView` 在同一个 `SettingsScroller` 中直展六个区块，顶部分类只定位对应锚点，不切换二级页面：

| 区块 | 锚点 | 内容 |
| --- | --- | --- |
| 平台账号 | `accounts` | 导入导出、内嵌 `MusicAccountsView`、网易／QQ／酷狗账号、播放上报开关及收藏／歌单同步 |
| 音源管理 | `sources` | 内嵌 `MusicSourcesSettingsView`，内置平台与已安装脚本的启停、检测、编辑、更新和删除 |
| 音质与播放 | `quality` | 音乐首页目录源（网易云／酷狗）、起播目标音质、音质与空间音频优先顺序 |
| 搜索与元数据 | `search` | 歌曲／歌单搜索平台与高级设置、唯一「清空搜索历史」按钮、歌词／封面平台优先顺序 |
| 歌词与外观 | `appearance` | 在线歌词、桌面歌词单双行与两种配色、播放器跟随歌曲／固定配色、歌单样式 |
| 错源管理 | `exclusions` | 当前队列歌曲、音源、平台及添加按钮组成行内添加栏；虚拟化排除列表逐行恢复 |

音乐首页目录源只控制首页与频道，不改变账号、搜索、音源启停或当前媒体。错源添加不打开弹窗，恢复排除不自动播放或启用来源。搜索设置的 `Enabled` 保留自身顺序，与显示 `Order` 独立；移动显示行不重建启用顺序。搜索发现页不提供第二个清空入口。

通用设置包含外观、窗口行为、快捷键、缓存控制、数据管理。音乐设置持有音乐首页目录源、播放器配色与歌单样式；全局主题及全局图片缓存控制仍归 Desktop。`MusicCacheSettingsView` 贡献播放缓存管理，清理歌词和音频等音乐缓存，保留全局图片。

## 保存、结算与反馈

设置修改直接通过 `MusicPreferencesService` 的异步方法提交 SQLite WAL 事务，按各记录 revision CAS 结算，成功后才安装权威状态。冲突读取权威状态，不自动重放写入。反馈开关同样由该服务保存，网易 `wy`、QQ `tx` 与酷狗 `kg` 各自独立；`MusicFeedbackService` 按真实开关决定上报。

关闭或隐藏设置页不取消已发出的保存，也不等待旧保存才能导航。发起操作前捕获窗口根；成功调用 `NoticeOutlet.Clear(windowRoot, settingKey)`。发生 `COMMIT_UNKNOWN`，或页面关闭后保存失败时，通过 `NoticeOutlet.PostPersistent(windowRoot, message, settingKey)` 将持久错误送达窗口顶部，后续同项成功再清除。旧回执不回填已退休的控件，未确认草稿不成为后续请求配置。

普通状态和操作结果使用统一通知，页面不插入粘滞状态说明。普通文字使用系统常规字体 Normal，标题通过字号区分。内容与列表采用原生滚动与虚拟化，尺寸变化只影响布局，不读取业务或重建内容。

## 优先级与颜色

`SettingsPriorityList` 共用于搜索、音质、空间音频和元数据平台。每行提供独立开关与行内「上移」「下移」按钮；首行禁上移、末行禁下移，移动通过 `MoveRequested` 提交相邻目标。排序不通过拖拽、浮动行或手势计时器实现。可选项补全只影响展示，不因此启用或改写未编辑值。

「起播目标音质」保留 `request` 和既有逐档回退语义。播放器固定色及桌面歌词色使用 `desktop:ColorSelection`，支持预设与不透明 `#RRGGBB`。共享 `ColorPickerDialog` 经 `DesktopModalHost` 编辑草稿，确认才提交，取消／Esc／隐藏不写入；失败恢复权威值。歌词和封面列表共用同一元数据平台策略。

## 音源管理

`MusicSourcesSettingsView` 使用声明式 `ManagementList` 行模板，列出三内置平台及本地／网络脚本。源类型取决于实际导入方式，启停与健康状态分开。内置网易云 `wy`、QQ `tx`、酷狗 `kg` 独立保存启停；关闭只限制该平台官方音频，不限制脚本同平台能力、搜索、账号或歌词／封面。

网络源经 `NetworkSourceDialogView.ShowAsync` 添加，编辑由 `DesktopModalHost` 承载；本地源可多选 `.js` 文件。安装事实、源码及 guest KV 归公共音乐模块。管理列表的选择只决定操作对象，不保存全局来源类型、音源顺序或播放平台。检测只取得声明平台的固定样本链接，不下载音频或改变播放。

`MusicScriptOwner` 是薄调用适配，不设 25 秒硬超时。离页或候选已满足只停发后续请求，已在途短请求自然结算；脚本停用、授权撤销和模块关闭遵守真实生命周期。新增、更新、启停和删除确认成功后才通知来源变化。

播放器「查看更多」展示当前 `MusicSourceSession` 的缓存候选，显式加载更多才继续发现。关闭面板停发后续发现，已在途短请求可完成并保留结果；换歌后的回执不更新新歌。

## 账号文件与登录

平台账号区的「导入导出」菜单提供独立账号文件操作。`MusicAccountTransfer` 是整机与独立账号文件共用的白名单编解码器，账号条目统一为 `[{ platform, userId, credentials }]`。整机 `meowfilm.settings` 导入离线直写未验证态，无二次冲突弹窗，联网后刷新资料；独立 `meowfilm.music-accounts` 导入保留覆盖／跳过／取消询问和联网验证。文件外层契约见[共同账号文件](../common/music/account-transfer.md)。

`MusicAccountLoginDialogView` 是独立登录模态内容。账号表保留稳定平台行，扫码状态由 `MusicAccountsController` 管理；等待扫码及正常取消不反复发送错误通知。凭据、文件路径和原始异常不进入页面。

## 播放器交互

普通底栏和完整播放器共用同一 `MusicPlayerView`，底栏保持 80 DIP。`desktop:SeekBar` 在上方叠层提供时间胶囊、2→8 DIP 悬停扩轨与渐变，装饰不改变底栏布局。音质与播放模式使用原生 `MenuFlyout`；`PlayerMenuInput` 按活跃按钮身份判断当前菜单，异步回执同时核对加载状态及歌曲身份。

搜索高级设置、登录、源编辑、颜色编辑和 `MusicSourcePickerDialogView` 共用窗口居中的 `DesktopModalHost`。操作错误统一通过 `NoticeOutlet` 发布，不能由控件内存状态伪装保存成功。
