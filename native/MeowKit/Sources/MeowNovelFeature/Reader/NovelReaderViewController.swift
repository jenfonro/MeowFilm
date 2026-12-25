#if os(iOS)
import UIKit
import PhotosUI
import Combine
import MeowUI
import MeowDebug

private extension UIColor {
    var novelHexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}

private final class NovelReaderRasterPayload: @unchecked Sendable {
    let page: NovelReaderPage
    let images: [Int: CGImage]
    let ink: CGColor
    init(page: NovelReaderPage, images: [Int: CGImage], ink: CGColor) { self.page = page; self.images = images; self.ink = ink }
}

@MainActor
public final class NovelReaderViewController: PageViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate, UIColorPickerViewControllerDelegate, PHPickerViewControllerDelegate {
    public override var usesPageHeader: Bool { false }
    public override var pageChromePolicy: PageChromePolicy {
        PageChromePolicy(hidesDock: true, hidesMiniPlayer: true, isImmersiveReading: true)
    }
    public let session: NovelReadingSession
    private let scroll = UIScrollView(), backdrop = UIImageView(), dim = UIView()
    private let intro = NovelReaderIntroView(frame: .zero)
    private var prevSlot = NovelReaderTileView(), curSlot = NovelReaderTileView(), nextSlot = NovelReaderTileView()
    private struct TileSlot {
        let view: NovelReaderTileView
        var configuredSliceIndex: Int?
    }
    private var tiles: [TileSlot] = []
    private var rasterizedTiles: [Int: CGImage] = [:]
    private var tileRasterGeneration = 0
    private struct ConfiguredFrameSignature: Equatable {
        let pageIndex: Int
        let inkHex: String
        let paperHex: String
        let hasBackdrop: Bool
        let imageBlockIndices: Set<Int>
    }
    private var configuredFrames: [ObjectIdentifier: ConfiguredFrameSignature] = [:]
    private var tileWindow: (first: Int, size: CGSize)?
    private let overlay = NovelReaderChromeOverlayView(), autoOverlay = NovelReaderAutoReadOverlayView()
    private let positionLabel = UILabel()
    private let scrim = UIControl()
    private(set) var sheet: UIView?
    private struct ReaderPresentationState {
        var panel: NovelReaderPanel = .none
        var menuVisible = false
        var positioning = false
        var animating = false
    }
    private struct NovelReaderLayoutTaskState { var layoutScheduled = false; var needsImageAdmission = false }
    private var presentation = ReaderPresentationState()
    private var layoutTasks = NovelReaderLayoutTaskState()
        var activePanel: NovelReaderPanel { presentation.panel }
    private var menuShown: Bool { presentation.menuVisible }
    private var positioning: Bool { presentation.positioning }
    private var animating: Bool { presentation.animating }
    private var dragStartOffsetY: CGFloat?
    private var pan: UIPanGestureRecognizer?
    private var lastTick: CFTimeInterval = 0, elapsed: CFTimeInterval = 0
    private var automaticY: CGFloat = 0
    private var automaticJumpingChapterIndex: Int?
    private var pendingTransitionAnchor: NovelAnchor?
    private var formattingAnchor: NovelAnchor?
    private var draftSettings: NovelReadingSettings?
    private var colorUpdate: ((String) -> Void)?
    private var inFlightDelta: Int?
    private var turnAnimationID = 0
    private var lastAnchorPublish: CFTimeInterval = 0
    private let clock = NovelReaderClock()
    private nonisolated(unsafe) var displayLink: CADisplayLink?
    var pages: [NovelReaderPage] = []
    var currentPage = 0

    private struct LayoutKey: Equatable {
        let size: CGSize
        let scrolling: Bool
        let font: String
        let sizePt, weight, line, paragraph, margin, width: Double
        let imageSizes: [Int: CGSize]
    }
    private var layoutKey: LayoutKey?
    private var renderedContent: NovelContent?, renderedChapter = "", renderedBackdropData: Data?
    private var imageSizes: [NovelReaderImageIdentity: CGSize] = [:], images: [NovelReaderImageIdentity: UIImage] = [:]
    private var imageFailures: Set<NovelReaderImageIdentity> = []
    private var imageTaskSlots: Set<NovelReaderImageIdentity> = []
    private var settings: NovelReadingSettings { draftSettings ?? session.feature.local.settings }
    var pageMode: NovelReadingMode {
        if activePanel == .automatic || activePanel == .paused {
            return settings.autoReadMode == .scroll ? .scroll : (settings.mode == .scroll ? .slide : settings.mode)
        }
        return settings.mode
    }
    private var readerPalette: NovelReaderPalette { NovelReaderPalette(settings: settings) }
    private var paper: UIColor { readerPalette.paperColor }
    private var ink: UIColor { readerPalette.inkColor }
    private var surface: UIColor { readerPalette.popupColor }
    private var maxScrollY: CGFloat { max(0, scroll.contentSize.height + scroll.contentInset.bottom - scroll.bounds.height) }
    var offsetY: CGFloat { min(maxScrollY, max(0, scroll.contentOffset.y)) }
    private var chapterKey: String { session.book.installationId + "\n" + (session.anchor?.chapterUrl ?? "") }

