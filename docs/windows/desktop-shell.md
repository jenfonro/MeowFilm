# Desktop 接线契约

Desktop 只拥有原生 WinUI 3 壳、导航/历史、设置展示、窗口及界面请求协调；不创建账号、存储、Node 或播放器。唯一 App 通过 AppHost 注入当前能力与公共页面。`IDesktopModule` 是既有能力契约名，不代表可启动的领域产品或模式切换。

## 目录结构、呈现根与窗口接缝

- `apps/windows/src/MeowFilm.Desktop/` 按职责分层组织：
  - `Appearance/` — 应用外观、颜色选择器、通用设置页（`GeneralSettingsView`）与静态侧栏背景（`SidebarBackdrop`）
  - `Artwork/` — `SQLiteArtworkDiskStore` 公共图片磁盘缓存、HTTP 读取、解码、`CompositionMipmapSurface` 按级 `CompositionDrawingSurface` 呈现及 `ArtworkImage`（实现 `IDebugImageVisual`）
  - `Contracts/` — 壳与业务模块间的最小公开契约（`IDesktopModule`、`IDesktopPage`、`IDesktopSearchPage`、`IDesktopGlobalSurfaceSource`、`IDesktopSidebarSource`、`IDesktopImmersiveSource`、`IDesktopClosePreferences`、`IDesktopStartupParticipant`、`ModuleSession` 等）
  - `Controls/` — 公共壳控件与输入协调（`DesktopPageHeader`、`DropdownPlacement`、`EqualWidthComboBox`、`FavoriteButton`、`NoticeOutlet`、`NoticeStack`、`PlayerMenuInput`、`PlayerSurfaceInput`、`SeekBar`、`LayoutPanels`、`DesktopCursor`、`DesktopButton`）
  - `Dialogs/` — 全应用唯一窗口内模态通道（`DesktopModalHost`、`DesktopModalDialog`）与壳级系统确认层（`CloseWindowDialog`、`UserDataResetDialog`）
  - `Management/` — 虚拟化管理列表基础设施（`ManagementList`、`ManagementListStatus`）
  - `MediaControls/` — 媒体控制设置与全局/应用内快捷键窗口附件
  - `Navigation/` — 导航条目与图标契约（`NavigationItem`、`NavigationIcon`）
  - `Sync/` — 中性云同步端口（`IDesktopSyncService`、`IMusicHandoffEligibleSurface`）、云同步设置页（`SyncSettingsView`）、管理员用户管理弹窗（`SyncUsersDialogView`）与连接/迁移/导入/切播确认弹窗（`SyncDialogs`）
  - `Shell/` — 按职责分为 4 个子目录：
    - `Shell/Window/` — `DesktopWindow`、`NativeCaption`、`DesktopTrayIcon`、`DesktopTrayIcon.Native`、`DesktopSystemSettings`、`ShellWindowStartupSize`
    - `Shell/Coordinators/` — `ShellModuleCoordinator`（模块与公共页挂载/串行请求/导航历史及恢复）、`ShellSidebarCoordinator`（主导航与分组同步/自定义侧栏）、`ShellInputCoordinator`（快捷键与焦点/指针保护）、`ShellCloseCoordinator`（关闭偏好/托盘/退出编排）、`ShellSearchCoordinator`、`ShellSurfaceCoordinator`（播放器详情与队列的准入/挂载/动画/退休）
    - `Shell/Views/` — 窗口壳 `ShellWindow.xaml(.cs)`（页头、公共页、设置及数据重置交互）、`ShellNavigationGroupHeader`、`ShellSearchScope`、启动与失败重试窗口 `StartupSurface.xaml(.cs)`
    - `Shell/Debug/` — `ShellDebugAdapter`
  - `Theme/` — 公共资源字典入口 `Theme.xaml`（含 `MeowFilm.PopupFlyoutPresenter`/`BareListViewItem`/`BareGridViewItem`/`GroupHeaderItem`）、`Typography.xaml`、`FilterChrome.xaml`、`ContentTemplates.xaml`、滚动条样式与中性视觉／高对比辅助（`DesktopVisual`、`DesktopTheme`、`SystemAppearance`）
  - `Viewport/` — 基于 `EffectiveViewportChanged` 的首次视口资源准入机制（`DesktopViewport`，首次进入视口后立即退订 `EffectiveViewportChanged` 并复用 `DesktopVisual.ObserveVisibility` 共享祖先监听）
- `DesktopWindow` 继承 `Microsoft.UI.Xaml.Window`；`ShellWindow` 的 `WindowFrame`／`PresentationSurface` 是唯一应用内容根。能力、公共页、页头插槽、侧栏贡献及全局表面均返回 `Microsoft.UI.Xaml.FrameworkElement`。影视页的 `SwapChainPanel`、音乐完整播放器、队列、模态弹层与通知处于同一 WinUI／Composition 呈现树，遮挡由树内 `Canvas.ZIndex` 决定，不设置视频内容 HWND 或控制条追位窗口。
- 窗口公开 `Handle`、`Root`、`Resources`、`Title`、`Show`／`Hide`／`Activate`／`Resize`、`WindowState`、可取消的 `Closing`、`Closed`、`Deactivated`、`VisibilityChanged` 及 `SessionEnding`。`AppWindow.Changed` 过滤纯窗口移动事件（仅响应 `DidSizeChange`、`DidPresenterChange`、`DidVisibilityChange`）；`NativeMessage` 采用不可变数组快照转发，避免高频 Win32 消息分发产生托管分配。调用方设置 `Content` 后调用幂等的 `AttachRoot()`，绑定树内 owner 和公共字体；`DesktopWindow.GetWindow(view)` 只沿当前树解析所属窗口。
- `NativeCaption` 使用 `OverlappedPresenter.SetBorderAndTitleBar(hasBorder: true, hasTitleBar: false)` 保留 Win11 原生圆角、阴影、缩放边框与 Aero Snap，并仅通过 `InputNonClientPointerSource` 统一写入 `TopBorder`、`Caption` 与 `Passthrough` 物理像素区域（不叠加重复的 `WM_NCHITTEST`、内容桥接子窗口子类化或基于 `FindWindowEx` 的子 HWND 尺寸/显隐调整）；模态层打开时清空 `TopBorder` 与 `Caption` 并将整窗客户区设为 `Passthrough`，彻底清零顶部拖动热区。`ShellWindow` 在右上角自绘紧凑圆角高亮三键容器 `WindowCaptionButtons`（`Canvas.ZIndex="45"`，纵向居中于 64 DIP 页头，悬停／按下仅点亮 28×28 圆角高亮块；常规浅色壳体使用 `RequestedTheme="Light"`，全屏音乐播放器打开时切换为 `RequestedTheme="Dark"`，非激活态降透明度；最大化/还原字形随 `WindowState` 同步）。普通 Win32 顶层窗口系统集成通过 `SetWindowSubclass` 接收消息，不保留 WPF `WindowChrome`／`HwndSource` 可视壳。
- 请求 owner 通过 `MeowFilm.Threading.OwnerDispatcher` 使用同一 Windows App SDK `DispatcherQueue`；调度任务保留完成、异常、排队取消与关闭拒绝语义，计时器由所属队列创建。调度器关闭不等待业务任务；进程内替换由各业务 owner 在关闭队列前完成所需排空。XAML 窗口、控件、资源、输入和动画由 WinUI 持有。

