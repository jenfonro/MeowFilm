# 原生公共图像

AppHost 创建唯一共享 `SQLiteArtworkDiskStore`（管理 `meowfilm-cache.sqlite3` `cached_images` 表与单层 `<dataRoot>/resources-v1/artwork/` 目录，受共享配置 `app_cache_settings.image_cache_limit_mb` 约束，默认 `0` 不限制、无 30 天 TTL，设为具体容量时按 `updated_at_ms` 执行字节级 LRU 淘汰）并创建全局唯一 `ArtworkService`，显式注入音乐、影视与小说域。`ShellWindow` 按窗口 `XamlRoot` 关联注入的 `IArtworkLoader`，`ArtworkImage` 优先使用显式 `ArtworkImage.Loader` 或所属窗口关联的 `ArtworkService`；未注入时不发网。

`ArtworkImage` 是普通 WinUI `Grid`，内部由 `SpriteVisual` + `CompositionSurfaceBrush` 承载按目标尺寸选取的 Mipmap 级表面（`ArtworkPixels` 经 `ID3D11Device` 上传完整线性 Mipmap 链至设备级共享 `CompositionGraphicsDevice` 的 `CompositionMipmapSurface` 并保留按级 `CompositionDrawingSurface`（`GetDrawingSurfaceForLevel`）；`ArtworkImage` 通过 `GetMipLevelSurface` 结合 `CompositionBitmapInterpolationMode.Linear` 绑定到 `CompositionSurfaceBrush`，并在 `SizeChanged` 时重新评估），暴露 `HasImage`、`Address`、`DisplayIdentity`、`ResourceSlot`、`Stretch`、`ShowRetry`、`AspectRatio`、`RawPaletteBrush`、`PaletteBrush`、`TopPaletteBrush`、`HasTopPalette`、`SmartCrop` 与 `BottomFade`。`IArtworkLease.Image` 返回不可变的 `ArtworkPixels`：后台 Skia 解码／缩放使用 `SKMipmapMode.Linear` 预滤波落入单一原生非托管缓冲（最长边不超过 512px，`NativeMemory` + `SKPixmap`，零托管 LOH `byte[]` 分配），一次计算三色取色结果；`ArtworkPixels` 同时暴露 `AspectRatio` 与后台构造阶段计算的 `FocalY`（约 64×96 下采样的梯度／对比度／饱和度显著性重心叠加偏上先验、抑制底部 15% 标题带，钳制在 `[0.12, 0.55]`，随缓存复用）。首次呈现时在应用 UI 线程上传完整 Mipmap 链至设备级共享 `CompositionGraphicsDevice`（`CompositionMipmapSurface`）后立即释放 `NativeMemory` 暂存缓冲；后续租约直接复用同一 GPU 表面。`CompositionGraphicsDevice.RenderingDeviceReplaced` 触发确定性 TDR 恢复：重建图形设备、调用 `ArtworkService.ClearMemory()` 失效损坏表面并通知已挂载 `ArtworkImage` 重新解码上传。

- **智能裁切**：`ArtworkImage.SmartCrop` 为真、原图为竖版（`AspectRatio < 1`）且当前容器为横版（宽大于高的 `1.15` 倍）时，将 `CompositionSurfaceBrush.VerticalAlignmentRatio` 设为 `FocalY`，否则回到 `0.5`，并在 `SizeChanged` 时重算；保持 `UniformToFill` 满铺，不产生黑边或模糊底。
- **底部渐隐**：`ArtworkImage.BottomFade` 为真时把 `SpriteVisual.Brush` 换为 `CompositionMaskBrush`（`Source` 为图片表面画刷，`Mask` 为显式 `MappingMode = Relative`、`StartPoint=(0,0)`、`EndPoint=(0,1)` 的 `CompositionLinearGradientBrush`，`0..0.48` 不透明、`1.0` 全透明），与任意浅／深／主题色／高对比背景融合；`ReleaseVisuals` 释放遮罩画刷与渐变画刷，无泄漏。
- **地址不变即复用**：`ArtworkImage.Restart()` 在已有租约、当前地址与 `DisplayIdentity` 匹配且 `displayedAddress == Address` 时直接返回，不重置画布、不触发闪白；资源集合（`ArtworkItemsScope` 解析出的 `ArtworkItemResource` 列表）实际变化时才触发重启，忽略 `IsSelected` 等无关 UI 属性通知。

`ArtworkImage.NoCoverTemplate` 是可选的按需模板入口：仅在未提供图片地址且没有已加载图片时创建占位宿主并显示；没有选用模板的图片实例不创建占位宿主，有地址的加载、失败与成功状态不会被空封面内容覆盖。能力侧共享资源键为 `MeowFilm.Artwork.NoCoverTemplate`，共享图形／配色资源由 `Shared/Theme/CapabilityTheme.xaml` 与 `CardBrushes.xaml` 提供。`CatalogCard` 与 `NovelReaderIntroView` 消费 `ArtworkImage.NoCoverTemplate`（`MeowFilm.Artwork.NoCoverTemplate`）。

当前消费者是音乐目录/歌单卡片、歌曲封面及播放器背景、影视海报和卡片，以及小说封面（统一接入 `SQLiteArtworkDiskStore`）。当前歌曲只按已保存元数据平台策略选择精确录音已有的公开封面；不按标题猜另一个版本，不读取未保存草稿，不改变实际播放或歌词来源。