    public init(session: NovelReadingSession, themeProvider: any PageThemeProviding) {
        self.session = session; super.init(themeProvider: themeProvider)
    }
    public override func loadView() { view = UIView() }
    public override func viewDidLoad() {
        super.viewDidLoad()
        updateBackdropImage(readerPalette.isNight ? nil : settings.backgroundImage)
        view.accessibilityIdentifier = "novel.reader"
        backdrop.contentMode = .scaleAspectFill; backdrop.clipsToBounds = true
        view.addSubview(backdrop); backdrop.pinEdges(to: view)
        scroll.delegate = self; scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsVerticalScrollIndicator = false; scroll.alwaysBounceVertical = true
        scroll.isDirectionalLockEnabled = true
        view.addSubview(scroll)
        for frame in [nextSlot, curSlot, prevSlot] {
            frame.isUserInteractionEnabled = false; scroll.addSubview(frame)
        }
        view.addSubview(intro)
        intro.onShelf = { [weak self] in self?.toggleShelf() }
        intro.onPanel = { [weak self] in self?.selectTab($0) }
        intro.onStart = { [weak self] in
            guard let self, session.chapterIndex == -1, !session.loading else { return }
            jump(0)
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        let swipe = UIPanGestureRecognizer(target: self, action: #selector(panned))
        swipe.delegate = self; tap.delegate = self; tap.require(toFail: swipe)
        view.addGestureRecognizer(tap); view.addGestureRecognizer(swipe); pan = swipe
        positionLabel.font = .systemFont(ofSize: 12)
        positionLabel.textAlignment = .left
        positionLabel.numberOfLines = 1
        positionLabel.lineBreakMode = .byTruncatingTail
        positionLabel.isUserInteractionEnabled = false
        positionLabel.accessibilityIdentifier = "novel.reader.position"
        view.addSubview(positionLabel)
        scrim.backgroundColor = UIColor.black.withAlphaComponent(0.22)
        scrim.addAction(UIAction { [weak self] _ in self?.selectTab(.none) }, for: .touchUpInside)
        scrim.isHidden = true; view.addSubview(scrim); scrim.pinEdges(to: view)
        view.addSubview(overlay); overlay.translatesAutoresizingMaskIntoConstraints = false; overlay.pinEdges(to: view)
        view.addSubview(autoOverlay); autoOverlay.translatesAutoresizingMaskIntoConstraints = false; autoOverlay.pinEdges(to: view); autoOverlay.isHidden = true
        overlay.onPrevious = { [weak self] in self?.changeChapter(-1) }; overlay.onNext = { [weak self] in self?.changeChapter(1) }; overlay.onProgress = { [weak self] value in self?.seek(value) }
        overlay.onBack = { [weak self] in self?.materialize(); self?.navigationController?.popViewController(animated: true) }
        overlay.onShelf = { [weak self] in self?.toggleShelf() }; overlay.onSource = { [weak self] in guard let self else { return }; selectTab(activePanel == .sources ? .none : .sources) }; overlay.onMore = { [weak self] in self?.confirmPurchase() }
        overlay.onIntro = { [weak self] in self?.selectTab(.intro) }; overlay.onTop = { [weak self] in self?.seek(0) }; overlay.onBottom = { [weak self] in self?.seek(1) }
        overlay.onRefresh = { [weak self] in guard let self else { return }; materialize(); session.refreshCatalog() }
        overlay.onNight = { [weak self] in self?.toggleNight() }
        overlay.onCatalog = { [weak self] in
            guard let self else { return }
            selectTab(activePanel == .catalog ? .none : .catalog)
        }
        overlay.onAutomatic = { [weak self] in self?.selectTab(.automatic) }
        overlay.onSettings = { [weak self] in
            guard let self else { return }
            let isSettings = [.settings, .font, .background, .spacing, .more].contains(activePanel)
            selectTab(isSettings ? .none : .settings)
        }
        autoOverlay.onExpand = { [weak self] in self?.autoOverlay.showPanel(true, animated: true) }; autoOverlay.onExit = { [weak self] in self?.selectTab(.none) }
        autoOverlay.onMode = { [weak self] mode in guard let self else { return }; var next = settings; next.autoReadMode = mode; saveSettings(next) }
        autoOverlay.onSpeed = { [weak self] speed in guard let self else { return }; var next = settings; next.automaticSpeed = speed; saveSettings(next) }
        dim.isUserInteractionEnabled = false; dim.backgroundColor = .black
        view.addSubview(dim); dim.pinEdges(to: view)
        clock.onTick = { [weak self] in self?.tick($0) }
        let changes = Publishers.MergeMany([
            session.$book.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$chapters.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$content.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$chapterIndex.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$loading.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$error.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$automatic.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$sourceSelection.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$sourceConfirmation.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.feature.$local.map(\.settings).removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.feature.$error.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher()
        ])
        observe(changes.eraseToAnyPublisher(), whenVisible: true) { [weak self] in
            guard let self else { return }
            consumeSessionFeedback()
            if let draftSettings, draftSettings == session.feature.local.settings { self.draftSettings = nil }
            updateBackdropImage(readerPalette.isNight ? nil : settings.backgroundImage)
            layoutTasks.needsImageAdmission = true
            scheduleLayout()
        }
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(resigning), name: name, object: nil)
        }
        session.start()
    }

    private func updateChrome(animated: Bool = false) {
        let inIntro = session.chapterIndex == -1
        positionLabel.isHidden = inIntro
        positionLabel.text = session.chapters.indices.contains(session.chapterIndex)
            ? session.chapters[session.chapterIndex].name
            : (session.content?.title ?? "")
        positionLabel.textColor = ink.withAlphaComponent(0.55)
        let shouldShowOverlay = !(activePanel == .none && !menuShown) && activePanel != .automatic && activePanel != .paused
        let hasBottomSheet = [.catalog, .settings, .font, .background, .spacing, .more].contains(activePanel)
        let collapseChromeForSheet = hasBottomSheet || (!shouldShowOverlay && overlay.isCollapsedForBottomSheet)
        overlay.update(intro: inIntro, retained: session.shelfRetained, nightMode: readerPalette.isNight, hasBottomSheet: collapseChromeForSheet, surface: surface, ink: ink)
        overlay.more.isHidden = session.purchasableChapter == nil
        overlay.setPresented(shouldShowOverlay, inIntro: inIntro, animated: animated)
        autoOverlay.isHidden = activePanel != .automatic && activePanel != .paused
        autoOverlay.showPanel(activePanel == .paused, animated: animated)
        autoOverlay.update(settings: settings, surface: surface, ink: ink)
        reconcileClock()
    }
    private func toggleShelf() {
        guard !hasActivePageTask(key: "shelf") else { return }
        runPageTask(key: "shelf") { [weak self] in
            guard let self else { return }
            try await changeShelf()
        }
    }
    private func changeShelf() async throws {
        materialize()
        try await session.feature.setShelf(session.book, present: !session.shelfRetained)
        scheduleLayout()
    }
    private func toggleNight() {
        var next = settings
        next.theme = settings.theme == 6 ? 0 : 6
        next.background = ""; next.foreground = ""; next.bodyColor = ""; next.popupColor = ""
        saveSettings(next)
        if activePanel == .sources { selectTab(.sources, animated: false) }
    }
    private func saveSettings(_ value: NovelReadingSettings) {
        let captured = currentAnchor()
        let previousMode = pageMode
        draftSettings = value
        if previousMode != pageMode { pendingTransitionAnchor = captured }
        session.settingsChanged(value)
        scheduleLayout()
    }