## 导航、页头与全局表面

- 只有一套统一侧栏、内容入口、设置入口和 App 页头。侧栏顶部分割线上方按 App 注册顺序显示音乐、影视、小说及公共页面入口（如「历史」`HistoryPage`），点击媒体入口进入各 owner 声明的第一条首页，点击公共页面入口激活对应 `IDesktopPage` 且不改变分割线下方的当前模块导航、「我的」分组或模块侧栏贡献；下方导航及“我的”分组仅展示当前活跃模块 owner，不重复首页入口。能力仍由原实例持有，媒体或公共页选择不重建业务服务。`NavigationItem.IconData` 与 `IDesktopPage.IconData` 可提供线框图标；未提供时沿用符号字形。`IDesktopPage.TryGoBackAsync` 允许当前公共页在退出回历史栈前先消化内部二级视图返回。`IDesktopSidebarSource` 可贡献 owner 自有的侧栏内容及有界设置请求，切换模块时仅挂载当前贡献，设置请求只接受当前 owner，窗口关闭退订；小说据此显示真实启用书源及导入入口。
- 侧栏条目按 owner 与 route 保留 `ShellNavigationEntry` 身份，实际元数据变化通过属性通知更新；普通导航集合、分组集合及其 `CollectionViewSource` 由壳稳定持有。初次订阅、`Navigation` 源替换及当前源的成员通知只同步对应 owner；普通页面请求开始和完成不触发侧栏内容同步。隐藏 owner 的变化更新其条目，实际切换 owner 时才更新可视投影；成员增删或移动不重建未变化的条目、分组与组头操作，展示切换不临时清空选中项；单选高亮由选择恢复维护，点击导航通过 `ItemClick` 按实际点击项直接派发，不依赖选择变化事件。
- `ShellWindow` 持有窗口标题、系统按钮、导航／搜索请求及其 owner；`DesktopPageHeader` 是可独立复用的贡献呈现组件，拥有标题、插槽、动作的视觉布局、源订阅及操作生命周期。同一返回／前进控件树进入组件 `Navigation`，同一搜索框进入 `Center`，不复制控件或搜索状态。当前页面通过 `IDesktopHeaderSource` 提供标题、有类型操作和内容插槽；`DesktopHeaderAction` 可提供可选 `glyph`，页头将其呈现为圆形 `MeowFilm.IconButton`，未提供时呈现文字动作。普通能力主视图的搜索准入用于登记全局搜索 owner。
- 普通页面保留 64 DIP 页头内容边界（`CaptionDragRegion` 与 `HeaderChrome` 高度 64 DIP，右上角紧凑三键 `WindowCaptionButtons` 纵向中心统一对齐在 `Y = 32 DIP`）；`HeaderChrome` 右侧为自绘三键留出 136 DIP 安全右边距，使品牌标识、导航、搜索、设置入口与右上角三键保持同一纵向中心（不保留无功能铃铛按钮与搜索框内快捷键提示文本）。侧栏宽 216 DIP。`DesktopPageHeader` 通过 `DesktopPageHeaderPanel` 测量导航／标题、`CenterSlot` 与贡献动作三个区域；常规宽度下搜索框相对于整个页头容器保持几何对称居中，右侧操作增减不改变其水平中心，最高宽 430、高 34 DIP，输入文本与图标在盒内垂直居中。窄窗口按两侧控件之间的实际剩余区间收缩，不覆盖导航、贡献动作或窗口按钮。播放队列位于页头下方（`Canvas.ZIndex="30"`），自绘三键（`Canvas.ZIndex="45"`）位于其上，非命中瞬态视觉覆盖层 `TransientOverlay`（`Canvas.ZIndex="80"`，`IsHitTestVisible="False"`）位于三键与搜索历史之上、单一优先级栈模态宿主 `ModalHost`（`Canvas.ZIndex="90"`）与顶部通知叠加层（`Canvas.ZIndex="100"`）之下；`ShellWindow` 通过 `DesktopVisual.SetOverlayCanvas` 在窗口根绑定该中性画布并于窗口关闭时解绑清空，业务层经 `DesktopVisual.FindOverlayCanvas` 按 `XamlRoot` 获取而不产生反向依赖。
- caption 交互区域由 owner 显式提供：Shell 登记返回、前进、搜索字段、`PageHeaderHost`、`CaptionBar` 及覆盖层控件（`WindowCaptionButtons`、`PlayerDetailBackButton`、`ModalHost`、`NotificationOverlay`）；`DesktopPageHeader.CaptionInteractiveRegions` 仅提供当前前后插槽与动作区。`NativeCaption` 将这些可见区域（及页头以下整块客户区）转换为物理像素同步至 `InputNonClientPointerSource` passthrough，不递归扫描整棵控件树；全屏表面（如全屏音乐播放器）打开时同步调用 `RefreshImmediate()` 排除下层页头控件，全屏模态层打开时清空 `TopBorder` 与 `Caption` 热区；全屏播放器退场保持表面拦截直至动画完成回调再折叠并刷新 `NativeCaption`，同时屏蔽 `Ctrl+K`/`Ctrl+F` 搜索聚焦，保证顶栏空白区域保持原生拖动与顶边缩放且不会透传至下层搜索框。
- Shell 在首次显示前按主显示器整屏物理像素计算默认窗口并换算为 DIP；高 DPI 启动默认尺寸为 `1240×800` DIP，最小可调整尺寸为 `900×580` DIP，均按当前窗口 DPI 约束，不以较小历史值覆盖。`Resize` 将 DIP 交回物理窗口尺寸，`DisplayArea.WorkArea` 和 `AppWindow.Move` 完成首次居中；`WM_GETMINMAXINFO` 约束最小跟踪尺寸。
- 页头贡献绑定组件持有的展示代次和取消边界。切页、设置、关闭或换源时先撤销旧操作准入、订阅与插槽；卸载时释放这些资源，重新加载读取当前贡献并建立新代次。已访问能力的内容树隐藏保留不延长其页头生命周期，壳按展示切换显式退休页头，不等待内容树卸载；通过不透明位置恢复历史同样经过请求的页头代次边界。源事件在 UI dispatcher 上核对源和代次，切走再返回同一源也拒绝旧事件；同源刷新保留同一插槽实例及其编辑／焦点状态，替换的动作项不能再执行。动作触发页面切换后由页面请求自己的生命周期接管，旧页头令牌和迟到完成不能覆盖新标题、操作或状态。
- 模块属性通知只按壳实际消费的导航、视图、标题及可选侧栏／沉浸属性调度到 UI 队列；导航仅同步成员，播放器替换仅更新播放器与全局表面准入，当前展示变化才重新呈现壳。普通播放进度、歌曲等业务属性由其绑定消费者处理，不触发壳读取；页头贡献通过 `HeaderChanged` 更新，浮层操作通过 `GlobalSurfaceRequested` 接收。同一展示代次、顺序和动作实例的页头刷新保留动作项与按钮，只更新实际变化的启用态；真正替换／重排动作或退休展示时才更新动作集合，执行时仍检查当前准入。
- 设置页的标题显示在返回按钮右侧，其内容插槽紧随标题，不使用右侧页头操作区；设置分类共用 `SettingsTabHost` 与 `MeowFilm.SettingsTab`，以单一滑动指示器呈现选中项并随横向滚动标签同步裁剪；通用设置提供 `appearance`、`sources`、`cache`、`sync`（`SyncSettingsView`）、`data`、`window`、`shortcuts` 分区，数据导出前先弹窗选择是否包含音乐平台账号；二级导航栏保留底部分割线与内容间距，使用 `MeowFilm.SettingsNavigationBar` 的边距及内边距契约；所有普通内容区都直接衔接紧凑页头，不再叠加额外顶距。
- `ShellWindow` 在冷启动就绪与真实后台/最小化切回前台时通知 `IDesktopSyncService` 触发前景同步，并按 `IMusicHandoffEligibleSurface`（音乐首页、歌单频道及搜索结果全部/单曲/歌单标签）在异步探测前后复核表面可见且无遮挡弹窗，命中对端 10 分钟内活跃播放队列时弹窗询问切换本机续播；同一条对端在播信息按 `(平台, CurrentEntryId, CurrentTrackTitle, CurrentTrackArtist)` 仅消费一次（`consume-once`，不含 `UpdatedAtMs`，切页或 5 分钟心跳续期不重复弹窗，仅对端切新歌、停播重播或切换连接后重新提示，非允许页绝不提前消费）。
- `DesktopHeaderContribution.Slot` 接受页面自有的 WinUI `FrameworkElement`；`SlotPlacement` 支持 `Automatic`／`Leading`／`Trailing`。自动布局在显示标题时把插槽放在标题后，否则放在右侧动作前。页面可自行组合标签、筛选或多行内容并选择插槽位置，组件不读取页面身份。组件调用方以 `headingFallback` 选择显示标题，普通页面的标题继续只更新窗口及内容无障碍名称，不新增可见标题。设置集成通过 `PageHeaderHost` 访问其标题／插槽，不在窗口保留旧布局名称别名。
- 搜索框只存在一份。App 装配 `IDesktopSearchPage` 时，壳通过其 `Targets`／`SubmitAsync` 将不透明目标与关键词送到同一公共结果页；页头 `SearchTargetId`／`SearchContextId` 只提供上下文默认值，不含业务分派。仅页面／结果分类变化自动联动目标，普通刷新不覆盖手选；手选不提交、不改输入。未装配公共搜索页的消费者保留原搜索 owner 入口。设置及从设置进入的设置型公共页隐藏并禁用搜索。模块草稿按 owner 与 route/search 隔离；公共搜索页单独保留未提交草稿与 `Query`，播放返回不会把它写入原模块草稿。
- `IDesktopSearchPage.ContentOwner` 允许应用将 owner 原有视图投影进公共页，进入时从原主宿主解除，`Deactivate` 时归还；没有第二份控件树。该 owner 在公共页内仍可发出其普通内容导航。公共页以 `Destination.PageId` 与模块不透明位置一起进入同一历史序列，返回／前进按历史恢复原页，不另存 origin 或使用返回搜索捷径。具体四分类与影视／音乐编排属于 Capabilities 的[统一结果页](film-search.md)，Desktop 不依赖业务类型。
- 能力 View、SettingsView、PlayerView 及已访问的 `IDesktopPage` 公共页面均由各自 owner 持有，不因导航重建。壳在首次访问时挂载能力主视图或公共页宿主，设置视图在首次打开时挂载；已访问的主／设置树与公共页切换离开时停用页面活动态并隐藏宿主（`Visibility.Collapsed`），保留可视树、已加载图片租约、选择和滚动，返回时直接恢复显示。未访问的能力或公共页不挂载、不初始化业务。页面激活在切换可见呈现前先完成目标页面的同步状态准备。隐藏表面的图片监听、动画、分页及业务读取由对应组件／领域 owner 停用，壳拒绝非当前能力的普通导航意图；`DesktopPresentation.IsVisible`、`IsHostVisible` 与 `IsHiddenToTray` 分别表达实际内容可见、宿主被选中以及托盘隐藏状态（`DesktopVisual.IsPresentationVisible` 沿视觉树祖先核验 `DesktopPresentation.IsVisible`，供瞬态视觉反馈判断源元素是否处于当前有效呈现层）；普通半透明 `DesktopModalHost` 浮层不压制底层页面及全屏音乐详情／队列的 `DesktopPresentation.IsVisible` 渲染可见性（仅系统级模态、全屏详情或队列抽屉遮挡对应下层表面），而跨端音乐接力、搜索历史收起与快捷键拦截仍独立消费 `IsAnyModalOpen`；播放器仍按独立 owner 准入。
- 全应用只有一个固定底部 `PlayerHost`。壳保留最近一个提供非空 `PlayerView` 的能力作为播放器 owner：切到不提供播放器的影视／小说能力、普通公共页或设置页时继续挂载同一实例，切到提供新播放器的能力时才替换 owner；owner 后续替换或撤回 `PlayerView` 时同步刷新。Windows 设置页与小说阅读器均保留左侧导航栏、页头与底部 `PlayerHost`（小说阅读器在主窗口内容区打开，另支持弹出为独立 `NovelReaderWindow` 辅助窗口）；仅当非设置、非公共页实现并启用沉浸模式（`IDesktopImmersiveSource.IsImmersive` 为真）时，壳才折叠侧栏、`HeaderChrome`／`PageHeaderHost` 与底部 `PlayerFrame`，令 `ContentRegion` 跨 `Row 0..1` 铺满全窗，`WindowCaptionButtons` 按 `IDesktopImmersiveSource.IsImmersiveDark` 切换 `Light`／`Dark` 主题，`NativeCaption` 通过 `IDesktopImmersiveSource.ImmersiveCaptionRegions` 放行沉浸顶栏控件点击并保留其余顶栏拖拽区，退出沉浸模式后恢复同一实例。
- 完整播放器页（`PlayerDetailSurface`，`Canvas.ZIndex="20"`）与播放队列（`QueueSurface`，`Canvas.ZIndex="30"`）由当前播放器 owner 的 `IDesktopGlobalSurfaceSource` 提供，可在影视、小说、普通公共页及设置页上直接唤出（无需先退出设置页）；播放器发起的已声明音乐路由也可从这些页面返回其 owner。仅沉浸模式与窗口关闭期间拒绝播放器浮层。普通底栏、详情和队列复用同一播放身份、队列、进度事务和播放引擎，不维护第二套播放状态。
- 播放器页整体挂在 `PlayerDetailHost`（`PlayerDetailSurface` 显式声明 `RequestedTheme="Dark"`），覆盖窗口全部布局行。首次入场直接挂载播放器基座并开始整个表面的滑入；封面、取色和歌词分别由原 owner 异步加载，不是展开或关闭的前置条件。歌词区原位显示加载转圈、歌词或一行“暂无歌词”，真实失败保留错误语义，不将这些内容状态发成全局通知。关闭取消当前读取，迟到回执不能重新展开或改写新身份。详情、自有底部播放条及收起入口属于同一个表面，图像持有至实际卸载；最小化、最大化／还原和关闭按钮由 `ShellWindow` 顶层自绘 `WindowCaptionButtons`（`Canvas.ZIndex="45"`，全屏态切换为 `RequestedTheme="Dark"`）统一持有，不复制到播放器业务控件。详情页底栏不显示重复的小唱片及其占位，普通页封面入口保留。普通页面侧栏、右侧内容和底栏在下方保持挂载、尺寸及样式，退出恢复原页面，不挪用其底部控件。页面退出退休自身拖动和弹层。
- 频道横向分页和播放器详情可在各自视图内部保留滚动、歌词、筛选、焦点和转场状态，不建立第二套普通页面菜单或页头。
- Navigation 在 UI dispatcher 修改，route 在能力内唯一；内部事件绑定实际订阅实例，隐藏/关闭/旧展示代次的意图拒绝，不依赖全局总线。
- 显式导航／搜索成功且未取消后，壳通过 `IDesktopModule.CaptureNavigationLocation()` 捕获 owner 不透明字符串，与原请求的 Value/IsSearch 一起保存；同 query 的本地／在线搜索由 owner 位置区分。模块历史的返回和前进通过 `RestoreNavigationAsync(location, cancellationToken)` 原样交回位置，不重放显式搜索／导航；公共页历史按 `PageId` 激活原 PageSession。返回成功才保存离开的目标，前进成功才消耗目标；新显式导航成功清除前进分支。设置、队列和全屏播放器暂时禁用但不消耗前进，公共页不再禁止历史前进。历史只保存能力、原请求、位置和可选公共页 ID，不复制控件树，不解析 owner 字符串；领域 owner 检验保留状态、账号及数据有效性。恢复与其他请求在各自模块会话内共享串行、取消、超时、重试和迟到回执所有权；不同会话的慢请求不阻塞彼此。影视实例保留和读取恢复见[播放页](film-playback.md#页面保留与读取恢复)。
- 可选 `IDesktopNavigationRetention` 接收 UI dispatcher 上的不透明位置集合：实际返回／前进历史、当前模块／设置返回位置，以及在途或可重试的恢复目标；公共页不再另设 origin 保留项。隐藏模块的陈旧 `Current` 不算导航入口。owner 另外保留自己当前选择的资源，并自行释放既非当前选择也无导航入口的状态；壳不解析位置、不决定领域缓存。
- 请求按真实能力串行，30 秒是有界观察而非终止底层任务的证明；取消、超时、替换不能让旧回调覆盖新展示。失败保留重试和必要原生通知，不把异常内容/凭据塞进页面。
- Shell 发起的初始化、导航和搜索若抛出错误，由 Shell 唯一上报；能力通过 `IDesktopModule.OperationErrorText` 只提供固定、脱敏业务错误文本，不同时发布自身通知。能力控件自行处理并结算的操作仍由其原生通知出口拥有；新的 Shell 请求撤销上一模块操作状态及迟到通知准入。存储格式错误明确失败并保留原始数据。
- 当前内容以推荐路线 `catalog-home` 开始；初始化恢复 App 必需的侧栏曲库、设置和当前队列。“我的”分组右侧的创建动作打开能力主视图内的歌单浮层，不创建第二个窗口；收藏和自建歌单详情不显示平台账号或录音身份选择。自建歌单的重命名／删除由侧栏项 `ContextActions` 右键菜单与歌单详情标题栏右侧的编辑／删除图标按钮提供，收藏详情不提供这些操作；歌曲添加目标通过歌曲上下文菜单选择。
- 公共页的受控导航核对实际注册实例、可见状态、route 和操作代次；当前 App 不装配下载管理页面、导航或后台任务。
- 退出窗口立即关闭，没有 5 秒观察门禁、继续等待／强制清理／取消退出状态机。AppHost 停止播放器及所属运行器并让数据库完成已受理事务；不等待所有业务 reader、网络请求和进程内对象析构。`ShutdownCompletion` 只记录回调结束，不冒充完整业务资源释放。

## 资源、输入与公共控件

资源入口为 `ms-appx:///MeowFilm.Desktop/Theme/Theme.xaml`，在 `apps/windows/app/App.xaml` 的唯一 `Application.Resources` 中与 `XamlControlsResources`、`FilterChrome.xaml` 及 Capabilities 公共主题字典合并；浅色应用壳（`App.xaml` 与 `ShellWindow` 的 `WindowFrame`）锁定 `RequestedTheme="Light"`，全屏播放器（`PlayerDetailSurface`）与全屏态自绘三键容器（`WindowCaptionButtons`）显式声明 `RequestedTheme="Dark"`。普通状态由公共样式和 WinUI 控件模板承载，高对比使用 `ThemeDictionaries` 的系统色。能力可覆盖明确语义色，不复制未知资源或按领域名分支。

通知由 `NotificationOverlay`（`Canvas.ZIndex="100"`）统一固定在窗口顶部正中（`HorizontalAlignment="Center"`、`VerticalAlignment="Top"`、`Margin="24,16,24,16"`），由唯一 `NoticeStack` 承载所有非模态与错误通知（已删除独立 `StatusPanel` 与 `"已取消"` 弹窗）。`NoticeOutlet.SetReceiver(root, receiver)` 与 `NoticeOutlet.SetClearReceiver(root, clearReceiver)` 登记树内通知接收与清除通道：`NoticeOutlet.Post(owner, message, identity)` 在 `owner` 已挂载且可见时向所属 `XamlRoot` 发送；`NoticeOutlet.PostPersistent(windowRoot, message, identity, ...)` 与 `NoticeOutlet.Clear(windowRoot, identity)` 支持设置页异步保存前捕获窗口根，使保存失败在设置页关闭后仍送达窗口顶部 `NoticeStack` 并在后续同项保存成功时按 `identity` 清除。通知条只保留消息与关闭动作，不承载内联重试或操作按钮（需要确认或重试的操作留在对应浮层或页面）。

全应用交互控件契约：
主题资源字典在 `Default`、`Light`、`Dark` 中统一覆写 WinUI 系统强调色为 Cobalt Blue（`#2563EB`）；高对比度保留系统强调色。管理列表通过 `UseRoundCheck` 显式选择圆形 `MeowFilm.ManagementCheck.Round` 或方形 `MeowFilm.ManagementCheck`，表头与行共用同一列宽解析规则。标准 `ComboBox` 展开时若原选中项呈现器被清空或隐藏，`DropdownPlacement` 在触发框内显示非命中镜像文字并同步垂直对齐、外边距与内边距，避免展开时文字跳动；可见的通知均可手动关闭，含持久通知。
- **原生指针光标**：`DesktopCursor` 提供附加属性 `DesktopCursor.Shape`（`Default`／`Hand`／`IBeam`），按 UI 线程缓存系统 `InputSystemCursor`，经 `UIElement.ProtectedCursor` 由系统命中测试自动选择最内层光标，不做指针事件监听或控件树扫描；可交互样式（按钮、菜单项、开关、复选框、下拉、导航项、标题栏三键、可点列表项）声明 `Hand`，输入框与密码框声明 `IBeam`（输入框内清除按钮保持 `Hand`），`Control` 在 `Loaded`/`Unloaded` 成对注册 `IsEnabled` 回调并在禁用时恢复默认箭头。`ManagementStatus` 仅在 `IsInteractive` 为真时可命中并显示 `Hand`，非交互徽章不参与命中与悬停。
- **按钮忙碌态**：`DesktopButton` 提供附加属性 `DesktopButton.IsBusy`（默认 `false`）。`MeowFilm.ButtonTemplate`、`MeowFilm.StateButtonTemplate` 与 `MeowFilm.PrimaryButtonTemplate` 直接将该属性绑定到内容宿主透明度及模板内居中 `ProgressRing` 的可见／激活状态（`BusyRing`，`15×15`，随 `Foreground`），保留按钮原测量宽度。`DesktopButton` 不搜索模板视觉树；繁忙时保持 `IsEnabled = true`（不触发 `Disabled` 视觉态），通过 `IsHitTestVisible = false` 与 `IsTabStop = false` 阻止重复提交，结束后还原此前交互值。
- **单一优先级栈模态通道**：`DesktopModalHost`（`ShellWindow` 唯一 `ModalHost`，`Canvas.ZIndex="90"`）是全应用唯一窗口内模态通道，按 `DesktopModalPriority`（`Normal = 0`、`System = 1`）在同一宿主内堆叠业务弹层与系统确认层（`CloseWindowDialog` 与 `UserDataResetDialog` 以 `DesktopModalPriority.System` 接入，不使用双模态宿主或全局禁用门 `SetModalGatesEnabled`）。`ShowDialogAsync`（经 `DesktopModalDialog` 构建标准对话框）与 `ShowSurfaceAsync`（承载自定义表单、编辑器或预览浮层，并支持可选 `showScrim: false` 无遮罩、`horizontalAlignment`／`verticalAlignment` 自定义锚定对齐以及 `constrainViewport: false` 全视口覆盖层承载）均按可用视口自动约束 `MinWidth`/`MaxWidth`/`MaxHeight`（`constrainViewport` 为真时按 `Margin` 扣除可用宽高，关闭时还原弹层原有的对齐与 `MinWidth`/`MaxWidth`/`MaxHeight`）、支持叠层呈现，并在 owner 隐藏/卸载、窗口隐藏/关闭、Esc 或允许外点关闭时回收，同时在关闭交接期间通过 `canRestoreFocus` 与焦点目标的实际可见性保护焦点恢复；所属页面离开呈现时关闭其 `Normal` 级模态，不关闭 `System` 级模态。标准对话框提交时以 `DesktopButton.IsBusy` 把主按钮内容替换为居中转圈，并禁用次要按钮与关闭按钮；统一关闭钮使用 `MeowFilm.ModalCloseButton`（`30×30`、`CornerRadius=8`、`Caption` 字号、`Hand` 光标）。
- **统一下拉**：`DropdownPlacement`（附加属性 `DropdownPlacement.Enabled`）、`MeowFilm.ComboBox`／`EqualWidthComboBox`、业务 `MenuFlyout`（`Placement="BottomEdgeAlignedLeft"`）以及顶栏搜索历史弹层统一全应用下拉在触发框正下方展开、等宽对齐，并登记当前活跃下拉状态供 `--debug` 核对 `activeDropdown`。
- **按钮、开关、复选框、输入框与收藏**：常规与主操作按钮、筛选／模式 `ToggleButton`、下拉框、菜单与无文本复选框（`MeowFilm.ManagementCheck`，`MinWidth="0"`）直接继承 WinUI 3 `XamlControlsResources` 对应 `Default*Style`／`AccentButtonStyle` 并通过轻量主题画刷覆盖配色；常规 `MeowFilm.Button` 使用保持平面描边的 `MeowFilm.ButtonTemplate`，状态胶囊按钮复用 `MeowFilm.StateButtonTemplate`；`MeowFilm.Switch` 采用 WinUI 3 标准 `CombinedStates` 状态组；`MeowFilm.TextBox` 基于 `DefaultTextBoxStyle` 使用标准 WinUI 3 模板，保留 `BorderElement`、`ContentElement`、`PlaceholderTextContentPresenter`、`DeleteButton` 与标准悬停／聚焦主题资源，`ContentElement` 与占位文本显式绑定 `VerticalContentAlignment` 与 `Padding`，基样式为 `MinHeight=36`、纯水平内边距 `12,0`；`MeowFilm.ComboBox` 设置 `VerticalContentAlignment=Center` 与 `Padding=12,0,0,0`；密码框继承 `DefaultPasswordBoxStyle` 且需显隐切换的场景将紧凑按钮置于右侧独立列不覆盖输入文本；`FavoriteButton` 统一全应用心形收藏图标按钮样式（未收藏 `\uEB51`，已收藏 `\uEB52` 语义红 `#FC3D49`，高对比跟随前景色）。
- **列表与网格容器过渡**：`Theme/Theme.xaml` 的基础样式 `MeowFilm.ListView`／`MeowFilm.GridView`（及全局隐式和派生公共列表样式）通过 `DesktopVisual.DisableContainerTransitions` 清空 `ItemContainerTransitions`，全端默认关闭容器级入场、增删与重排过渡动画。

应用菜单使用 WinUI `MenuFlyout`；`MeowFilm.ContextMenu`／`MeowFilm.MenuItem`／`MeowFilm.ToggleMenuItem`／`MeowFilm.SubMenuItem` 分别作用于 `MenuFlyoutPresenter`／`MenuFlyoutItem`／`ToggleMenuFlyoutItem`／`MenuFlyoutSubItem`，浮层不固定 `RequestedTheme`（跟随所在表面主题，播放器右键菜单显式使用深色主题），并以 `MinWidth=0`、`MinHeight=0`、`Padding=0,4` 收紧内容自适应宽度；菜单项与子菜单使用常规字重与紧凑模板（勾选列 `14` DIP 加 `6` DIP 间距）并声明 `Hand` 光标。图标、快捷键文字、勾选、子菜单及键盘访问沿用对应原生控件，不重造 WPF 菜单模板。文本控件的编辑菜单由 WinUI 提供，不拦截或重建剪贴板、拼写／IME 操作。窗口级 `PlayerMenuInput` 只协调当前菜单与队列的互斥和释放，按当前按钮身份判断 `IsCurrent(anchor)`，不保存数字票据。异步菜单回执核对控件仍加载、锚点仍活跃及当前歌曲身份后才呈现；菜单项使用原生 `MenuFlyout`。

底栏空白使用 `PlayerSurfaceInput` 配对同一轮左键 Down/Up，按下时记录活跃窗口及浮层／队列状态；按钮、滑条等不通过此准入。`DesktopWindow.NativeMessage` 观察窗口的 `WM_MOUSEACTIVATE`、原生按下和取消消息，WinUI 根监听按键、指针释放及取消；鼠标激活窗口的那一轮只激活，关闭层不使本轮重新准入，不使用延时冷却。队列事实登记在当前 `XamlRoot`，已活跃窗口中按下底栏空白关闭队列并消费该轮。释放 `PlayerSurfaceInput` 时取消资格并退订窗口／根事件。

`QueueSurface` 是同一根内的 WinUI `Border`，设置 `CornerRadius=12`、`ThemeShadow` 与 Z 平移，`QueueHost` 挂载 owner 的真实列表。圆角内容、阴影和跨层遮挡由 WinUI 合成，不使用另一个透明窗口。队列业务的行、播放和删除动作由原 owner 持有；详情、队列及模态层打开时底部播放器宿主继续挂接并复用同一 `MusicPlayerView`，仅详情关闭时归还底栏宿主；圆角与前景像素须在真实桌面运行与 `--debug` 截图中核对。

全应用不提供普通文字悬停提示，包括按钮说明、歌名／片名全称、截断简介、音源信息和禁用内容说明；仅保留进度条的时间预览。显式例外：通用 `CatalogCard` 仅在影视卡片消费方声明启用且片名实际发生省略截断时提供悬停 `ToolTip` 展示完整片名（小说卡片不启用标题悬停提示）。控件的无障碍名称、菜单、内容预览和真实操作错误通知不受影响。

普通页面由窗口提供应用渐变背景，侧栏通过静态背景镜像与轻白层区分区域并保留右分隔线，内容区和底部 `PlayerFrame` 保持透明；播放器页由其根视图提供当前封面派生背景（高对比时为系统窗口色），详情与自有底部播放控件透明。播放控件只通过 `Capability.Player.*`（前景、正文、次要正文、悬停、按下、进度轨道）适配所在底色，播放器页仅为自身底部控件替换这一组；弹层是独立浮层，保留自己的表面色。

`MeowFilm.OverlayScrollViewer`（定义于 `Theme/Theme.xaml`）使用 WinUI `ScrollViewer` 的原生 overlay 滚动条，纵向 `Auto`、横向 `Disabled`。指针、触摸、键盘、自动隐藏、高对比和动画由 WinUI 及系统设置管理，不保留 WPF 输入预处理、私有 thumb 捕获或自建 900ms／160ms 时钟。

全应用字体默认由 Desktop 的 `Theme/Typography.xaml`／`Theme/Theme.xaml` 拥有，普通文字使用 WinUI 的 `XamlAutoFontFamily` 和常规 `Normal`，正文默认 14 DIP；代码侧权重使用 `Microsoft.UI.Text.FontWeights.Normal`。标题、按钮、选中态与歌词不加粗，层级只通过字号区分；图标使用线框 Path 或专用符号字体，正文不继承图标字族。`DesktopTypography.Install` 在窗口创建时幂等安装资源，`AttachRoot` 应用根控件默认；阅读器正文的用户字体、字号与加粗仍由阅读器负责。字体光栅化、布局取整和透明表面合成使用 WinUI，不保留 WPF `TextOptions` 或强制 ClearType／灰度策略。

侧栏项 `MeowFilm.NavigationItem` 禁用系统默认焦点轮廓（`UseSystemFocusVisuals="False"`），保留绑定到实际 owner／目的地的无障碍名称。搜索输入、图标、类别选择与竖向分隔位于同一字段；`Ctrl+K` 和 `Ctrl+F` 聚焦同一输入，普通 Enter 通过唯一壳入口提交。类别选择由唯一的 `ShellSearchScope` 持有，使用 `Button` 与原生 `MenuFlyout`；入口宽 92 DIP，标签在左右等宽图标槽之间居中。放大镜是不接收输入的图形，点击图标或类别均打开同一菜单，没有独立搜索按钮；类别选择只更新 `SelectedValue`，不提交搜索或改写输入。菜单宽度跟随入口，使用 `BottomEdgeAlignedLeft` 相对整个搜索字段下置，保留 Invoke／ExpandCollapse 自动化语义，并向 `DropdownPlacement` 登记活跃态。
- 顶栏 `SearchBox` 通过元素级 `ThemeDictionaries` 覆盖 `TextControlBorderBrushFocused` 为 `MeowFilm.Brush.Border`（`Default`／`Light`），聚焦态不再出现 Cobalt Blue（`#2563EB`）强调边框；显式保留空 `HighContrast` 字典，高对比度沿用系统聚焦边框，不改动全局 `Theme.xaml` 的输入框聚焦资源。
- 顶栏全局共用搜索历史由 `ShellWindow` 的 `SearchHistorySurface`（`Canvas.ZIndex="40"`、与 `SearchInput` 等宽、位于搜索字段正下方）呈现，数据来自注入的 `IDesktopSearchHistory`（`AppSearchHistory` 读写 `windows_app_search_history`），`ShellSearchCoordinator` 持有 `SearchHistoryRow` 增量同步行集合、键盘高亮、定位与画刷；`SearchHistorySurface` 登记进 `NativeCaption` 的 overlay 控件以更新 passthrough，并随展开／收起向 `DropdownPlacement` 登记 `search-history` 活跃下拉快照。搜索历史滚动区高度按窗口可用高度动态夹紧（`80..264` DIP），队列浮层宽度按窗口宽度动态夹紧（`280..386` DIP）；搜索框、搜索类别、历史行统一使用 `MeowFilm.Font.Size.Compact`（`13`），侧栏品牌角标为 `28×28` 圆角 `14`。

全局搜索的 `SearchResultsPage` 常驻独立 `MusicSearchResultsView`，仅绑定音乐搜索状态，不抢占或重挂音乐首页 `MusicView`。公共搜索页根内容占满窗口，顶部分类栏以 1490 DIP 最大宽度居中并与下方内容左基线对齐；内容区滚动条贴齐窗口右缘，影视与小说仅以滚动触底哨兵自动分页（当前结果数为 0 时不触发），不提供「加载更多」按钮，空态与不可用状态在内容区居中显示。

音乐普通底栏与完整播放器共用同一 `MusicPlayerView` 实例，主题随所在表面切换为 Light／Dark。进度控件为 `desktop:SeekBar`，顶部叠层承载悬停预览，底栏布局保持 80 DIP。完整播放器关闭时，外层透明 `PlayerDetailSurface` 保持静止并持续覆盖全窗吸收点击；仅内部内容执行 360ms 下滑，动画完成折叠后才恢复非客户区命中。

## 验证边界

Desktop 运行期调试接口见[Windows Debug 模式](debug-mode.md)，共同协议见[跨端 Debug 模式与调试接口](../common/debug-mode.md)。

## 页头与搜索范围

`DesktopPageHeader` 的来源通知在当前来源订阅及呈现 lifetime 内生效；同一来源再次呈现时，通知读取当前贡献，来源切换或卸载后不再刷新旧页头。搜索分类上下文变化与选择器更新分别处理：进入综合上下文不改当前范围，进入具有具体目标的分类时按 `SearchTargetId` 同步；结果页选择分类由其既有映射驱动，不额外提交搜索。搜索范围文字采用与输入一致的系统字体、字号和常规字重并垂直居中。

## 通用外观与主题

- AppHost 注入 `IDesktopAppearance`、`IDesktopCachePreferences`（`AppCachePreferences`，读写 `app_cache_settings`、`owner_revisions` 键 `'app.cache'`）与可选 `IDesktopDataManagement`，壳在模块设置类别之前提供“通用”（含外观、缓存控制、数据管理、窗口行为与快捷键）。通用页不伪装成业务模块；“缓存控制”顶部提供统一的「图片缓存」上限选择（预设 `不限制`、`128 MB`、`256 MB`、`512 MB`、`1 GB`、`2 GB` 及导入自定义正整数 MB）与「清空图片缓存」动作，统一约束与清理音乐、影视、小说三域图片缓存；影视设置在硬盘缓存关闭时提供「内存缓冲大小」（默认 `512 MB`），与 `libmpv` 的内存缓冲上限联动。业务通过 `IDesktopGeneralSettingsSource` 贡献外观与其余缓存控制内容，壳仅负责区域切换，设置返回仍恢复最初页面且不重放导航。
- `AppAppearance` 通过 `NativeDatabase` 读写 `packages/storage/schema/data/windows/40_windows_app.sql` 的 `STRICT` 表 `windows_app_appearance(singleton, theme_color)`，使用 `owner_revisions` 的 `app.appearance.v1` 整数 revision 做 CAS。无记录时采用默认外观；读取失败由 `HasLoadError` 封闭编辑准入并允许重读，保存失败经统一通知上报。保存成功后发布新外观，已受理事务在关闭前结算；同进程重置先封闭 owner 再释放存储。
- `MeowFilm.Brush.AppBackground` 只属于壳的普通页面背景。默认纵向渐变为 `#E4F2FC/#EBF5FC/#F5F8FB/#F7F9FC`，位置 `0/.24/.58/1`，从浅蓝过渡到近白，底部不再变深；自定义色按各层固定权重着色，保留浅底与中性过渡，不铺纯色。存储的 `themeColor` 与默认选择标识 `#E6F3FB` 不变，不重置用户已保存的主题。普通页主操作为 Cobalt Blue（`#2563EB`），错误、删除、收藏心形及平台标识可保留语义红。
- `SidebarBackdrop` 是轻量静态背景镜像控件，监听并同步 `ApplicationBackground` 的 `Background` 属性，叠加 40% 白色轻层（`SidebarTint`）、右侧分隔线与主内容侧 30 DIP 透明交界渐隐（`SidebarEdge`）；无全窗实时离屏模糊开销，缩放与拖动窗口时不产生额外离屏重绘或前景采样污染。装饰不接收输入，随侧栏退出沉浸画布；卸载退订源属性监听。高对比初始呈现和后续切换均隐藏 `SidebarMaterial`、`SidebarTint` 与 `SidebarEdge`，回退系统窗口背景和系统边界色。
- 影片播放页与其他普通页面透明透出同一 AppBackground，不再由海报生成环境色或铺满信息区。全屏音乐播放器与小说阅读器保留独立专用画布及各自的用户配色、夜间和背景设置；音乐底栏背景/进度仍跟随歌曲或固定播放器配色；主播放／暂停圆形按钮使用主题半透明 `MeowFilm.Player.ButtonBackground` 与当前主题前景色。视频像素区及视频浮窗保留黑底，高对比仍优先系统资源。
- `FloatingSurface`、`ItemHover`、`ItemSelected`、`InputSurface` 仅在 `Default`／`Light` 资源字典中使用同一 appearance owner 的可更新浅色画刷；`Dark` 与 `HighContrast` 使用各自主题字典的资源，避免浅色浮层画刷覆盖原生暗色菜单。可用按钮和交互高亮使用强调色系，禁用状态与系统高对比资源保持各自语义。AppHost 当前只装配一个 Shell 和一个 appearance owner；重复的浅色 Theme 字典共享可更新的 `SolidColorBrush`，调色直接更新 `Color`，不复制主题设置或遍历控件树。
- 公共 `MeowFilm.ComboBox` 与设置派生样式共用 `MeowFilm.SettingsComboItem` 并启用 `DropdownPlacement.Enabled`；弹层在触发框正下方展开，选项保留字体、悬停、选中、禁用及高对比状态，最大高度由 `MaxDropDownHeight` 控制。需要等宽的选择器使用 `EqualWidthComboBox`，不以长标签撑开弹层。
- `MeowFilm.SettingsScrollViewer`（定义于 `Theme/Theme.xaml`，继承 `MeowFilm.OverlayScrollViewer`）用于设置页和其中列表，使用 WinUI 原生滚动条且不创建空闲计时器。

## 媒体快捷键设置

- AppHost 先加载 `AppMediaControlSettings`，再通过 `ShellWindow` 唯一生产构造器注入 `appearance`、`closePreferences` 与 `mediaControls`。壳只读 `MediaControls` 暴露同一 `IDesktopMediaControlSettings`，将其交给通用设置的“快捷键”区域和窗口附件；“窗口行为”继续使用同一关闭偏好 owner。Desktop 设置不依赖音乐能力，不创建播放器或全局键注册。
- `AppMediaControlSettings` 读写 `40_windows_app.sql` 的 `STRICT` 表 `windows_app_media_controls(singleton, global_enabled, system_media_enabled)` 与 `windows_app_media_bindings(action, position, local_key, local_modifiers, global_key, global_modifiers)`，同一事务更新 `owner_revisions` 的 `app.media-controls.v1` 整数 CAS。`action` 使用媒体动作枚举名称，键名使用 `Windows.System.VirtualKey`，修饰键使用 `Windows.System.VirtualKeyModifiers` 位值；键与修饰键成对为 NULL 表示清除绑定。八个动作各有一项，翻译动作的全局绑定为空。
- 默认两开关开启，彼此独立。应用内键依次为 `Ctrl+P`、`Ctrl+Left`、`Ctrl+Right`、`Ctrl+Up`、`Ctrl+Down`、`Ctrl+L`、`Ctrl+D`、`Ctrl+T`，对应播放／暂停、上一首、下一首、音量加、音量减、喜欢歌曲、打开／关闭桌面歌词、源译文显隐；前七项的全局键在应用内键上增加 `Alt`，翻译全局列不提供编辑。
- 无设置行时使用默认值；读取失败撤销输入及编辑准入，通过 `NoticeOutlet` 通知并允许显式重读。保存核对上次读取的 owner revision，冲突或存储失败如实报告；草稿在提交成功前不发布、不自动重放。偏好快照不可变，保存成功后才通知输入及系统媒体消费者。
- 通用页沿用原有 32px 左右边距和设置滚动条。“功能说明／应用内快捷键／全局快捷键”展示八行；按钮可通过键盘及自动化访问，录制在当前 WinUI 根的 `PreviewKeyDown`／`PreviewKeyUp` 消费候选按下、长按与释放，并隔断 Shell 固定导航。纯修饰键不提交；Esc 取消、Tab 离开、Delete／Backspace 清除。候选可即时保存并结束视觉编辑，但同一 `IsRecording` 保持至所消费的候选／控制键全部释放，期间不恢复全局注册；候选保存中保留输入按钮的焦点资格，避免控件禁用导致提前失焦。失焦、隐藏、卸载、窗口停用或显式取消输入会话均可立即释放该状态，保存中同样可清理。内部不同动作跨局部／全局重复、`Ctrl+F`、`Alt+Left`、裸 Esc／Space 均拒绝保存，同一动作共享局部／全局组合允许。冲突就地显示并通过通知反馈，键位始终恢复权威值。
- `IsRecording` 和 `GlobalErrors` 仅为运行时状态，不持久化。设置 UI 不探测、不推测占用；运行时附件以 `SetGlobalErrors` 发布真实注册结果，行内保留“热键被占用”或其他具体错误。重新检测只通过 `RequestRegistrationRefresh` 事件请求附件，设置未恢复、全局关闭或正在录制时不发出请求。
- 媒体设置位于 `AppShutdown.sharedParticipants` 首位，其后依次为外观和关闭偏好。同进程重置先同步令 `IsAvailable=false`，撤销编辑、输入及录制准入，封住全部系统媒体请求（包括 Pause／Stop）和自定义快捷键，再等待已接受保存实际结算；外观或关闭偏好保存未结算不能延后封口。退役是单向过程，失败不重新开放旧代输入；只有新装配的 owner 才重新接收工作。关闭询问及隐藏到托盘不进入真正退出准备，继续遵守各自开关。启动失败同样由生命周期所有者排空设置后才释放存储。

`ColorSelection`、设置下拉框和栏目间距资源由 Desktop 共用，业务设置页只负责提供选项和提交至各自 owner。

## 系统托盘与关闭选择

- Windows App 注入唯一 `IDesktopClosePreferences`。主窗口的标题栏关闭、播放器页关闭和 Alt+F4 使用同一关闭入口；默认询问「最小化到托盘」或「退出」，可勾选「记住我的选择」。取消或 Esc 不保存、不退出；未勾选只执行本次操作。普通最小化按钮仍最小化到任务栏。
- 通用设置的「窗口行为」提供「每次询问」「最小化到托盘」「退出应用」。设置和关闭提示都提交到同一 owner；设置立即保存，关闭提示记住选择时必须收到保存成功后才执行动作。保存失败保留可操作界面及统一错误通知，不把草稿当成已保存偏好。
- `AppClosePreferences` 读写 `40_windows_app.sql` 的 `STRICT` 表 `windows_app_window(singleton, close_behavior)`，值为 `ask`、`minimizeToTray` 或 `exit`。无记录采用 `ask`；保存使用 `owner_revisions` 的 `app.window.v1` 整数 CAS，存储失败保留原记录并允许重读。设置在运行期间提交，已受理数据库事务在 App 退出前实际完成。
- Shell 拥有托盘实例，在 HWND 可用后注册。Windows App 编译期嵌入 `apps/windows/app/Assets/AppIcon.ico`（与 EXE 及安装器共用正式产品图标），托盘复制窗口的原生图标并独立释放，不依赖 `dotnet.exe` 宿主图标。最小化到托盘仅隐藏主窗口，保留播放、系统媒体会话、自定义全局快捷键、运行器和窗口状态；媒体开关仍独立生效，恢复时还原此前正常／最大化状态。隐藏前必须确认图标可用，注册失败保持窗口可见并提示。
- `ShellWindow.IsHiddenToTray` 只读发布这一次托盘隐藏事实，先于子视图可见性变化置位，恢复显示前复位。Film 仅据此保留已有实际输出、当前 occurrence 和媒体通道；准备中无输出不保活，恢复不重新开播。普通页面离开停止原生输出，显式 PiP 可继续保留；整进程退出请求停止输出，同进程重置仍确认原生资源排空。
- 托盘主激活恢复主窗口；「显示主窗口」「退出」使用原生 `HMENU`／`TrackPopupMenuEx`，键盘、外观、高对比、位置和取消由 Windows 系统菜单负责。菜单打开期间创建零尺寸、无 XAML 内容的 Win32 `STATIC` tool-window 作为前台 owner，结束立即销毁；主窗口可保持隐藏，这个系统菜单辅助 HWND 不是第二个应用内容壳。Explorer 重建任务栏后重新注册，恢复失败让主窗口重新可达；真正关闭时移除通知图标并释放句柄、订阅及菜单。
- 托盘显式退出绕过询问和已记住的最小化偏好，直接执行退出。重复请求不重复弹窗或启动收尾；退出不显示清理失败等待界面。`WM_QUERYENDSESSION` 正常交给系统处理，不异步等待或否决；仅收到 `WM_ENDSESSION` 且 `wParam != 0` 时一次发布 `SessionEnding`。Shell 的 `PrepareForSessionEnding()` 幂等，AppHost 可订阅同一事件登记退出；取消的系统注销不退休应用，不因关闭偏好弹出选择。
- 未注入关闭偏好的独立 Shell 消费者继续直接使用其注入的 shutdown 回调，不生成无 owner 的窗口行为设置。实际 App 始终注入偏好。


## 数据管理与清除全部数据

设置→通用→数据管理提供“导入全部数据”“网络导入”“导出全部数据”（仅当注入 `IDesktopDataManagement` 时显示，导出/导入明文 `meowfilm.settings` v1 全部设置〔含 `general.imageCacheLimitMb`〕、网络来源地址与凭据，导入仅按需识别已知字段并跳过未知字段与局部非法项，结果通过一次性 `NoticeOutlet.Post` 提示）以及“清除全部数据”（从原缓存控制迁入，仅在 App 注入清除回调时显示）。确认浮层列明不可撤销的本机范围以及云端/外部原文件保留；默认焦点在取消，Esc 取消，打开或取消都不调用清除。确认后禁止并发提交、关闭选择和旧页面导航；不能通过失败后的取消恢复部分清理的旧代。

清理忙碌、失败、重试和退出留在操作浮层，错误使用统一通知组件。失败可重试清除或直接退出，待清除标记由下一次冷启动完成；成功由 AppHost 关闭退役 Shell 并在同一进程打开初始界面，不显示“需重启”。系统注销/关机仍遵守 OS 会话结束，不阻止系统退出。数据范围和恢复规则见[本机数据清除](protected-storage.md#清除本机数据)。

## 页面呈现与生命周期

品牌强调色唯一来源为 Cobalt Blue `#2563EB`；浅色与深色主题仅从该基色派生 token，并保持 WCAG AA 对比度。高 DPI 启动窗口最小尺寸为 `1240×800` DIP，最小可调整尺寸为 `900×580` DIP。

页头按钮使用 `MeowFilm.CaptionButton`；单行输入使用 `MeowFilm.TextBox`，`Height=34` 且 `MinHeight=34`；设置正文使用左对齐 `MeowFilm.SettingsBody`，`MaxWidth="1248"`。`MediaControlSettingsView` 保留行内热键冲突错误这一明确例外，其他统一错误和确认均经 `ModalDialogChrome` 与 `NoticeOutlet`。

侧栏 `NavigationItem.ContextActions` 提供右键菜单；滚动宿主使用 `DesktopScroll.IdleAutoHide`。模态内容由固定宽度 `ModalDialogChrome` 承载；账号二维码使用 `AccountQrBox`，徽标使用 `CircularBadge`，自定义标题栏由 `DesktopWindow.AttachCustomCaption` 接入。

## 通知时效

非持久通知默认展示 3 秒，悬停或聚焦续延同为 3 秒；设置提交、离页保存等需人工处理的错误继续使用持久通知。通知过期检查以 250ms 精度运行，不改变持久通知的关闭语义。