音乐播放器由 `MusicPlayerAppearance` 按队列 occurrence 与歌曲身份持有一份封面选择，迷你与全屏共用。起播优先复用歌曲已有且属于启用平台候选的封面；同曲候选增加、音源与音质变化时，只要当前 URL 仍在允许候选中便保留。已接受的跨平台录音快照可补充缺图；图片确实加载失败时才按保存的平台顺序尝试其他不同 URL，同一次选择不循环重试失败地址。候选耗尽保留错误与显式重试，成功重试后继续保留该图。切歌重建选择，明确修改元数据偏好重新应用策略，禁用平台不能从已接受快照重新进入。当前封面就绪前保留已有配色，按整图面积取色。队列变化时随当前曲预热相邻曲封面与配色，普通列表继续仅在首度可见时加载。SMTC 复用取得的封面字节。超过 4 MiB 的图片仍可解码展示，不写图片磁盘缓存。

图片传输、完整字节读取及编码输入解码不设 4 MiB 总量拒绝；缩略图最长边 512、原图维度 16384 且总像素 32M 的解码预算保持。共享解码内存缓存按 64 MiB 像素字节管理并以双向链表维护 O(1) LRU，不设图片条数上限；编码磁盘缓存写入前检查单项不超过 `MaximumCacheEntryBytes`（4 MiB），更大的合法图片可显示并复用解码内存但不写磁盘缓存。

客户端不设固定的下载或解码并发槽，同一资源键共享在途单飞请求（Single-Flight，单次上游请求 30s 超时）。调用方离页、滚出视口、容器回收或同卡换图时，仅取消本地等待而不取消已在途的图片下载，让其完成解码、写入内存与 `SQLiteArtworkDiskStore` 后台落盘；仅显式清空缓存或关闭实例时取消并物理排空在途工作与后台落盘。

读取顺序为活动租约／解码内存、共享磁盘缓存（`SQLiteArtworkDiskStore`）、网络/运行器；内存命中支持 `TryAcquireCached` 同步零闪烁复用，磁盘命中只正常解码、不联网。磁盘缓存保存上游原始编码字节（不重编码、不存 Base64），所有磁盘文件读写与删除严格在 SQLite 写事务之外执行，文件丢失或大小不符时自动清理索引并回源。

请求原生直连，禁止默认 Cookie／代理，逐跳只解析实际 HTTP(S) 地址，不按公网／私网／localhost／`.local`／端口或 HTTPS 转 HTTP 阻断访问。合法 URL userinfo 用于该次请求的 Basic Authorization，URL 不设任意长度准入。无可执行 SVG 或外部文件解析。

当前格式为 PNG/JPEG/GIF/WebP 静态缩略图；损坏、超限、其他格式明确失败。全部格式通过已锁定的 SkiaSharp 及 Windows 原生库在后台解码，从实际字节识别格式；解码前按 PNG chunk 长度遍历到完整零长 `IEND`，JPEG／GIF 核对格式结束标记，WebP 核对完整 RIFF 长度，不接纳 partial image。网易云 `p1`～`p4.music.126.net`／`music.163.net` 的无查询数字 ID 静态图片在 HTTP 传输边界使用 `param=512y512` 请求缩略图，共享缓存仍使用原图片身份；相对路径 `/v1/{tmdb,douban,source}/images/...` 原样保留作为缓存键。

视口由 `DesktopViewport` 消费 WinUI 原生 `EffectiveViewportChanged`（结合显式 `SetHostVisible` 或可见性桥接），首次进入可视区域完成准入后即退订视口事件，不遍历祖先 `ScrollViewer`。页面暂时隐藏时保留已加载租约与图像；同卡 `DisplayIdentity` 不变而切换 `Address` 且未同步命中缓存时保留旧图直至新图完成。加载失败保留简短错误状态，临时失败可显式重试。

在线歌词归 `MusicLyricsCache`（30 天 TTL、单条 1 MiB 上限），音频归音乐音频缓存，两者均不拥有图片索引或全局图片容量。音乐清空播放缓存保留全局图片字节、索引和解码内存；全局图片清理仅由通用设置的清空图片缓存动作管理。

列表项稳定身份可在容器回收期间保留图片租约，重新绑定时同步复用已缓存资源；控件及直接父级最大有效尺寸乘以 rasterization scale 不超过 128px 时自动使用 `Compact`（128px），否则使用 `Regular`（512px）。完整 Mipmap 在后台预生成；`SmoothTransition` 默认为关闭；启用后可对异步加载的图片使用 240ms Composition 淡入或交叉淡化。同步命中内存缓存或列表保留租约时直接呈现，不执行淡入。SQLite LRU 访问时间每分钟最多触碰一次，并将待触碰资源约 1.5 秒合并为单次写事务。

## 图像资源预算

Artwork 解码由 `SafeImageDecoder` 执行像素尺寸与总像素边界校验，超界直接失败，不以缩放或默认图像掩盖。Composition mipmap 上传按每帧预算节流：在预算内逐级提交，超预算延后到下一帧；缓存命中仍复用既有纹理，不重复上传。资源身份、解码边界和上传节拍均由共享 Artwork owner 持有。

写入和调整容量时，在淘汰事务内先应用待写访问时间再选择最旧资源；提交成功后仅移除已消费的访问时间。磁盘统计在冷启动异步读取，初始快照不覆盖后续提交；写入、删除、自愈和清空的统计均在提交成功后发布。

清空内存或磁盘缓存都会退役在途加载，并阻止失效的旧租约再次交付。仍有需求的调用方重新获取，旧解码结果不能重新入表。