    private func beginPositioning() { presentation.positioning = true }
    private func endPositioning() { presentation.positioning = false }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaLayoutGuide.layoutFrame
        let headerHeight: CGFloat = 20
        positionLabel.frame = CGRect(x: safe.minX + 16, y: safe.minY + 2, width: max(0, safe.width - 32), height: 16)
        intro.frame = CGRect(x: safe.minX, y: safe.minY + 48, width: safe.width, height: max(0, safe.height - 48))
        let bottomInset: CGFloat = 0
        if scroll.contentInset.bottom != bottomInset {
            beginPositioning()
            scroll.contentInset.bottom = bottomInset
            endPositioning()
        }
        let frame = CGRect(x: safe.minX, y: safe.minY + headerHeight + settings.topMargin, width: safe.width,
                           height: max(1, safe.height - headerHeight - settings.topMargin - settings.bottomMargin))
        if scroll.frame != frame {
            beginPositioning()
            scroll.frame = frame
            endPositioning()
            scheduleLayout()
        }
    }
    public override func applyTheme() {
        super.applyTheme()
        if isViewLoaded { updateBackdropImage(readerPalette.isNight ? nil : settings.backgroundImage); scheduleLayout() }
    }
    public override func pageDidBecomeVisible() {
        session.resume()
        layoutTasks.needsImageAdmission = true
        updateBackdropImage(readerPalette.isNight ? nil : settings.backgroundImage)
        (sheet as? NovelReaderSourceSheet)?.start()
        scheduleLayout()
    }
    public override func pageDidFinishAppearing() { scheduleLayout() }
    public override func viewWillDisappear(_ animated: Bool) {
        materialize()
        Task { [session] in await session.flushSettings() }
        super.viewWillDisappear(animated)
    }
    public override func pageDidBecomeHidden() {
        resigning()
        guard !isCoveredByOwnedNovelWeb(session.feature) else { return }
        (sheet as? NovelReaderSourceSheet)?.stop()
        session.suspend()
    }
    public override func pageDidBecomeInactive() {
        materialize()
        (sheet as? NovelReaderSourceSheet)?.stop()
        stopClock(); session.suspend()
        cancelObservationTask(key: "backdropDecode")
        Task { [session] in await session.leave() }
    }
    public override func shouldBeginInteractiveBack(at point: CGPoint, in view: UIView) -> Bool {
        guard super.shouldBeginInteractiveBack(at: point, in: view),
              !animating, activePanel == .none, !menuShown, sheet == nil else { return false }
        if overlay.isPresented && !overlay.bottomBar.isHidden && !overlay.progress.isHidden {
            let sliderPoint = overlay.progress.convert(point, from: view)
            if overlay.progress.bounds.insetBy(dx: -12, dy: -16).contains(sliderPoint) {
                return false
            }
        }
        return point.x <= 28 || session.chapterIndex == -1 || pageMode == .scroll || (session.chapterIndex == 0 && currentPage == 0)
    }
    @objc private func resigning() {
        materialize()
        if activePanel == .automatic { selectTab(.paused) }
        session.pauseAutomatic(); stopClock()
    }

    private func consumeSessionFeedback() {
        if let jumping = automaticJumpingChapterIndex, jumping != session.chapterIndex || !session.loading { automaticJumpingChapterIndex = nil }
        if let candidate = session.sourceConfirmation, canPresentPageAlert {
            presentPageConfirmation(title: "确认换源",
                message: "\(session.book.name) · \(session.book.author.isEmpty ? "作者未知" : session.book.author)\n\(candidate.name) · \(candidate.author.isEmpty ? "作者未知" : candidate.author)",
                confirmTitle: "确认换源", cancelTitle: "取消",
                onConfirm: { [weak session] in session?.confirmUnknownSource() },
                onCancel: { [weak session] in session?.cancelSourceConfirmation() })
        }
        if let error = session.error { session.error = nil; enqueueError(error) }
        if let error = session.feature.error { session.feature.error = nil; enqueueError(error) }
        if activePanel == .automatic, !session.automatic, !session.loading { selectTab(.paused) }
        if session.sourceSelection != nil, activePanel != .catalog { selectTab(.catalog) }
    }

    private func scheduleLayout() {
        guard !layoutTasks.layoutScheduled else { return }
        layoutTasks.layoutScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            layoutTasks.layoutScheduled = false
            guard isViewLoaded, isPageVisible else { return }
            layoutReady()
        }
    }
    private func layoutReady() {
        let displayed: NovelAnchor?
        if scroll.bounds.width > 0 && scroll.bounds.height > 0 {
            displayed = render(placement: session.consumePlacement())
        } else { displayed = nil }
        if let displayed { session.display(displayed) }
        if layoutTasks.needsImageAdmission, renderedChapter == chapterKey, !pages.isEmpty {
            layoutTasks.needsImageAdmission = false
            loadVisibleImages()
        }
    }
    private func render(placement: NovelReadingSession.ChapterPlacement) -> NovelAnchor? {
        guard scroll.bounds.width > 0, scroll.bounds.height > 0 else { return nil }
        view.backgroundColor = paper
        dim.alpha = 1 - CGFloat(settings.brightness) / 100
        view.setNeedsLayout()
        updateChrome()
        intro.isHidden = session.chapterIndex != -1
        scroll.isHidden = session.content == nil
        if !intro.isHidden {
            intro.update(session: session, theme: theme, ink: ink, isNight: readerPalette.isNight, visible: isPageVisible)
        }
        let changed = renderedContent != session.content || renderedChapter != chapterKey
        if changed {
            images.removeAll(); imageSizes.removeAll(); imageFailures.removeAll(); imageTaskSlots.removeAll()

            renderedChapter = chapterKey; renderedContent = session.content; layoutKey = nil
        }
        guard let content = session.content else {
            if !pages.isEmpty {
                invalidateTiles()
                for frame in [prevSlot, curSlot, nextSlot] { frame.clear() }
                pages = []; currentPage = 0
            }
            return nil
        }
        let key = LayoutKey(size: scroll.bounds.size, scrolling: pageMode == .scroll, font: settings.fontName,
            sizePt: settings.fontSize, weight: Double(settings.fontWeight), line: settings.lineSpacing,
            paragraph: settings.paragraphSpacing, margin: settings.margin, width: settings.contentWidth,
            imageSizes: imageSizes.reduce(into: [Int: CGSize]()) { result, entry in
                let (identity, size) = entry
                if identity.chapterUrl == chapterKey,
                   identity.key.installationId == session.contentSource?.installationId,
                   identity.key.revision == session.contentSource?.revision,
                   identity.key.bookUrl == session.book.bookUrl { result[identity.blockIndex] = size }
            })
        let reposition = pendingTransitionAnchor != nil || layoutKey != key || placement == .end || session.needsPositioning
        var displayedAnchor: NovelAnchor?
        if reposition {
            let anchor = pendingTransitionAnchor ?? formattingAnchor ?? (changed || session.needsPositioning ? session.anchor : currentAnchor())
            pendingTransitionAnchor = nil
            if key.scrolling || placement == .end { displayedAnchor = nil }
            else { displayedAnchor = anchor }
            if layoutKey != key {
                configuredFrames.removeAll()
                var typography = settings; typography.mode = pageMode
                pages = NovelReaderLayout.pages(content: content, settings: typography, size: key.size, imageSizes: key.imageSizes)
                layoutKey = key
            }
            scroll.isScrollEnabled = key.scrolling
            currentPage = placement == .end && !key.scrolling ? pages.count - 1 :
                (anchor.map { NovelReaderLayout.page(for: $0, pages: pages) } ?? 0)
            beginPositioning()
            scroll.contentSize = CGSize(width: key.size.width, height: key.scrolling ? max(key.size.height, pages[0].height) : key.size.height)
            let target = placement == .end ? maxScrollY : (anchor.map { NovelReaderLayout.y(for: $0, page: pages[0]) } ?? 0)
            scroll.contentOffset = CGPoint(x: 0, y: key.scrolling ? min(maxScrollY, max(0, target)) : 0)
            automaticY = scroll.contentOffset.y
            endPositioning()
        }
        refreshFrames()
        updateViewport()
        let actual = currentAnchor()
        if reposition && (key.scrolling || placement == .end) { displayedAnchor = actual }
        else if reposition, displayedAnchor == nil { displayedAnchor = actual }
        return reposition ? displayedAnchor : nil
    }
    private func updateBackdropImage(_ data: Data?) {
        guard renderedBackdropData != data else { return }
        cancelObservationTask(key: "backdropDecode")
        guard let data, !data.isEmpty else {
            renderedBackdropData = data
            backdrop.image = nil
            return
        }
        guard isPageActive else { return }
        renderedBackdropData = data
        runObservationTask(key: "backdropDecode") { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) {
                ArtworkImageDecoder.decode(data, maxPixelSize: 2_048, requireCompleteContainer: false)
            }.value
            guard let self, !Task.isCancelled, self.renderedBackdropData == data else { return }
            self.backdrop.image = decoded; self.refreshFrames()
        }
    }
    private func invalidateTiles() {
        tileRasterGeneration += 1
        rasterizedTiles.removeAll()
        tileWindow = nil
        for slot in tiles.indices {
            tiles[slot].configuredSliceIndex = nil
            tiles[slot].view.clear()
        }
    }
    private func refreshFrames() {
        guard let key = layoutKey, !pages.isEmpty else { return }
        invalidateTiles()
        let pageImages = images.reduce(into: [Int: UIImage]()) { $0[$1.key.blockIndex] = $1.value }
        let inkHex = ink.novelHexString
        let paperHex = paper.novelHexString
        let hasBackdrop = backdrop.image != nil
        let imageBlockIndices = Set(pageImages.keys)
        for (delta, frame) in [(-1, prevSlot), (0, curSlot), (1, nextSlot)] {
            frame.isHidden = key.scrolling || !pages.indices.contains(currentPage + delta)
            frame.transform = .identity
            guard !frame.isHidden else { frame.clear(); configuredFrames[ObjectIdentifier(frame)] = nil; continue }
            frame.frame = CGRect(origin: .zero, size: key.size)
            frame.isOpaque = !hasBackdrop
            frame.backgroundColor = hasBackdrop ? .clear : paper
            let pageIndex = currentPage + delta
            let signature = ConfiguredFrameSignature(pageIndex: pageIndex, inkHex: inkHex, paperHex: paperHex, hasBackdrop: hasBackdrop, imageBlockIndices: imageBlockIndices)
            if configuredFrames[ObjectIdentifier(frame)] != signature {
                frame.configure(page: pages[pageIndex], originY: 0, images: pageImages, ink: ink)
                configuredFrames[ObjectIdentifier(frame)] = signature
            }
            frame.setPageShadowVisible(false)
        }
        if key.scrolling { updateTiles() } else { moveFrames(0) }
    }
    private func updateTiles() {
        let height = NovelReaderTileView.tileHeight
        let firstVisible = Int(offsetY / height)
        let start = max(0, firstVisible - 2)
        let size = scroll.bounds.size
        guard tileWindow?.first != start || tileWindow?.size != size else { return }
        if let tileWindow, tileWindow.size != size { invalidateTiles() }
        tileWindow = (start, size)
        let lastVisible = Int((offsetY + size.height) / height)
        let count = max(1, lastVisible - start + 3)
        let activeIndices = Set(start..<(start + count))
        rasterizedTiles = rasterizedTiles.filter { activeIndices.contains($0.key) }
        while tiles.count < count {
            let tile = NovelReaderTileView()
            tile.isHidden = true
            tile.isOpaque = false; tile.backgroundColor = .clear; tile.isUserInteractionEnabled = false
            scroll.addSubview(tile); tiles.append(TileSlot(view: tile))
        }
        let visible = firstVisible...lastVisible
        let generation = tileRasterGeneration
        let page = pages[0]
        let pageImages = images.reduce(into: [Int: UIImage]()) { $0[$1.key.blockIndex] = $1.value }
        let pageImageRefs = pageImages.compactMapValues(\.cgImage)
        let pageInk = ink.cgColor
        let rasterPayload = NovelReaderRasterPayload(page: page, images: pageImageRefs, ink: pageInk)
        let rasterScale = UIScreen.main.scale
        for index in start..<(start + count) {
            let slot = index % count
            let tile = tiles[slot].view, y = CGFloat(index) * height
            if y >= pages[0].height {
                tiles[slot].configuredSliceIndex = nil
                tile.isHidden = true
                continue
            }
            if tiles[slot].configuredSliceIndex == index, !tile.isHidden,
               tile.bounds.width == size.width, tile.bounds.height == height { continue }
            tile.frame = CGRect(x: 0, y: y, width: size.width, height: height)
            tiles[slot].configuredSliceIndex = index
            if visible.contains(index) {
                tile.isHidden = false
                tile.configure(page: page, originY: y, images: pageImages, ink: ink)
            } else if let raster = rasterizedTiles[index] {
                tile.layer.contents = raster
                tile.layer.contentsScale = rasterScale
                tile.isHidden = false
            } else {
                tile.layer.contents = nil
                tile.isHidden = false
                DispatchQueue.global(qos: .userInitiated).async { [weak self, weak tile] in
                    let raster = NovelReaderTileView.rasterize(page: rasterPayload.page, originY: y, size: CGSize(width: size.width, height: height), scale: rasterScale, images: rasterPayload.images, ink: rasterPayload.ink)
                    DispatchQueue.main.async {
                        guard let self, let tile, self.tileRasterGeneration == generation,
                              self.tiles.indices.contains(slot), self.tiles[slot].configuredSliceIndex == index,
                              let raster else { return }
                        self.rasterizedTiles[index] = raster
                        tile.layer.contents = raster; tile.layer.contentsScale = rasterScale
                    }
                }
            }
        }
    }
    private func updateViewport() {
        guard let key = layoutKey, pages.indices.contains(currentPage) else { return }
        if key.scrolling { updateTiles() }
        let ratio = key.scrolling ? offsetY / max(1, maxScrollY) : CGFloat(currentPage) / CGFloat(max(1, pages.count - 1))
        if !overlay.progress.isTracking { overlay.progress.value = Float(ratio) }
    }
    func currentAnchor() -> NovelAnchor? {
        guard let key = layoutKey, pages.indices.contains(currentPage), renderedChapter == chapterKey,
              session.chapters.indices.contains(session.chapterIndex) else { return session.anchor }
        if !key.scrolling, let anchor = session.anchor, NovelReaderLayout.page(for: anchor, pages: pages) == currentPage {
            return anchor
        }
        return NovelReaderLayout.anchor(at: key.scrolling ? offsetY : 0, page: pages[currentPage],
                                       chapter: session.chapters[session.chapterIndex])
    }
    private func publishAnchor(force: Bool = false) {
        if !force, session.automatic, layoutKey?.scrolling == true {
            let now = CACurrentMediaTime()
            guard now - lastAnchorPublish >= 0.25 else { return }
            lastAnchorPublish = now
        }
        guard !positioning, !session.needsPositioning, let anchor = currentAnchor() else { return }
        session.display(anchor)
    }
    private func materialize() {
        publishAnchor(force: true)
        session.savePosition()
    }
    private func currentImageIdentity(for index: Int) -> NovelReaderImageIdentity? {
        guard let content = session.content, let source = session.contentSource,
              content.blocks.indices.contains(index), let url = content.blocks[index].src else { return nil }
        return NovelReaderImageIdentity(key: NovelImageStore.Key(source: source, bookUrl: session.book.bookUrl, url: url, kind: "content"), chapterUrl: chapterKey, blockIndex: index)
    }
    private func loadVisibleImages() {
        guard isPageVisible, !session.closed, renderedChapter == chapterKey, let content = session.content,
              content.hasImageBlocks, pages.indices.contains(currentPage),
              let source = session.contentSource, session.feature.accepts(source) else { return }
        let page = pages[currentPage]
        let visible = page.slice(offsetY, offsetY + scroll.bounds.height)
        var cachedImageChanged = false
        for item in visible where item.line == nil {
            let index = item.blockIndex
            guard content.blocks.indices.contains(index), let url = content.blocks[index].src else { continue }
            let key = NovelImageStore.Key(source: source, bookUrl: session.book.bookUrl, url: url, kind: "content")
            let identity = NovelReaderImageIdentity(key: key, chapterUrl: chapterKey, blockIndex: index)
            guard images[identity] == nil, !imageFailures.contains(identity), !imageTaskSlots.contains(identity) else { continue }
            if let cached = session.image(for: key) {
                images[identity] = cached; imageSizes[identity] = cached.size
                cachedImageChanged = true
                continue
            }
            imageTaskSlots.insert(identity)
            let book = session.book
            session.requestImage(identity: identity, source: source, book: book, url: url) { [weak self] identity, image, error in
                guard let self else { return }
                imageTaskSlots.remove(identity)
                guard currentImageIdentity(for: identity.blockIndex) == identity else { return }
                if let image {
                    images[identity] = image; imageSizes[identity] = image.size; scheduleLayout()
                    invalidateTiles()
                } else if let error {
                    if (error as? NovelError) == .imageReleaseFailed { session.feature.error = error.localizedDescription }
                    imageFailures.insert(identity)
                    enqueueError("正文图片加载失败：" + error.localizedDescription)
                }
            }
        }
        if cachedImageChanged { scheduleLayout() }
    }

    // The previous sheet is always the uppermost sheet, including on a reverse drag.
    private func moveFrames(_ translation: CGFloat) {
        let width = scroll.bounds.width
        let x = min(width, max(-width, translation))
        let cover = pageMode == .cover
        prevSlot.transform = CGAffineTransform(translationX: x - width, y: 0)
        curSlot.transform = CGAffineTransform(translationX: cover ? min(0, x) : x, y: 0)
        nextSlot.transform = CGAffineTransform(translationX: cover ? 0 : width + x, y: 0)
        nextSlot.isHidden = currentPage + 1 >= pages.count || (cover && x >= 0)
        prevSlot.setPageShadowVisible(cover && x > 0)
        curSlot.setPageShadowVisible(cover && x < 0)
    }
    private func settle(_ delta: Int, animated: Bool) {
        if animating { commitInFlightPageTurn() }
        let target = currentPage + delta
        let duration = animated && pageMode != .instant && !UIAccessibility.isReduceMotionEnabled ? Double(settings.animateDurationMs) / 1000 : 0
        turnAnimationID += 1
        let animationID = turnAnimationID
        let complete: (Bool) -> Void = { [weak self] finished in
            guard let self else { return }
            guard animationID == turnAnimationID else { return }
            presentation.animating = false
            inFlightDelta = nil
            if finished, pages.indices.contains(target), delta != 0 {
                rotateSlots(delta)
                currentPage = target
                refreshFrames(); updateViewport(); publishAnchor(); loadVisibleImages()
            } else { moveFrames(0) }
        }
        if duration == 0 { complete(true); return }
        inFlightDelta = delta
        presentation.animating = true
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut, .beginFromCurrentState], animations: {
            self.moveFrames(-CGFloat(delta) * self.scroll.bounds.width)
        }, completion: complete)
    }
    private func rotateSlots(_ delta: Int) {
        if delta > 0 { (prevSlot, curSlot, nextSlot) = (curSlot, nextSlot, prevSlot) }
        else if delta < 0 { (prevSlot, curSlot, nextSlot) = (nextSlot, prevSlot, curSlot) }
    }
    private func commitInFlightPageTurn() {
        guard presentation.animating else { return }
        [prevSlot, curSlot, nextSlot].forEach { $0.layer.removeAllAnimations() }
        turnAnimationID += 1
        presentation.animating = false
        if let delta = inFlightDelta, pages.indices.contains(currentPage + delta) {
            rotateSlots(delta)
            currentPage += delta
            inFlightDelta = nil
            refreshFrames(); updateViewport(); publishAnchor()
        } else { inFlightDelta = nil; moveFrames(0) }
    }
    @discardableResult
    func turn(_ delta: Int, animated: Bool) -> Bool {
        guard !session.loading else { return false }
        if session.automatic, pageMode != .scroll { elapsed = 0 }
        if animating { commitInFlightPageTurn() }
        if session.chapterIndex == -1 { return delta > 0 && jump(0) }
        if layoutKey?.scrolling == true {
            let y = min(maxScrollY, max(0, offsetY + CGFloat(delta) * scroll.bounds.height * 0.85))
            if y != offsetY {
                scroll.setContentOffset(CGPoint(x: 0, y: y), animated: animated)
                return true
            }
        } else if pages.indices.contains(currentPage + delta) {
            settle(delta, animated: animated); return true
        }
        return jump(session.chapterIndex + delta, placement: delta < 0 ? .end : .start)
    }
    @discardableResult
    private func jump(_ index: Int, placement: NovelReadingSession.ChapterPlacement = .start) -> Bool {
        guard index == -1 || session.chapters.indices.contains(index) else { return false }
        materialize()
        if index == -1 || !session.automatic { selectTab(.none) }
        presentation.menuVisible = false; updateChrome()
        session.jump(index, placement: placement, continuingAutomatic: session.automatic)
        return true
    }
    private func changeChapter(_ delta: Int) { jump(session.chapterIndex + delta) }
    private func seek(_ ratio: Double) {
        if layoutKey?.scrolling == true {
            scroll.contentOffset = CGPoint(x: 0, y: CGFloat(ratio) * maxScrollY)
            automaticY = scroll.contentOffset.y
        } else {
            currentPage = Int((ratio * Double(max(0, pages.count - 1))).rounded())
            refreshFrames(); updateViewport()
        }
        publishAnchor(); loadVisibleImages()
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        guard !session.loading else { return }
        if activePanel == .automatic || activePanel == .paused {
            selectTab(activePanel == .automatic ? .paused : .automatic)
            return
        }
        if session.chapterIndex != -1, !imageFailures.isEmpty, pages.indices.contains(currentPage) {
            let contentPoint = tap.location(in: scroll)
            if scroll.bounds.contains(contentPoint),
               let hit = pages[currentPage].slice(contentPoint.y, contentPoint.y + 1).first(where: { $0.line == nil && $0.frame.contains(contentPoint) }),
               let identity = currentImageIdentity(for: hit.blockIndex),
               imageFailures.remove(identity) != nil {
                layoutTasks.needsImageAdmission = true
                loadVisibleImages()
                return
            }
        }
        let point = tap.location(in: view)
        let row = min(2, max(0, Int(3 * point.y / view.bounds.height)))
        let column = min(2, max(0, Int(3 * point.x / view.bounds.width)))
        let action = settings.clickAreaMode == .threeZone ? settings.threeZoneActions[row] : settings.nineGridActions[row * 3 + column]
        switch action {
        case .menu: presentation.menuVisible.toggle(); updateChrome(animated: true)
        case .prev: turn(-1, animated: true)
        case .next: turn(1, animated: true)
        case .none: break
        }
    }
    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        let distance = gesture.translation(in: view).x, speed = gesture.velocity(in: view).x
        let delta = (distance == 0 ? speed : distance) < 0 ? 1 : -1
        let local = pages.indices.contains(currentPage + delta)
        switch gesture.state {
        case .began:
            if animating { commitInFlightPageTurn() }
            presentation.menuVisible = false; updateChrome(animated: true)
        case .changed:
            if pageMode != .instant { moveFrames(local ? distance : 0) }
        case .ended:
            if abs(distance) > scroll.bounds.width * 0.18 || abs(speed) > 400 {
                turn(delta, animated: true)
            } else if local { settle(0, animated: true) }
        case .failed, .cancelled: moveFrames(0)
        default: break
        }
    }
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let target = touch.view, !(target is UIControl) else { return false }
        if overlay.isPresented, target.isDescendant(of: overlay.topBar) || target.isDescendant(of: overlay.bottomBar) {
            return false
        }
        if let sheet, target.isDescendant(of: sheet) { return false }
        return activePanel == .none || activePanel == .automatic || activePanel == .paused
    }
    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan, let pan else { return true }
        let velocity = pan.velocity(in: view)
        return activePanel == .none && !session.loading && (session.chapterIndex == -1 || pageMode != .scroll)
            && pan.location(in: view).x > 28 && abs(velocity.x) > abs(velocity.y)
    }
    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !positioning, layoutKey?.scrolling == true else { return }
        updateViewport()
        loadVisibleImages()
        if session.automatic { publishAnchor() }
    }
    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        dragStartOffsetY = scrollView.isDecelerating ? nil : scrollView.contentOffset.y
        if session.automatic { selectTab(.paused) }
        presentation.menuVisible = false; updateChrome(animated: true)
    }
    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        defer { dragStartOffsetY = nil }
        if let start = dragStartOffsetY, !session.loading {
            if abs(start) <= 24, scrollView.contentOffset.y <= -64 {
                jump(session.chapterIndex - 1, placement: .end); return
            }
            if abs(maxScrollY - start) <= 24, scrollView.contentOffset.y >= maxScrollY + 64,
               jump(session.chapterIndex + 1) { return }
        }
        if !decelerate { publishAnchor() }
    }
    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { publishAnchor() }
    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { publishAnchor() }
    public func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { publishAnchor() }

    private func reconcileClock() {
        if session.automatic && isPageVisible && activePanel == .automatic { startClock() }
        else { stopClock() }
    }
    private func startClock() {
        guard displayLink == nil else { return }
        lastTick = 0; elapsed = 0; automaticY = offsetY
        let link = CADisplayLink(target: clock, selector: #selector(NovelReaderClock.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common); displayLink = link
    }
    private func stopClock() { displayLink?.invalidate(); displayLink = nil; lastTick = 0; elapsed = 0 }
    private func tick(_ link: CADisplayLink) {
        let rawDt = lastTick == 0 ? 0 : link.timestamp - lastTick
        let dt = min(link.targetTimestamp - link.timestamp, 0.05); lastTick = link.timestamp
        guard session.automatic, isPageVisible else { stopClock(); return }
        guard !session.loading, !animating, layoutKey?.scrolling == (pageMode == .scroll) else { return }
        if pageMode == .scroll {
            if automaticY >= maxScrollY {
                guard automaticJumpingChapterIndex == nil else { return }
                automaticJumpingChapterIndex = session.chapterIndex
                if !jump(session.chapterIndex + 1) { automaticJumpingChapterIndex = nil; selectTab(.paused) }
            } else {
                automaticY = min(maxScrollY, automaticY + CGFloat(dt * (12 + settings.automaticSpeed * 12)))
                scroll.contentOffset = CGPoint(x: 0, y: automaticY)
            }
        } else {
            elapsed += dt
            if elapsed >= max(3.5, 26 - settings.automaticSpeed * 2.25) {
                elapsed = 0
                if !turn(1, animated: true) { selectTab(.paused) }
            }
        }
    }
    nonisolated deinit { displayLink?.invalidate() }
    private func confirmPurchase() {
        guard canPresentPageAlert, let chapter = session.purchasableChapter, let source = try? session.feature.source(for: session.book) else { return }
        materialize(); session.suspend()
        let book = session.book
        let confirmation = NovelPurchaseConfirmationViewController(book: book.name, source: source.name,
            chapter: chapter.name, themeProvider: themeProvider) { [weak session] in session?.confirmPurchase(chapter: chapter, bookID: book.id) }
        confirmation.cancelled = { [weak self] in
            guard let self, isPageVisible, UIApplication.shared.applicationState == .active else { return }
            session.resume()
        }
        if !presentPageModal(confirmation) { session.resume() }
    }

    private func dismissPanel(preservingSourceSelection: Bool = false, animated: Bool = true) {
        guard activePanel != .none else { presentation.menuVisible = false; updateChrome(animated: animated); return }
        let captured = formattingAnchor ?? currentAnchor()
        let wasBottomSheet = [.catalog, .settings, .font, .background, .spacing, .more].contains(activePanel)
        materialize()
        (sheet as? NovelReaderSourceSheet)?.stop()
        let outgoing = sheet
        sheet = nil
        if !preservingSourceSelection, activePanel == .catalog, session.sourceSelection != nil { session.cancelSourceSelection() }
        presentation.panel = .none
        session.automatic = false
        if let captured { pendingTransitionAnchor = captured }
        formattingAnchor = nil
        Task { [session] in await session.flushSettings() }
        presentation.animating = false
        presentation.menuVisible = false
        let inIntro = session.chapterIndex == -1
        let barSlide = inIntro ? 0 : max(overlay.bottomBar.bounds.height, 140)
        if wasBottomSheet, let outgoing, animated, !UIAccessibility.isReduceMotionEnabled {
            let slideY = max(outgoing.bounds.height + barSlide, 300)
            UIView.animate(
                withDuration: 0.20,
                delay: 0,
                options: [.curveEaseIn, .beginFromCurrentState]
            ) {
                outgoing.transform = CGAffineTransform(translationX: 0, y: slideY)
                self.scrim.alpha = 0
            } completion: { [weak self, weak outgoing] _ in
                outgoing?.removeFromSuperview()
                guard let self, self.sheet == nil else { return }
                self.scrim.isHidden = true
                self.scrim.alpha = 1
            }
        } else {
            outgoing?.removeFromSuperview()
            scrim.isHidden = true
            scrim.alpha = 1
        }
        updateChrome(animated: animated)
        view.setNeedsLayout()
        scheduleLayout()
    }
    private func selectTab(_ panel: NovelReaderPanel, animated: Bool = true) {
        if panel == .none { dismissPanel(animated: animated); return }
        let captured = currentAnchor()
        let oldMode = pageMode
        let inIntro = session.chapterIndex == -1
        let wasBottomSheet = [.catalog, .settings, .font, .background, .spacing, .more].contains(activePanel)
        let overlayWasPresented = overlay.isPresented && !inIntro
        let isBottomSheet = [.catalog, .settings, .font, .background, .spacing, .more].contains(panel)
        let wasAutomatic = activePanel == .automatic || activePanel == .paused
        let isAutoPanel = panel == .automatic || panel == .paused
        materialize()
        (sheet as? NovelReaderSourceSheet)?.stop()
        sheet?.removeFromSuperview(); sheet = nil
        if activePanel != .none {
            if activePanel == .catalog, panel != .catalog, session.sourceSelection != nil { session.cancelSourceSelection() }
            if let anchor = formattingAnchor ?? captured { pendingTransitionAnchor = anchor }
            formattingAnchor = nil
            Task { [session] in await session.flushSettings() }
            presentation.animating = false
        }
        presentation.panel = panel
        presentation.menuVisible = false
        session.automatic = panel == .automatic
        if oldMode != pageMode, let captured { pendingTransitionAnchor = captured }
        if wasAutomatic != isAutoPanel, let captured { pendingTransitionAnchor = captured }
        if panel == .settings || panel == .font || panel == .spacing || panel == .more || panel == .background {
            formattingAnchor = formattingAnchor ?? captured
        }
        let coversChrome = panel == .click || panel == .intro
        view.insertSubview(scrim, belowSubview: coversChrome ? dim : overlay)
        scrim.isHidden = panel == .none || isAutoPanel
        scrim.alpha = 1
        if wasAutomatic != isAutoPanel { view.setNeedsLayout(); scheduleLayout() }
        updateChrome(animated: animated)
        let content: UIView
        switch panel {
        case .none, .automatic, .paused: return
        case .catalog:
            let catalog = NovelReaderCatalogSheet(session: session, surface: surface, ink: ink)
            catalog.onSelect = { [weak self] index in
                guard let self else { return }
                if session.sourceSelection != nil {
                    session.selectSourceChapter(index); selectTab(.none)
                } else { jump(index) }
            }
            catalog.onRefresh = { [weak self] in self?.selectTab(.none); self?.session.refreshCatalog() }
            content = catalog
        case .sources:
            let sources = NovelReaderSourceSheet(session: session, surface: surface, ink: ink)
            sources.onSelect = { [weak self] book in self?.switchTo(book) }
            sources.onError = { [weak self] error in self?.enqueueError(error.localizedDescription) }
            sources.start()
            content = sources
        case .intro:
            let modal = NovelReaderIntroModal(surface: surface, ink: ink)
            modal.content.update(session: session, theme: theme, ink: ink, isNight: readerPalette.isNight, visible: isPageVisible)
            modal.content.onShelf = { [weak self] in self?.toggleShelf() }
            modal.onClose = { [weak self] in self?.selectTab(.none) }
            content = modal
        case .click:
            let editor = NovelClickAreaEditorView(settings: settings, surface: surface, ink: ink)
            editor.onSave = { [weak self] value in self?.saveSettings(value) }
            editor.onClose = { [weak self] in self?.selectTab(.none) }; content = editor
        default:
            let controls = NovelReaderSettingsSheet(settings: settings, panel: panel, surface: surface, ink: ink)
            controls.onPanel = { [weak self] in self?.selectTab($0) }
            controls.onChange = { [weak self] in self?.saveSettings($0) }
            controls.onTab = { [weak self] panel in
                guard let self else { return }
                presentation.panel = panel
                sheet?.accessibilityIdentifier = "novel.reader." + panel.rawValue
            }
            controls.onPhoto = { [weak self] in self?.presentBackgroundPicker() }
            controls.onColor = { [weak self] name, value, update in
                guard let self else { return }
                let picker = UIColorPickerViewController()
                picker.selectedColor = value.isEmpty ? (name == "页面背景" ? self.readerPalette.stageColor : name == "阅读背景" ? self.readerPalette.paperColor : self.readerPalette.popupColor) : UIColor(novelHex: value)
                picker.delegate = self
                self.colorUpdate = update
                self.present(picker, animated: true)
            }
            content = controls
        }
        sheet = content; content.accessibilityIdentifier = "novel.reader." + panel.rawValue
        view.insertSubview(content, belowSubview: (isBottomSheet && !inIntro) ? overlay : dim)
        content.translatesAutoresizingMaskIntoConstraints = false
        let sheetBottomAnchor = inIntro ? view.bottomAnchor : overlay.bottomBarTopAnchor
        switch panel {
        case .click:
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                content.topAnchor.constraint(equalTo: view.topAnchor),
                content.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
        case .intro:
            let preferredHeight = content.heightAnchor.constraint(equalTo: view.heightAnchor, multiplier: 0.64)
            preferredHeight.priority = .defaultHigh
            NSLayoutConstraint.activate([
                content.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                content.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                content.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -36),
                preferredHeight,
                content.topAnchor.constraint(greaterThanOrEqualTo: overlay.headerBarBottomAnchor, constant: 12),
                content.bottomAnchor.constraint(lessThanOrEqualTo: inIntro ? view.safeAreaLayoutGuide.bottomAnchor : overlay.bottomBarTopAnchor, constant: -12)
            ])
        case .sources:
            let preferredHeight = content.heightAnchor.constraint(equalTo: view.heightAnchor, multiplier: 0.54)
            preferredHeight.priority = .defaultHigh
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
                content.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
                content.topAnchor.constraint(equalTo: overlay.headerBarBottomAnchor, constant: 10),
                preferredHeight,
                content.bottomAnchor.constraint(lessThanOrEqualTo: inIntro ? view.safeAreaLayoutGuide.bottomAnchor : overlay.bottomBarTopAnchor, constant: -10)
            ])
        case .catalog:
            let preferredHeight = content.heightAnchor.constraint(equalTo: view.heightAnchor, multiplier: 0.58)
            preferredHeight.priority = .defaultHigh
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                content.bottomAnchor.constraint(equalTo: sheetBottomAnchor),
                preferredHeight,
                content.topAnchor.constraint(greaterThanOrEqualTo: overlay.headerBarBottomAnchor, constant: 12)
            ])
        default:
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                content.bottomAnchor.constraint(equalTo: sheetBottomAnchor),
                content.heightAnchor.constraint(lessThanOrEqualTo: view.heightAnchor, multiplier: 0.62),
                content.topAnchor.constraint(greaterThanOrEqualTo: overlay.headerBarBottomAnchor, constant: 12)
            ])
        }
        if isBottomSheet, animated, !UIAccessibility.isReduceMotionEnabled {
            UIView.performWithoutAnimation {
                view.layoutIfNeeded()
                let barSlide = inIntro ? 0 : max(overlay.bottomBar.bounds.height, 140)
                let slideY = overlayWasPresented ? max(content.bounds.height, 1) : max(content.bounds.height + barSlide, 300)
                content.transform = CGAffineTransform(translationX: 0, y: slideY)
                if !wasBottomSheet { scrim.alpha = 0 }
            }
            UIView.animate(
                withDuration: 0.24,
                delay: 0,
                options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
            ) {
                content.transform = .identity
                self.scrim.alpha = 1
            }
        }
    }

    public func colorPickerViewControllerDidFinish(_ viewController: UIColorPickerViewController) {
        defer { colorUpdate = nil }
        colorUpdate?(viewController.selectedColor.novelHexString)
    }
    func colorPickerViewController(_ viewController: UIColorPickerViewController, didSelect color: UIColor) {
        colorUpdate?(color.novelHexString)
    }
    private func presentBackgroundPicker() {
        var config = PHPickerConfiguration(photoLibrary: .shared()); config.filter = .images; config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config); picker.delegate = self; present(picker, animated: true)
    }
    public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider, provider.canLoadObject(ofClass: UIImage.self) else { return }
        provider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            guard let image = object as? UIImage, let data = image.jpegData(compressionQuality: 0.9) else { return }
            Task { @MainActor [weak self] in guard let self else { return }; var value = settings; value.backgroundImage = data; saveSettings(value) }
        }
    }
    private func switchTo(_ candidate: NovelBook) {
        materialize()
        selectTab(.none)
        session.switchSource(candidate)
    }

    @MainActor public func debugStartReading() async throws {
        await session.waitUntilLoaded()
        if session.chapterIndex == -1 {
            guard jump(0) else { throw DebugAPIError.invalidState("No chapter available") }
            await session.waitUntilLoaded()
            guard session.chapterIndex == 0 else { throw DebugAPIError.invalidState(session.error ?? "Chapter did not load") }
            consumeSessionFeedback(); layoutTasks.needsImageAdmission = true; layoutReady()
        }
    }
    @MainActor public func debugPerformReaderCommand(_ command: String, params: [String: DebugJSONValue]) async throws -> DebugJSONValue {
        await session.waitUntilLoaded()
        switch command {
        case "start_reading": try await debugStartReading()
        case "toggle_shelf": try await changeShelf()
        case "select_chapter", "chapter.select":
            guard let index = params["index"]?.intValue else { throw DebugAPIError.invalidArgument("Missing chapter index") }
            if let selection = session.sourceSelection {
                guard selection.chapters.indices.contains(index) else { throw DebugAPIError.invalidArgument("Invalid chapter index") }
                session.selectSourceChapter(index); selectTab(.none)
            } else if !jump(index) { throw DebugAPIError.invalidArgument("Invalid chapter index") }
        case "switch_source":
            let candidates = try await session.sourceCandidates()
            let candidate: NovelBook?
            if let id = params["bookId"]?.stringValue {
                candidate = candidates.first { $0.id == id } ?? session.feature.local.entries.first { $0.id == id }?.book
            } else if let id = params["sourceId"]?.stringValue {
                candidate = candidates.first { $0.installationId == id }
            } else if let index = params["sourceIndex"]?.intValue, session.feature.sources.indices.contains(index) {
                let id = session.feature.sources[index].id
                candidate = candidates.first { $0.installationId == id }
            } else { throw DebugAPIError.invalidArgument("Missing sourceId or sourceIndex") }
            guard let candidate else { throw DebugAPIError.notFound("No matching source candidate") }
            switchTo(candidate)
        case "next_page", "prev_page", "previous_page":
            let moved = turn(command == "next_page" ? 1 : -1, animated: false)
            await session.waitUntilLoaded(); layoutTasks.needsImageAdmission = true; layoutReady()
            return .object(["moved": .bool(moved), "content": debugContent(maxItems: 50, includeRaw: false).toJSON()])
        case "next_chapter", "prev_chapter":
            guard jump(session.chapterIndex + (command == "next_chapter" ? 1 : -1)) else {
                throw DebugAPIError.invalidState("No more chapters")
            }
        case "refresh_catalog": materialize(); session.refreshCatalog()
        case "set_mode":
            guard let value = params["mode"]?.stringValue, let mode = NovelReadingMode(rawValue: value) else {
                throw DebugAPIError.invalidArgument("Invalid reading mode")
            }
            materialize()
            if activePanel != .none { selectTab(.none) }
            var next = settings
            next.mode = mode
            try await session.feature.saveSettings(next)
        case "seek_ratio":
            guard let ratio = params["ratio"]?.doubleValue, (0...1).contains(ratio), session.content != nil else {
                throw DebugAPIError.invalidArgument("Expected ratio between 0 and 1 in a chapter")
            }
            seek(ratio)
        case "panel":
            guard let name = params["panel"]?.stringValue, let panel = NovelReaderPanel(rawValue: name) else {
                throw DebugAPIError.invalidArgument("Invalid reader panel")
            }
            if (panel == .automatic || panel == .paused) && session.content == nil {
                throw DebugAPIError.invalidState("Start reading first")
            }
            selectTab(panel, animated: false)
        case "set_theme":
            guard let index = params["theme"]?.intValue ?? params["index"]?.intValue,
                  NovelReadingSettings.themes.indices.contains(index) else {
                throw DebugAPIError.invalidArgument("Invalid reader theme index")
            }
            var next = settings
            next.theme = index
            next.background = ""; next.foreground = ""; next.bodyColor = ""; next.popupColor = ""
            saveSettings(next)
            if activePanel != .none {
                selectTab(activePanel, animated: false)
            }
            view.layoutIfNeeded()
            return .object([
                "theme": .int(index),
                "surfaceHex": .string(surface.novelHexString),
                "paperHex": .string(paper.novelHexString),
                "content": debugContent(maxItems: 50, includeRaw: false).toJSON()
            ])
        case "menu", "toggle_menu":
            let visible = params["visible"]?.boolValue ?? !presentation.menuVisible
            let animated = params["animated"]?.boolValue ?? false
            if visible && activePanel != .none {
                selectTab(.none, animated: false)
            }
            presentation.menuVisible = visible
            updateChrome(animated: animated)
            view.layoutIfNeeded()
            return .object([
                "menuVisible": .bool(overlay.isPresented),
                "topBarHeight": .number(Double(overlay.topBar.frame.height)),
                "bottomBarHeight": .number(Double(overlay.bottomBar.frame.height)),
                "surfaceHex": .string(surface.novelHexString),
                "paperHex": .string(paper.novelHexString),
                "content": debugContent(maxItems: 50, includeRaw: false).toJSON()
            ])
        default: throw DebugAPIError.invalidArgument("Unknown reader command")
        }
        await session.waitUntilLoaded(); consumeSessionFeedback(); layoutTasks.needsImageAdmission = true; layoutReady()
        return debugContent(maxItems: 50, includeRaw: false).toJSON()
    }
}
#endif
