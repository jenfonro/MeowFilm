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

@MainActor
public final class NovelReaderViewController: PageViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate, UIColorPickerViewControllerDelegate, PHPickerViewControllerDelegate {
    public override var usesPageHeader: Bool { false }
    public override var pageChromePolicy: PageChromePolicy {
        PageChromePolicy(hidesDock: true, hidesMiniPlayer: true, isImmersiveReading: true)
    }
    public override var prefersStatusBarHidden: Bool {
        session.chapterIndex >= 0 && !menuShown && (activePanel == .none || activePanel == .automatic)
    }
    public override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }
    public override var preferredStatusBarStyle: UIStatusBarStyle { readerPalette.isNight ? .lightContent : .darkContent }

    public let session: NovelReadingSession
    private let scroll = UIScrollView(), backdrop = UIImageView(), dim = UIView()
    private let scrollMaskContainer = UIView()
    private let scrollEdgeMask = CAGradientLayer()
    private let intro = NovelReaderIntroView(frame: .zero)
    private var prevSlot = NovelReaderPageSlotView(), curSlot = NovelReaderPageSlotView(), nextSlot = NovelReaderPageSlotView()
    private let tiles = NovelReaderTileRenderer()
    private let topPullIndicator = UIActivityIndicatorView(style: .medium)
    private let bottomLoadIndicator = UIActivityIndicatorView(style: .medium)
    private let bottomNoticeLabel = UILabel()
    private enum PagedFrameContent: Equatable {
        case empty
        case intro
        case chapter(chapterIndex: Int, pageIndex: Int)
        case loading(chapterIndex: Int)
    }
    private struct ConfiguredSlotSignature: Equatable {
        let content: PagedFrameContent
        let interactive: Bool
        let inkHex: String
        let paperHex: String
        let hasBackdrop: Bool
        let imageBlockIndices: Set<Int>
        let layoutToken: Int
    }
    private var configuredSlots: [ObjectIdentifier: ConfiguredSlotSignature] = [:]
    private let overlay = NovelReaderChromeOverlayView(), autoOverlay = NovelReaderAutoReadOverlayView()
    private let topStatusBar = NovelReaderTopBarView(), bottomStatusBar = NovelReaderBottomStatusBarView()
    private var lastNonZeroTopSafeInset: CGFloat = 20
    private var requestedStatusBarHidden: Bool?
    private var requestedStatusBarStyle: UIStatusBarStyle?
    private let scrim = UIControl()
    private(set) var sheet: UIView?
    private struct ReaderPresentationState {
        var panel: NovelReaderPanel = .none
        var menuVisible = false
        var autoPanelExpanded = false
        var isUserDraggingScroll = false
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
    private var startingFromIntro = false
    private var pan: UIPanGestureRecognizer?
    private var elapsed: CFTimeInterval = 0
    private var automaticY: CGFloat = 0
    private var pendingTransitionAnchor: NovelAnchor?
    private var pendingCrossSourceScrollPreserve: (chapterIndex: Int, localY: CGFloat)?
    private var formattingAnchor: NovelAnchor?
    private var draftSettings: NovelReadingSettings?
    private var colorUpdate: ((String) -> Void)?
    private var inFlightTurn: (delta: Int, target: PagedFrameContent)?
    private var turnAnimator: UIViewPropertyAnimator?
    private var lastAnchorPublish: CFTimeInterval = 0
    private let clock = NovelReaderClock()
    private nonisolated(unsafe) var displayLink: CADisplayLink?
    var pages: [NovelReaderPage] = []
    var currentPage = 0

    private struct TypographyKey: Equatable {
        let size: CGSize
        let scrolling: Bool
        let font: String
        let sizePt, weight, line, paragraph, margin, width: Double
    }
    private struct ChapterLayoutSignature: Equatable {
        let typography: TypographyKey
        let contentID: UUID?
        let imageSizesVersion: Int
    }
    private var typographyKey: TypographyKey?
    private var chapterPages: [Int: [NovelReaderPage]] = [:]
    private var chapterLayoutSignatures: [Int: ChapterLayoutSignature] = [:]
    private var chapterLayoutTokens: [Int: Int] = [:]
    private var chapterImageSizeChangeCounts: [String: Int] = [:]
    private var lastLayoutMargins: (top: Double, bottom: Double)?
    private var nextLayoutToken = 1
    private var scrollSections: [NovelReaderScrollSection] = []
    private var sectionFrames: [Int: CGRect] = [:]
    private var totalScrollContentHeight: CGFloat = 0
    private var renderedChapter = "", renderedBackdropData: Data?
    private var skipRepositionForChapterIndex: Int?
    private var forceReposition = false
    private var imageSizes: [NovelReaderImageIdentity: CGSize] = [:], images: [NovelReaderImageIdentity: UIImage] = [:]
    private var imageFailures: Set<NovelReaderImageIdentity> = []
    private var imageTaskSlots: Set<NovelReaderImageIdentity> = []
    private var settings: NovelReadingSettings { draftSettings ?? session.feature.local.settings }
    var pageMode: NovelReadingMode {
        if activePanel == .automatic {
            return settings.autoReadMode == .scroll ? .scroll : (settings.mode == .scroll ? .slide : settings.mode)
        }
        return settings.mode
    }
    private var readerPalette: NovelReaderPalette { NovelReaderPalette(settings: settings) }
    private var paper: UIColor { readerPalette.paperColor }
    private var ink: UIColor { readerPalette.inkColor }
    private var surface: UIColor { readerPalette.popupColor }
    private var maxScrollY: CGFloat { max(0, scroll.contentSize.height + scroll.contentInset.bottom - scroll.bounds.height) }
    private var globalScrollY: CGFloat { min(maxScrollY, max(0, scroll.contentOffset.y)) }
    var offsetY: CGFloat {
        guard pageMode == .scroll, let activeFrame = sectionFrames[session.chapterIndex] else {
            return globalScrollY
        }
        return max(0, min(activeFrame.height, globalScrollY - activeFrame.minY))
    }
    private var chapterKey: String { session.book.installationId + "\n" + (session.anchor?.chapterUrl ?? "") }
    private func chapterKey(for source: NovelSource, chapterUrl: String) -> String {
        source.id + "\n" + chapterUrl
    }
    private func chapterKey(for item: NovelStreamChapter) -> String {
        chapterKey(for: item.source, chapterUrl: item.chapter?.chapterUrl ?? "")
    }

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
        scroll.clipsToBounds = true
        view.addSubview(scrollMaskContainer)
        scrollMaskContainer.addSubview(scroll)
        scroll.pinEdges(to: scrollMaskContainer)
        scrollEdgeMask.startPoint = CGPoint(x: 0.5, y: 0)
        scrollEdgeMask.endPoint = CGPoint(x: 0.5, y: 1)
        for slot in [nextSlot, curSlot, prevSlot] {
            slot.isHidden = true
            scroll.addSubview(slot)
        }
        topPullIndicator.hidesWhenStopped = true
        topPullIndicator.isUserInteractionEnabled = false
        scroll.addSubview(topPullIndicator)
        bottomLoadIndicator.hidesWhenStopped = true
        bottomLoadIndicator.isUserInteractionEnabled = false
        bottomNoticeLabel.font = .systemFont(ofSize: 13, weight: .regular)
        bottomNoticeLabel.textAlignment = .center
        bottomNoticeLabel.text = "暂无可用书源"
        bottomNoticeLabel.accessibilityIdentifier = "novel.reader.bottomNotice"
        bottomNoticeLabel.isHidden = true
        scroll.addSubview(bottomLoadIndicator)
        scroll.addSubview(bottomNoticeLabel)
        intro.onShelf = { [weak self] in self?.toggleShelf() }
        intro.onPanel = { [weak self] in self?.selectTab($0) }
        intro.onStart = { [weak self] in self?.handleIntroStart() }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        let swipe = UIPanGestureRecognizer(target: self, action: #selector(panned))
        swipe.delegate = self; tap.delegate = self; tap.require(toFail: swipe)
        intro.panGestureRecognizer.require(toFail: swipe)
        view.addGestureRecognizer(tap); view.addGestureRecognizer(swipe); pan = swipe
        for bar in [topStatusBar, bottomStatusBar] {
            bar.isHidden = true
            view.addSubview(bar)
        }
        topStatusBar.onBack = { [weak self] in self?.goBack() }
        bottomStatusBar.onAutoReadSettings = { [weak self] in self?.setAutoPanelExpanded(true, animated: true) }
        scrim.backgroundColor = UIColor.black.withAlphaComponent(0.22)
        scrim.addAction(UIAction { [weak self] _ in self?.selectTab(.none) }, for: .touchUpInside)
        scrim.isHidden = true; view.addSubview(scrim); scrim.pinEdges(to: view)
        view.addSubview(overlay); overlay.translatesAutoresizingMaskIntoConstraints = false; overlay.pinEdges(to: view)
        view.addSubview(autoOverlay); autoOverlay.translatesAutoresizingMaskIntoConstraints = false; autoOverlay.pinEdges(to: view)
        overlay.onPrevious = { [weak self] in self?.changeChapter(-1) }; overlay.onNext = { [weak self] in self?.changeChapter(1) }; overlay.onProgress = { [weak self] value in self?.seek(value) }
        overlay.onBack = { [weak self] in self?.goBack() }
        overlay.onShelf = { [weak self] in self?.toggleShelf() }; overlay.onSource = { [weak self] in guard let self else { return }; selectTab(activePanel == .sources ? .none : .sources) }; overlay.onMore = { [weak self] in self?.confirmPurchase() }
        overlay.onIntro = { [weak self] in self?.selectTab(.intro) }; overlay.onTop = { [weak self] in self?.seek(0) }; overlay.onBottom = { [weak self] in self?.seek(1) }
        overlay.onRefresh = { [weak self] in guard let self else { return }; materialize(); session.refreshCatalog() }
        overlay.onNight = { [weak self] in self?.toggleNight() }
        overlay.onCatalog = { [weak self] in
            guard let self else { return }
            if activePanel == .catalog { dismissPanel(keepingControls: true) }
            else { selectTab(.catalog) }
        }
        overlay.onAutomatic = { [weak self] in self?.selectTab(.automatic) }
        overlay.onSettings = { [weak self] in
            guard let self else { return }
            let isSettings = [.settings, .font, .background, .spacing, .more].contains(activePanel)
            if isSettings { dismissPanel(keepingControls: true) }
            else { selectTab(.settings) }
        }
        autoOverlay.onExit = { [weak self] in self?.exitAutomaticReading(animated: true) }
        autoOverlay.onMode = { [weak self] mode in
            guard let self, mode != settings.autoReadMode else { return }
            commitInFlightPageTurn()
            var next = settings; next.autoReadMode = mode
            saveSettings(next)
        }
        autoOverlay.onSpeed = { [weak self] speed in
            guard let self else { return }
            var next = settings; next.automaticSpeed = speed
            draftSettings = next
            session.settingsChanged(next)
        }
        dim.isUserInteractionEnabled = false; dim.backgroundColor = .black
        view.addSubview(dim); dim.pinEdges(to: view)
        clock.onTick = { [weak self] in self?.tick($0) }
        let changes = Publishers.MergeMany([
            session.$book.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$chapters.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$content.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$chapterIndex.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$streamChapters.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$prefetchingIndices.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$introNoAvailableSource.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$nextChapterNoSourceIndex.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$isAutoSwitchingNextChapter.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$loading.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$initialLoadFailed.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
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
            if session.chapterIndex != -1 || !session.loading { startingFromIntro = false }
            if let draftSettings, draftSettings == session.feature.local.settings { self.draftSettings = nil }
            updateBackdropImage(readerPalette.isNight ? nil : settings.backgroundImage)
            layoutTasks.needsImageAdmission = true
            scheduleLayout()
        }
        session.start()
    }

    private func handleIntroStart() {
        guard !(session.chapterIndex == -1 && session.introNoAvailableSource), !session.loading else { return }
        if session.chapters.isEmpty {
            session.start()
            return
        }
        guard session.chapterIndex == -1 else { return }
        if session.cachedChapter(at: 0) != nil {
            if pageMode != .scroll {
                turn(1, animated: true)
            } else {
                jump(0)
            }
            return
        }
        startingFromIntro = true
        intro.update(session: session, theme: theme, ink: ink, isNight: readerPalette.isNight,
                     visible: isPageRendered, isStarting: true, canRetry: false)
        jump(0)
    }

    private func updateChrome(animated: Bool = false) {
        let inIntro = session.chapterIndex == -1
        let shouldShowOverlay = (activePanel != .none || menuShown) && activePanel != .automatic && activePanel != .click
        let showStatusBars = !inIntro && !shouldShowOverlay && activePanel != .click
        let showIntroBack = inIntro && !shouldShowOverlay && activePanel == .none && sheet == nil
        let hasBottomSheet = [.catalog, .settings, .font, .background, .spacing, .more].contains(activePanel)
        let collapseChromeForSheet = hasBottomSheet || (!shouldShowOverlay && overlay.isCollapsedForBottomSheet)
        let palette = readerPalette
        topStatusBar.isHidden = !showStatusBars
        bottomStatusBar.isHidden = !showStatusBars
        let chapterTitle = session.chapters.indices.contains(session.chapterIndex)
            ? session.chapters[session.chapterIndex].name : (session.content?.title ?? "")
        topStatusBar.update(title: chapterTitle.isEmpty ? session.book.name : chapterTitle, ink: palette.inkColor)
        bottomStatusBar.update(ink: palette.inkColor, automatic: session.automatic)
        updateStatusBarActivity()
        let hidden = prefersStatusBarHidden
        let style = preferredStatusBarStyle
        if requestedStatusBarHidden != hidden || requestedStatusBarStyle != style {
            requestedStatusBarHidden = hidden
            requestedStatusBarStyle = style
            setNeedsStatusBarAppearanceUpdate()
        }
        overlay.update(intro: inIntro, retained: session.shelfRetained, hasBottomSheet: collapseChromeForSheet,
                       showIntroBack: showIntroBack, palette: palette)
        overlay.more.isHidden = inIntro || session.purchasableChapter == nil
        overlay.setPresented(shouldShowOverlay, inIntro: inIntro, animated: animated)
        autoOverlay.update(settings: settings, palette: palette)
        autoOverlay.showPanel(presentation.autoPanelExpanded, animated: animated)
        reconcileClock()
    }
    private func updateStatusBarActivity() {
        if isPageRendered, !bottomStatusBar.isHidden, UIApplication.shared.applicationState == .active {
            bottomStatusBar.start()
        } else {
            bottomStatusBar.stop()
        }
    }
    private func goBack() {
        materialize()
        navigationController?.popViewController(animated: true)
    }
    private func setAutoPanelExpanded(_ expanded: Bool, animated: Bool) {
        guard session.automatic else { return }
        presentation.autoPanelExpanded = expanded
        autoOverlay.showPanel(expanded, animated: animated)
    }
    private func exitAutomaticReading(animated: Bool) {
        guard session.automatic || activePanel == .automatic else { return }
        commitInFlightPageTurn()
        let previousMode = pageMode
        stopClock()
        if session.automatic {
            publishAnchor(force: true)
            session.pauseAutomatic()
        }
        presentation.autoPanelExpanded = false
        presentation.isUserDraggingScroll = false
        presentation.panel = .none
        if previousMode != pageMode { pendingTransitionAnchor = currentAnchor() }
        updateChrome(animated: animated)
        scheduleLayout()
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
        let topSafeInset = view.safeAreaInsets.top
        if topSafeInset > 0 { lastNonZeroTopSafeInset = topSafeInset }
        let topSafe = max(topSafeInset, lastNonZeroTopSafeInset)
        topStatusBar.frame = CGRect(x: safe.minX, y: topSafe, width: safe.width, height: 24)
        bottomStatusBar.frame = CGRect(x: safe.minX, y: safe.maxY - 26, width: safe.width, height: 26)
        let y = topSafe + 24 + settings.topMargin
        let frame = CGRect(x: safe.minX, y: y, width: safe.width, height: max(1, safe.maxY - 26 - settings.bottomMargin - y))
        if scrollMaskContainer.frame != frame {
            beginPositioning()
            scrollMaskContainer.frame = frame
            scrollMaskContainer.layoutIfNeeded()
            endPositioning()
            scheduleLayout()
        }
        updateScrollEdgeMask()
    }
    private func updateScrollEdgeMask() {
        guard pageMode == .scroll else {
            scrollMaskContainer.layer.mask = nil
            return
        }
        let bounds = scrollMaskContainer.bounds
        guard bounds.height > 0 else { return }
        let topFade: CGFloat = globalScrollY < (sectionFrames[-1]?.maxY ?? 0) ? 0 : min(20, bounds.height / 2)
        let bottomFade = min(28, bounds.height / 2)
        let locations: [NSNumber] = [0, NSNumber(value: Double(topFade / bounds.height)),
                                    NSNumber(value: Double(1 - bottomFade / bounds.height)), 1]
        if scrollMaskContainer.layer.mask === scrollEdgeMask,
           scrollEdgeMask.frame == bounds, scrollEdgeMask.locations == locations { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrollEdgeMask.frame = bounds
        scrollEdgeMask.colors = [topFade == 0 ? UIColor.black.cgColor : UIColor.clear.cgColor,
                                 UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        scrollEdgeMask.locations = locations
        if scrollMaskContainer.layer.mask !== scrollEdgeMask { scrollMaskContainer.layer.mask = scrollEdgeMask }
        CATransaction.commit()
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
    public override func pageApplicationWillResignActive() { resigning() }
    public override func pageApplicationDidBecomeActive() { updateStatusBarActivity(); reconcileClock(); consumeSessionFeedback() }
    public override func pageDidBecomeHidden() {
        resigning()
        guard !isCoveredByOwnedNovelWeb(session.feature) else { return }
        (sheet as? NovelReaderSourceSheet)?.stop()
        session.suspend()
    }
    public override func pageDidBecomeInactive() {
        materialize()
        (sheet as? NovelReaderSourceSheet)?.stop()
        bottomStatusBar.stop()
        exitAutomaticReading(animated: false)
        session.suspend()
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
        return point.x <= 28 || pageMode == .scroll
    }
    @objc private func resigning() {
        materialize()
        exitAutomaticReading(animated: false)
        bottomStatusBar.stop()
        Task { [session] in await session.flush() }
    }

    private func consumeSessionFeedback() {
        if let candidate = session.sourceConfirmation, canPresentPageAlert {
            presentPageConfirmation(title: "确认换源",
                message: "\(session.book.name) · \(session.book.author.isEmpty ? "作者未知" : session.book.author)\n\(candidate.name) · \(candidate.author.isEmpty ? "作者未知" : candidate.author)",
                confirmTitle: "确认换源", cancelTitle: "取消",
                onConfirm: { [weak session] in session?.confirmUnknownSource() },
                onCancel: { [weak session] in session?.cancelSourceConfirmation() })
        }
        if let error = session.error {
            session.error = nil
            startingFromIntro = false
            enqueueError(error)
        }
        if let error = session.feature.error {
            session.feature.error = nil
            enqueueError(error)
        }
        if activePanel == .automatic, !session.automatic, !session.loading { exitAutomaticReading(animated: false) }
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
        if pageMode != .scroll, session.hasPendingAutoSwitchedNext, !session.isAutoSwitchingNextChapter,
           session.chapterIndex >= 0, currentPage >= max(0, pages.count - 1) {
            _ = turn(1, animated: true)
        }
        if layoutTasks.needsImageAdmission {
            layoutTasks.needsImageAdmission = false
            loadVisibleImages()
        }
    }

    private func activeStreamItems() -> [NovelStreamChapter] {
        var items = session.streamChapters
        if session.chapterIndex >= 0,
           !items.contains(where: { $0.index == session.chapterIndex }),
           let content = session.content,
           let source = session.contentSource {
            let chapter = session.chapters.indices.contains(session.chapterIndex) ? session.chapters[session.chapterIndex] : nil
            items.append(NovelStreamChapter(index: session.chapterIndex, chapter: chapter, content: content,
                                            rawContent: nil, appliedInput: nil, source: source, bookUrl: session.book.bookUrl,
                                            contentID: session.contentID))
            items.sort { $0.index < $1.index }
        }
        return items
    }

    private func pruneImageMaps(for items: [NovelStreamChapter]) {
        var validChapters = Set<String>()
        for item in items where item.index >= 0 {
            validChapters.insert(chapterKey(for: item))
        }
        if session.chapterIndex >= 0 { validChapters.insert(chapterKey) }
        images = images.filter { validChapters.contains($0.key.chapterUrl) }
        imageSizes = imageSizes.filter { validChapters.contains($0.key.chapterUrl) }
        chapterImageSizeChangeCounts = chapterImageSizeChangeCounts.filter { validChapters.contains($0.key) }
        imageFailures = imageFailures.filter { validChapters.contains($0.chapterUrl) }
    }

    private func imageSizesForChapter(_ item: NovelStreamChapter) -> [Int: CGSize] {
        let cKey = chapterKey(for: item)
        return imageSizes.reduce(into: [Int: CGSize]()) { result, entry in
            let (identity, size) = entry
            if identity.chapterUrl == cKey,
               identity.key.installationId == item.source.installationId,
               identity.key.revision == item.source.revision,
               identity.key.bookUrl == item.bookUrl {
                result[identity.blockIndex] = size
            }
        }
    }

    private func imagesForChapter(_ item: NovelStreamChapter) -> [Int: UIImage] {
        let cKey = chapterKey(for: item)
        return images.reduce(into: [Int: UIImage]()) { result, entry in
            let (identity, image) = entry
            if identity.chapterUrl == cKey,
               identity.key.installationId == item.source.installationId,
               identity.key.revision == item.source.revision,
               identity.key.bookUrl == item.bookUrl {
                result[identity.blockIndex] = image
            }
        }
    }

    private func render(placement: NovelReadingSession.ChapterPlacement) -> NovelAnchor? {
        guard scroll.bounds.width > 0, scroll.bounds.height > 0 else { return nil }
        view.backgroundColor = paper
        dim.alpha = 1 - CGFloat(settings.brightness) / 100
        let margins = (top: settings.topMargin, bottom: settings.bottomMargin)
        if lastLayoutMargins?.top != margins.top || lastLayoutMargins?.bottom != margins.bottom {
            lastLayoutMargins = margins
            view.setNeedsLayout()
        }
        updateChrome()

        let size = scroll.bounds.size
        let isScrolling = pageMode == .scroll
        let key = TypographyKey(size: size, scrolling: isScrolling, font: settings.fontName,
                                sizePt: settings.fontSize, weight: Double(settings.fontWeight),
                                line: settings.lineSpacing, paragraph: settings.paragraphSpacing,
                                margin: settings.margin, width: settings.contentWidth)
        let typographyChanged = typographyKey != key
        let items = activeStreamItems()
        pruneImageMaps(for: items)

        let canRetryIntro = session.initialLoadFailed || session.error != nil
        intro.update(session: session, theme: theme, ink: ink, isNight: readerPalette.isNight,
                     visible: isPageRendered, isStarting: startingFromIntro, canRetry: canRetryIntro)
        topPullIndicator.color = ink.withAlphaComponent(0.6)
        bottomLoadIndicator.color = ink.withAlphaComponent(0.6)
        bottomNoticeLabel.textColor = ink.withAlphaComponent(0.55)

        var validIndices = Set<Int>()
        var anyChapterLaidOut = typographyChanged
        var typography = settings
        typography.mode = pageMode
        for item in items where item.index >= 0 {
            guard let itemContent = item.content else { continue }
            validIndices.insert(item.index)
            let cKey = chapterKey(for: item)
            let sig = ChapterLayoutSignature(
                typography: key,
                contentID: item.contentID,
                imageSizesVersion: chapterImageSizeChangeCounts[cKey] ?? 0
            )
            if chapterLayoutSignatures[item.index] != sig {
                chapterPages[item.index] = NovelReaderLayout.pages(content: itemContent, settings: typography,
                                                                   size: size, imageSizes: imageSizesForChapter(item))
                chapterLayoutSignatures[item.index] = sig
                chapterLayoutTokens[item.index] = nextLayoutToken
                nextLayoutToken += 1
                anyChapterLaidOut = true
            }
        }
        chapterPages = chapterPages.filter { validIndices.contains($0.key) }
        chapterLayoutSignatures = chapterLayoutSignatures.filter { validIndices.contains($0.key) }
        chapterLayoutTokens = chapterLayoutTokens.filter { validIndices.contains($0.key) }

        let activePages = session.chapterIndex >= 0 ? (chapterPages[session.chapterIndex] ?? []) : []
        pages = activePages
        let chapterChanged = renderedChapter != chapterKey
        let skippedReposition = skipRepositionForChapterIndex == session.chapterIndex
        if skippedReposition { skipRepositionForChapterIndex = nil }
        renderedChapter = chapterKey
        typographyKey = key

        if isScrolling {
            return renderScrollMode(items: items, size: size, typographyChanged: typographyChanged,
                                    anyChapterLaidOut: anyChapterLaidOut, chapterChanged: chapterChanged,
                                    placement: placement)
        } else {
            return renderPagedMode(size: size, typographyChanged: typographyChanged,
                                   anyChapterLaidOut: anyChapterLaidOut, chapterChanged: chapterChanged,
                                   skippedReposition: skippedReposition, placement: placement)
        }
    }

    private func renderPagedMode(size: CGSize, typographyChanged: Bool, anyChapterLaidOut: Bool,
                                 chapterChanged: Bool, skippedReposition: Bool,
                                 placement: NovelReadingSession.ChapterPlacement) -> NovelAnchor? {
        tiles.invalidate()
        topPullIndicator.stopAnimating()
        bottomLoadIndicator.stopAnimating()
        scrollSections.removeAll()
        sectionFrames.removeAll()
        totalScrollContentHeight = size.height
        intro.setEmbeddedInScrollStream(false)
        if bottomNoticeLabel.superview !== scrollMaskContainer { bottomNoticeLabel.removeFromSuperview(); scrollMaskContainer.addSubview(bottomNoticeLabel) }
        bottomNoticeLabel.isHidden = !(session.chapterIndex >= 0 &&
            currentPage == max(0, pages.count - 1) && session.nextChapterNoSourceIndex == session.chapterIndex + 1)
        let maskSize = scrollMaskContainer.bounds.size
        bottomNoticeLabel.frame = CGRect(x: 0, y: max(0, maskSize.height - 44), width: maskSize.width, height: 44)

        if scroll.isScrollEnabled || scroll.contentSize != size || scroll.contentOffset != .zero {
            beginPositioning()
            scroll.isScrollEnabled = false
            scroll.contentSize = size
            scroll.contentOffset = .zero
            endPositioning()
        }

        if typographyChanged || anyChapterLaidOut {
            configuredSlots.removeAll()
        }

        var displayedAnchor: NovelAnchor?
        let explicitReposition = forceReposition
        forceReposition = false
        if session.chapterIndex == -1 {
            currentPage = 0
            pendingTransitionAnchor = nil
        } else if !pages.isEmpty {
            let reposition = !skippedReposition && (explicitReposition || pendingTransitionAnchor != nil || typographyChanged || placement == .end || session.needsPositioning || chapterChanged)
            if reposition {
                let anchor = pendingTransitionAnchor ?? formattingAnchor ?? ((chapterChanged || session.needsPositioning) ? session.anchor : currentAnchor())
                pendingTransitionAnchor = nil
                displayedAnchor = placement == .end ? nil : anchor
                currentPage = placement == .end ? max(0, pages.count - 1) :
                    min(max(0, pages.count - 1), anchor.map { NovelReaderLayout.page(for: $0, pages: pages) } ?? 0)
                if placement == .end || displayedAnchor == nil {
                    displayedAnchor = currentAnchor()
                }
            } else {
                currentPage = min(max(0, currentPage), max(0, pages.count - 1))
            }
        } else {
            currentPage = 0
        }

        if !animating {
            refreshPagedFrames()
        }
        updateViewport()
        preloadPagedBoundariesIfNeeded()
        return displayedAnchor
    }

    private func renderScrollMode(items: [NovelStreamChapter], size: CGSize, typographyChanged: Bool,
                                  anyChapterLaidOut: Bool, chapterChanged: Bool,
                                  placement: NovelReadingSession.ChapterPlacement) -> NovelAnchor? {
        for slot in [prevSlot, curSlot, nextSlot] { slot.clear() }
        configuredSlots.removeAll()
        intro.setEmbeddedInScrollStream(true)
        if bottomNoticeLabel.superview !== scroll { bottomNoticeLabel.removeFromSuperview(); scroll.addSubview(bottomNoticeLabel) }
        scroll.bringSubviewToFront(bottomNoticeLabel)

        let activeIdx = session.chapterIndex
        let oldActiveOrigin = sectionFrames[activeIdx]?.minY
        let oldScrollY = scroll.contentOffset.y
        let hadActiveSectionBefore = oldActiveOrigin != nil

        var cursorY: CGFloat = 0
        var nextFrames: [Int: CGRect] = [:]
        var nextSections: [NovelReaderScrollSection] = []
        let chapterGap: CGFloat = 32

        let includesIntro = items.contains(where: { $0.index == -1 }) || activeIdx == -1
        if includesIntro {
            if intro.superview !== scroll { scroll.addSubview(intro) }
            intro.isHidden = false
            let introHeight = intro.measuredHeight(forWidth: size.width, minimumHeight: size.height)
            let frame = CGRect(x: 0, y: cursorY, width: size.width, height: introHeight)
            intro.frame = frame
            nextFrames[-1] = frame
            cursorY = frame.maxY
        } else {
            intro.isHidden = true
            if intro.superview === scroll { intro.removeFromSuperview() }
        }

        for item in items where item.index >= 0 {
            guard let chapterPage = chapterPages[item.index]?.first else { continue }
            let sectionHeight = max(size.height, chapterPage.height + chapterGap)
            let frame = CGRect(x: 0, y: cursorY, width: size.width, height: sectionHeight)
            nextFrames[item.index] = frame
            nextSections.append(NovelReaderScrollSection(
                chapterIndex: item.index,
                chapterUrl: item.chapter?.chapterUrl ?? "",
                originY: cursorY,
                height: sectionHeight,
                page: chapterPage,
                images: imagesForChapter(item)
            ))
            cursorY = frame.maxY
        }

        let maxStreamIndex = items.map(\.index).max() ?? activeIdx
        let isLoadingNext = session.isAutoSwitchingNextChapter || session.prefetchingIndices.contains(maxStreamIndex + 1)
        if isLoadingNext {
            bottomNoticeLabel.isHidden = true
            bottomLoadIndicator.center = CGPoint(x: size.width / 2, y: cursorY + 20)
            if !bottomLoadIndicator.isAnimating { bottomLoadIndicator.startAnimating() }
            cursorY += 58
        } else if session.nextChapterNoSourceIndex == maxStreamIndex + 1 ||
                    (activeIdx >= 0 && session.nextChapterNoSourceIndex == activeIdx + 1) {
            bottomLoadIndicator.stopAnimating()
            bottomNoticeLabel.isHidden = false
            bottomNoticeLabel.frame = CGRect(x: 0, y: cursorY + 6, width: size.width, height: 28)
            cursorY += 68
        } else {
            bottomLoadIndicator.stopAnimating()
            bottomNoticeLabel.isHidden = true
        }

        let minStreamIndex = items.map(\.index).min() ?? activeIdx
        let isLoadingPrev = minStreamIndex > 0 && session.prefetchingIndices.contains(minStreamIndex - 1)
        if isLoadingPrev {
            topPullIndicator.center = CGPoint(x: size.width / 2, y: -28)
            if !topPullIndicator.isAnimating { topPullIndicator.startAnimating() }
        } else if !scroll.isDragging || scroll.contentOffset.y >= -40 {
            topPullIndicator.stopAnimating()
        }


        let nextTotalHeight = max(size.height, cursorY)
        let structureChanged = anyChapterLaidOut || nextFrames != sectionFrames || nextSections.count != scrollSections.count
        sectionFrames = nextFrames
        scrollSections = nextSections
        totalScrollContentHeight = nextTotalHeight

        if activeIdx >= 0, let activeSection = nextSections.first(where: { $0.chapterIndex == activeIdx }) {
            pages = [activeSection.page]
            currentPage = 0
        } else {
            pages = []
            currentPage = 0
        }

        if structureChanged {
            tiles.invalidate()
        }

        let explicitReposition = forceReposition
        forceReposition = false
        let reposition = explicitReposition || pendingTransitionAnchor != nil || typographyChanged || placement == .end || session.needsPositioning || (chapterChanged && !hadActiveSectionBefore)
        var displayedAnchor: NovelAnchor?

        beginPositioning()
        scroll.isScrollEnabled = true
        scroll.contentSize = CGSize(width: size.width, height: nextTotalHeight)
        let didCommitCrossSourceScroll = pendingCrossSourceScrollPreserve != nil
        if let preserve = pendingCrossSourceScrollPreserve, let frame = sectionFrames[preserve.chapterIndex] {
            pendingCrossSourceScrollPreserve = nil
            let compensated = min(maxScrollY, max(0, frame.minY + preserve.localY))
            scroll.contentOffset = CGPoint(x: 0, y: compensated)
            automaticY = compensated
        } else if reposition {
            let anchor = pendingTransitionAnchor ?? formattingAnchor ?? session.anchor
            pendingTransitionAnchor = nil
            if activeIdx == -1 {
                scroll.contentOffset = .zero
            } else if let activeFrame = sectionFrames[activeIdx] {
                let targetY: CGFloat
                if placement == .end {
                    targetY = max(activeFrame.minY, activeFrame.maxY - size.height)
                } else if let activePage = pages.first, let anchor {
                    targetY = activeFrame.minY + NovelReaderLayout.y(for: anchor, page: activePage)
                } else {
                    targetY = activeFrame.minY
                }
                scroll.contentOffset = CGPoint(x: 0, y: min(maxScrollY, max(0, targetY)))
            }
            automaticY = scroll.contentOffset.y
        } else if let oldActiveOrigin, let newActiveOrigin = sectionFrames[activeIdx]?.minY {
            let deltaY = newActiveOrigin - oldActiveOrigin
            if abs(deltaY) > 0.5 {
                let compensated = min(maxScrollY, max(0, oldScrollY + deltaY))
                scroll.contentOffset = CGPoint(x: 0, y: compensated)
                automaticY = compensated
            }
        }
        endPositioning()
        if didCommitCrossSourceScroll, session.chapters.indices.contains(session.chapterIndex) {
            publishAnchor(force: true)
        }

        if includesIntro {
            scroll.bringSubviewToFront(intro)
        }
        scroll.bringSubviewToFront(topPullIndicator)
        scroll.bringSubviewToFront(bottomLoadIndicator)
        scroll.bringSubviewToFront(bottomNoticeLabel)

        updateViewport()
        if reposition && activeIdx >= 0 {
            displayedAnchor = currentAnchor()
        }
        checkScrollBottomPreloadIfNeeded()
        return displayedAnchor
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
            self.backdrop.image = decoded
            self.configuredSlots.removeAll()
            if self.pageMode != .scroll { self.refreshPagedFrames() }
        }
    }

    private func previousFrame() -> PagedFrameContent {
        if session.chapterIndex == -1 { return .empty }
        let idx = session.chapterIndex
        if currentPage > 0 {
            return .chapter(chapterIndex: idx, pageIndex: currentPage - 1)
        }
        if idx == 0 { return .intro }
        if idx > 0 {
            if let prevPages = chapterPages[idx - 1], !prevPages.isEmpty {
                return .chapter(chapterIndex: idx - 1, pageIndex: prevPages.count - 1)
            }
            return .loading(chapterIndex: idx - 1)
        }
        return .empty
    }

    private func currentFrame() -> PagedFrameContent {
        if session.chapterIndex == -1 { return .intro }
        let idx = session.chapterIndex
        let curPages = chapterPages[idx] ?? pages
        if curPages.indices.contains(currentPage) {
            return .chapter(chapterIndex: idx, pageIndex: currentPage)
        }
        if session.loading { return .loading(chapterIndex: idx) }
        return .empty
    }

    private func nextFrame() -> PagedFrameContent {
        if session.chapterIndex == -1 && session.introNoAvailableSource { return .empty }
        if session.chapterIndex >= 0 && session.nextChapterNoSourceIndex == session.chapterIndex + 1 && currentPage >= max(0, pages.count - 1) { return .empty }
        if session.chapterIndex == -1 {
            if let firstPages = chapterPages[0], !firstPages.isEmpty {
                return .chapter(chapterIndex: 0, pageIndex: 0)
            }
            if !session.chapters.isEmpty { return .loading(chapterIndex: 0) }
            return .empty
        }
        let idx = session.chapterIndex
        let curPages = chapterPages[idx] ?? pages
        if currentPage + 1 < curPages.count {
            return .chapter(chapterIndex: idx, pageIndex: currentPage + 1)
        }
        if session.chapters.indices.contains(idx + 1) {
            if let nextPages = chapterPages[idx + 1], !nextPages.isEmpty {
                return .chapter(chapterIndex: idx + 1, pageIndex: 0)
            }
            return .loading(chapterIndex: idx + 1)
        }
        return .empty
    }

    private func syncSlotZOrder() {
        scroll.bringSubviewToFront(nextSlot)
        scroll.bringSubviewToFront(curSlot)
        scroll.bringSubviewToFront(prevSlot)
    }

    private func refreshPagedFrames() {
        guard let key = typographyKey, !key.scrolling else { return }
        if bottomNoticeLabel.superview !== scrollMaskContainer { bottomNoticeLabel.removeFromSuperview(); scrollMaskContainer.addSubview(bottomNoticeLabel) }
        let showBottomNotice = session.chapterIndex >= 0 && currentPage == max(0, pages.count - 1) &&
            session.nextChapterNoSourceIndex == session.chapterIndex + 1
        bottomNoticeLabel.isHidden = !showBottomNotice
        let maskSize = scrollMaskContainer.bounds.size
        bottomNoticeLabel.frame = CGRect(x: 0, y: max(0, maskSize.height - 44), width: maskSize.width, height: 44)
        scrollMaskContainer.bringSubviewToFront(bottomNoticeLabel)
        syncSlotZOrder()
        let inkHex = ink.novelHexString
        let paperHex = paper.novelHexString
        let hasBackdrop = backdrop.image != nil
        let streamByIndex = Dictionary(uniqueKeysWithValues: activeStreamItems().map { ($0.index, $0) })

        let specs: [(NovelReaderPageSlotView, PagedFrameContent, Bool)] = [
            (prevSlot, previousFrame(), false),
            (curSlot, currentFrame(), true),
            (nextSlot, nextFrame(), false)
        ]

        // Clear any slot that shouldn't hold intro BEFORE mounting intro on its target slot.
        let introTargetSlot = specs.first(where: { $0.1 == .intro })?.0
        for (slot, content, _) in specs where content != .intro && slot.mode == .intro {
            slot.clear()
            configuredSlots[ObjectIdentifier(slot)] = nil
        }

        for (slot, content, isCurrent) in specs {
            slot.transform = .identity
            slot.frame = CGRect(origin: .zero, size: key.size)
            switch content {
            case .empty:
                slot.clear()
                configuredSlots[ObjectIdentifier(slot)] = nil
            case .intro:
                let sig = ConfiguredSlotSignature(content: .intro, interactive: isCurrent, inkHex: inkHex,
                                                  paperHex: paperHex, hasBackdrop: hasBackdrop,
                                                  imageBlockIndices: [], layoutToken: 0)
                if configuredSlots[ObjectIdentifier(slot)] != sig || intro.superview !== slot {
                    slot.showIntro(intro, interactive: isCurrent, paper: paper, hasBackdrop: hasBackdrop)
                    configuredSlots[ObjectIdentifier(slot)] = sig
                } else {
                    slot.isHidden = false
                    slot.isUserInteractionEnabled = isCurrent
                }
            case .loading(let targetIdx):
                let sig = ConfiguredSlotSignature(content: .loading(chapterIndex: targetIdx), interactive: false,
                                                  inkHex: inkHex, paperHex: paperHex, hasBackdrop: hasBackdrop,
                                                  imageBlockIndices: [], layoutToken: 0)
                if configuredSlots[ObjectIdentifier(slot)] != sig {
                    slot.showLoading(ink: ink, paper: paper, hasBackdrop: hasBackdrop)
                    configuredSlots[ObjectIdentifier(slot)] = sig
                } else {
                    slot.isHidden = false
                }
            case .chapter(let chapterIdx, let pageIdx):
                guard let chPages = chapterPages[chapterIdx], chPages.indices.contains(pageIdx) else {
                    slot.clear()
                    configuredSlots[ObjectIdentifier(slot)] = nil
                    continue
                }
                let pageImages = streamByIndex[chapterIdx].map { imagesForChapter($0) } ?? [:]
                let sig = ConfiguredSlotSignature(
                    content: content,
                    interactive: false,
                    inkHex: inkHex,
                    paperHex: paperHex,
                    hasBackdrop: hasBackdrop,
                    imageBlockIndices: Set(pageImages.keys),
                    layoutToken: chapterLayoutTokens[chapterIdx] ?? 0
                )
                if configuredSlots[ObjectIdentifier(slot)] != sig {
                    slot.showPage(chPages[pageIdx], images: pageImages, ink: ink, paper: paper, hasBackdrop: hasBackdrop)
                    configuredSlots[ObjectIdentifier(slot)] = sig
                } else {
                    slot.isHidden = false
                }
            }
        }
        if introTargetSlot == nil {
            intro.isHidden = true
            if intro.superview != nil { intro.removeFromSuperview() }
        }
        moveFrames(0)
    }

    private func preloadPagedBoundariesIfNeeded() {
        guard pageMode != .scroll else { return }
        if session.chapterIndex == -1 {
            if session.chapters.indices.contains(0) {
                session.ensureAdjacentPreloaded(for: -1, direction: 1)
            }
            return
        }
        guard !pages.isEmpty, !(session.chapterIndex == -1 && session.introNoAvailableSource) else { return }
        if currentPage >= pages.count - 2 {
            let nextIndex = session.chapterIndex + 1
            if session.hasPrefetchFailed(for: nextIndex) { session.loadNextChapterForBottom(after: session.chapterIndex) }
            else { session.ensureAdjacentPreloaded(for: session.chapterIndex, direction: 1) }
        }
        if currentPage <= 1 && session.chapterIndex > 0 {
            session.ensureAdjacentPreloaded(for: session.chapterIndex, direction: -1)
        }
    }

    private func updateViewport() {
        guard let key = typographyKey else { return }
        updateScrollEdgeMask()
        if key.scrolling {
            tiles.update(in: scroll, sections: scrollSections, offsetY: globalScrollY, ink: ink)
            if session.chapterIndex >= 0, let activeFrame = sectionFrames[session.chapterIndex] {
                let scrollable = activeFrame.height - scroll.bounds.height
                let ratio = min(1, max(0, offsetY / max(1, scrollable)))
                if !overlay.progress.isTracking { overlay.progress.value = Float(ratio) }
                bottomStatusBar.updateProgress(scrollable <= 0 ? 100 : Double(ratio) * 100)
            }
        } else if pages.indices.contains(currentPage) {
            let ratio = CGFloat(currentPage) / CGFloat(max(1, pages.count - 1))
            if !overlay.progress.isTracking { overlay.progress.value = Float(ratio) }
            bottomStatusBar.updateProgress(Double(currentPage + 1) / Double(pages.count) * 100)
        }
    }

    private func anchorForScrollSection(_ chapterIndex: Int, atScrollY scrollY: CGFloat) -> NovelAnchor? {
        guard chapterIndex >= 0,
              session.chapters.indices.contains(chapterIndex),
              let frame = sectionFrames[chapterIndex],
              let section = scrollSections.first(where: { $0.chapterIndex == chapterIndex }) else { return nil }
        let localY = max(0, min(section.page.height, scrollY - frame.minY))
        return NovelReaderLayout.anchor(at: localY, page: section.page, chapter: session.chapters[chapterIndex])
    }

    func currentAnchor() -> NovelAnchor? {
        guard let key = typographyKey, session.chapterIndex >= 0,
              session.chapters.indices.contains(session.chapterIndex) else { return session.anchor }
        if key.scrolling {
            return anchorForScrollSection(session.chapterIndex, atScrollY: globalScrollY) ?? session.anchor
        }
        guard pages.indices.contains(currentPage), renderedChapter == chapterKey else { return session.anchor }
        if let anchor = session.anchor, NovelReaderLayout.page(for: anchor, pages: pages) == currentPage {
            return anchor
        }
        return NovelReaderLayout.anchor(at: 0, page: pages[currentPage],
                                       chapter: session.chapters[session.chapterIndex])
    }
    private func publishAnchor(force: Bool = false) {
        if !force, session.automatic, typographyKey?.scrolling == true {
            let now = CACurrentMediaTime()
            guard now - lastAnchorPublish >= 0.25 else { return }
            lastAnchorPublish = now
        }
        guard !positioning, !session.needsPositioning, session.chapterIndex >= 0, let anchor = currentAnchor() else { return }
        session.display(anchor)
    }
    private func materialize() {
        publishAnchor(force: true)
        session.savePosition()
    }

    private func imageIdentity(for item: NovelStreamChapter, blockIndex: Int) -> NovelReaderImageIdentity? {
        guard let content = item.content, content.blocks.indices.contains(blockIndex),
              let url = content.blocks[blockIndex].src else { return nil }
        return NovelReaderImageIdentity(
            key: NovelImageStore.Key(source: item.source, bookUrl: item.bookUrl, url: url, kind: "content"),
            chapterUrl: chapterKey(for: item),
            blockIndex: blockIndex
        )
    }

    private func isMountedImageIdentity(_ identity: NovelReaderImageIdentity) -> Bool {
        for item in activeStreamItems() where item.index >= 0 {
            if imageIdentity(for: item, blockIndex: identity.blockIndex) == identity { return true }
        }
        return false
    }

    private func loadVisibleImages() {
        guard isPageVisible, !session.closed else { return }
        let streamByIndex = Dictionary(uniqueKeysWithValues: activeStreamItems().map { ($0.index, $0) })
        var requests: [(item: NovelStreamChapter, blockIndex: Int, url: String)] = []

        if typographyKey?.scrolling == true {
            let viewTop = globalScrollY - scroll.bounds.height * 0.5
            let viewBottom = globalScrollY + scroll.bounds.height * 1.5
            for section in scrollSections {
                let secBottom = section.originY + section.height
                guard secBottom > viewTop && section.originY < viewBottom,
                      let item = streamByIndex[section.chapterIndex],
                      let content = item.content, content.hasImageBlocks else { continue }
                let localTop = max(0, viewTop - section.originY)
                let localBottom = min(section.height, viewBottom - section.originY)
                for element in section.page.slice(localTop, localBottom) where element.line == nil {
                    let idx = element.blockIndex
                    guard content.blocks.indices.contains(idx), let url = content.blocks[idx].src else { continue }
                    requests.append((item, idx, url))
                }
            }
        } else {
            let frames = [currentFrame(), nextFrame(), previousFrame()]
            for frame in frames {
                guard case let .chapter(chapterIdx, pageIdx) = frame,
                      let item = streamByIndex[chapterIdx],
                      let content = item.content, content.hasImageBlocks,
                      let chPages = chapterPages[chapterIdx], chPages.indices.contains(pageIdx) else { continue }
                for element in chPages[pageIdx].elements where element.line == nil {
                    let idx = element.blockIndex
                    guard content.blocks.indices.contains(idx), let url = content.blocks[idx].src else { continue }
                    requests.append((item, idx, url))
                }
            }
        }

        var cachedImageChanged = false
        for req in requests {
            let source = req.item.source
            guard session.feature.accepts(source),
                  let identity = imageIdentity(for: req.item, blockIndex: req.blockIndex) else { continue }
            guard images[identity] == nil, !imageFailures.contains(identity), !imageTaskSlots.contains(identity) else { continue }
            if let cached = session.image(for: identity.key) {
                images[identity] = cached
                if imageSizes[identity] != cached.size {
                    imageSizes[identity] = cached.size
                    chapterImageSizeChangeCounts[identity.chapterUrl, default: 0] += 1
                }
                chapterLayoutSignatures[req.item.index] = nil
                cachedImageChanged = true
                continue
            }
            imageTaskSlots.insert(identity)
            let chapterIdx = req.item.index
            let book = session.book
            session.requestImage(identity: identity, source: source, book: book, url: req.url) { [weak self] identity, image, error in
                guard let self else { return }
                imageTaskSlots.remove(identity)
                guard isMountedImageIdentity(identity) else { return }
                if let image {
                    images[identity] = image
                    if imageSizes[identity] != image.size {
                        imageSizes[identity] = image.size
                        chapterImageSizeChangeCounts[identity.chapterUrl, default: 0] += 1
                    }
                    chapterLayoutSignatures[chapterIdx] = nil
                    configuredSlots.removeAll()
                    tiles.invalidate()
                    scheduleLayout()
                } else if let error {
                    imageFailures.insert(identity)
                    if !NovelError.isCancelled(error) {
                        enqueueError("正文图片加载失败：" + error.localizedDescription)
                    }
                }
            }
        }
        if cachedImageChanged {
            configuredSlots.removeAll()
            tiles.invalidate()
            scheduleLayout()
        }
    }

    // The previous sheet is always the uppermost sheet, including on a reverse drag.
    private func moveFrames(_ translation: CGFloat, preservingVisibility: Bool = false) {
        let width = scroll.bounds.width
        guard width > 0 else { return }
        let x = min(width, max(-width, translation))
        let progress = min(1, abs(x) / width)
        let cover = pageMode == .cover
        let hasPrev = previousFrame() != .empty
        let hasCur = currentFrame() != .empty
        let hasNext = nextFrame() != .empty
        curSlot.isHidden = !hasCur
        if !preservingVisibility {
            prevSlot.isHidden = !hasPrev || (cover && x <= 0)
            nextSlot.isHidden = !hasNext || (cover && x >= 0)
        }
        prevSlot.transform = CGAffineTransform(translationX: x - width, y: 0)
        curSlot.transform = CGAffineTransform(translationX: cover ? min(0, x) : x, y: 0)
        nextSlot.transform = CGAffineTransform(translationX: cover ? 0 : width + x, y: 0)
        prevSlot.setEdgeShadow(progress: progress, visible: cover && x > 0 && hasPrev)
        curSlot.setEdgeShadow(progress: progress, visible: cover && x < 0 && hasNext)
        nextSlot.setEdgeShadow(progress: 0, visible: false)
    }

    private func settle(_ delta: Int, target: PagedFrameContent?, animated: Bool) {
        if animating { commitInFlightPageTurn() }
        let duration = animated && pageMode != .instant && !UIAccessibility.isReduceMotionEnabled
            ? Double(settings.animateDurationMs) / 1000 : 0
        let complete: (Bool) -> Void = { [weak self] finished in
            guard let self else { return }
            presentation.animating = false
            inFlightTurn = nil
            guard finished, delta != 0, let target, target != .empty else {
                moveFrames(0)
                return
            }
            applyCommittedPageTurn(delta: delta, target: target)
        }
        if duration == 0 {
            complete(true)
            return
        }
        inFlightTurn = target.map { (delta, $0) }
        presentation.animating = true
        let timing = UICubicTimingParameters(
            controlPoint1: CGPoint(x: 0.22, y: 0.61),
            controlPoint2: CGPoint(x: 0.36, y: 1.0)
        )
        let animator = UIViewPropertyAnimator(duration: duration, timingParameters: timing)
        animator.addAnimations { [weak self] in
            guard let self else { return }
            self.moveFrames(-CGFloat(delta) * self.scroll.bounds.width, preservingVisibility: delta == 0)
        }
        animator.addCompletion { [weak self] position in
            self?.turnAnimator = nil
            complete(position == .end)
        }
        turnAnimator = animator
        animator.startAnimation()
    }

    private func applyCommittedPageTurn(delta: Int, target: PagedFrameContent) {
        rotateSlots(delta)
        switch target {
        case .chapter(let targetChapterIdx, let targetPageIdx):
            if targetChapterIdx == session.chapterIndex {
                currentPage = targetPageIdx
                refreshPagedFrames()
                updateViewport()
                publishAnchor()
                loadVisibleImages()
                preloadPagedBoundariesIfNeeded()
            } else {
                currentPage = targetPageIdx
                skipRepositionForChapterIndex = targetChapterIdx
                session.commitChapter(targetChapterIdx, placement: delta < 0 ? .end : .start,
                                      continuingAutomatic: session.automatic)
                _ = session.consumePlacement()
                session.pruneStreamWindow(around: targetChapterIdx)
                pages = chapterPages[targetChapterIdx] ?? []
                renderedChapter = chapterKey
                updateChrome()
                refreshPagedFrames()
                updateViewport()
                if let anchor = currentAnchor() { session.display(anchor) }
                loadVisibleImages()
                preloadPagedBoundariesIfNeeded()
            }
        case .intro:
            currentPage = 0
            pages = []
            session.commitChapter(-1)
            renderedChapter = chapterKey
            updateChrome()
            refreshPagedFrames()
            updateViewport()
        case .loading(let targetChapterIdx):
            moveFrames(0)
            jump(targetChapterIdx, placement: delta < 0 ? .end : .start)
        case .empty:
            moveFrames(0)
        }
    }

    private func rotateSlots(_ delta: Int) {
        if delta > 0 { (prevSlot, curSlot, nextSlot) = (curSlot, nextSlot, prevSlot) }
        else if delta < 0 { (prevSlot, curSlot, nextSlot) = (nextSlot, prevSlot, curSlot) }
        syncSlotZOrder()
    }
    private func commitInFlightPageTurn() {
        guard presentation.animating else { return }
        turnAnimator?.stopAnimation(true); turnAnimator = nil
        presentation.animating = false
        if let pending = inFlightTurn {
            inFlightTurn = nil
            if pending.delta != 0, pending.target != .empty {
                applyCommittedPageTurn(delta: pending.delta, target: pending.target)
            } else {
                moveFrames(0)
            }
        } else {
            moveFrames(0)
        }
    }
    @discardableResult
    func turn(_ delta: Int, animated: Bool) -> Bool {
        guard !session.loading else { return false }
        if session.automatic, pageMode != .scroll { elapsed = 0 }
        if animating { commitInFlightPageTurn() }
        if delta > 0, pageMode != .scroll, session.isAutoSwitchingNextChapter,
           session.chapterIndex >= 0, currentPage >= max(0, pages.count - 1) { return true }
        if delta > 0, pageMode != .scroll, session.chapterIndex >= 0,
           currentPage >= max(0, pages.count - 1), session.chapters.indices.contains(session.chapterIndex + 1),
           !session.hasPendingAutoSwitchedNext {
            let nextIndex = session.chapterIndex + 1
            if session.nextChapterNoSourceIndex == nextIndex { return false }
            if session.hasPrefetchFailed(for: nextIndex) {
                if session.feature.preferences.autoSwitchSource { session.loadNextChapterForBottom(after: session.chapterIndex) }
                else { session.reportPrefetchFailure(for: nextIndex, force: true) }
                return true
            }
            if session.cachedChapter(at: nextIndex) == nil, session.feature.preferences.autoSwitchSource {
                if !session.prefetchingIndices.contains(nextIndex) { session.ensureAdjacentPreloaded(for: session.chapterIndex, direction: 1) }
                return true
            }
        }
        if typographyKey?.scrolling == true {
            let y = min(maxScrollY, max(0, globalScrollY + CGFloat(delta) * scroll.bounds.height * 0.85))
            if y != globalScrollY {
                scroll.setContentOffset(CGPoint(x: 0, y: y), animated: animated)
                return true
            }
            if delta > 0 {
                let maxIdx = session.streamChapters.map(\.index).max() ?? session.chapterIndex
                return jump(maxIdx + 1, placement: .start)
            } else if delta < 0 {
                let minIdx = session.streamChapters.map(\.index).min() ?? session.chapterIndex
                return jump(minIdx - 1, placement: .end)
            }
            return false
        }
        let target = delta > 0 ? nextFrame() : previousFrame()
        switch target {
        case .chapter, .intro:
            settle(delta, target: target, animated: animated)
            return true
        case .loading(let targetIdx):
            return jump(targetIdx, placement: delta < 0 ? .end : .start)
        case .empty:
            return false
        }
    }
    @discardableResult
    private func jump(_ index: Int, placement: NovelReadingSession.ChapterPlacement = .start) -> Bool {
        guard index == -1 || session.chapters.indices.contains(index) else { return false }
        materialize()
        if index == -1 || !session.automatic { selectTab(.none) }
        presentation.menuVisible = false; updateChrome()
        forceReposition = true
        return session.commitChapter(index, placement: placement, continuingAutomatic: session.automatic)
    }
    private func changeChapter(_ delta: Int) { jump(session.chapterIndex + delta) }
    private func seek(_ ratio: Double) {
        if typographyKey?.scrolling == true {
            if let activeFrame = sectionFrames[session.chapterIndex] {
                let scrollable = max(0, activeFrame.height - scroll.bounds.height)
                let targetY = min(maxScrollY, max(0, activeFrame.minY + CGFloat(ratio) * scrollable))
                scroll.contentOffset = CGPoint(x: 0, y: targetY)
                automaticY = targetY
            }
        } else {
            currentPage = Int((ratio * Double(max(0, pages.count - 1))).rounded())
            refreshPagedFrames(); updateViewport()
        }
        publishAnchor(); loadVisibleImages()
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        if session.chapterIndex == -1 {
            presentation.menuVisible.toggle(); updateChrome(animated: true)
            return
        }
        if session.automatic {
            setAutoPanelExpanded(!presentation.autoPanelExpanded, animated: true)
            return
        }
        guard !session.loading else { return }
        if session.chapterIndex != -1, !imageFailures.isEmpty {
            let contentPoint = tap.location(in: scroll)
            if typographyKey?.scrolling == true {
                for section in scrollSections where contentPoint.y >= section.originY && contentPoint.y < section.originY + section.height {
                    let localPoint = CGPoint(x: contentPoint.x, y: contentPoint.y - section.originY)
                    if let hit = section.page.slice(localPoint.y, localPoint.y + 1).first(where: { $0.line == nil && $0.frame.contains(localPoint) }),
                       let item = activeStreamItems().first(where: { $0.index == section.chapterIndex }),
                       let identity = imageIdentity(for: item, blockIndex: hit.blockIndex),
                       imageFailures.remove(identity) != nil {
                        layoutTasks.needsImageAdmission = true
                        loadVisibleImages()
                        return
                    }
                }
            } else if pages.indices.contains(currentPage), scroll.bounds.contains(contentPoint),
                      let hit = pages[currentPage].slice(contentPoint.y, contentPoint.y + 1).first(where: { $0.line == nil && $0.frame.contains(contentPoint) }),
                      let item = activeStreamItems().first(where: { $0.index == session.chapterIndex }),
                      let identity = imageIdentity(for: item, blockIndex: hit.blockIndex),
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
        let direction = (distance == 0 ? speed : distance) < 0 ? 1 : -1
        let targetForDrag = direction > 0 ? nextFrame() : previousFrame()
        let canFollow = targetForDrag != .empty
        switch gesture.state {
        case .began:
            if animating { commitInFlightPageTurn() }
            presentation.menuVisible = false; updateChrome(animated: true)
            if direction > 0, case .loading(let idx) = nextFrame() {
                session.preloadChapter(idx)
            } else if direction < 0, case .loading(let idx) = previousFrame() {
                session.preloadChapter(idx)
            }
        case .changed:
            if pageMode != .instant {
                moveFrames(canFollow ? distance : 0)
            }
        case .ended:
            let threshold = max(56, scroll.bounds.width * 0.18)
            let committedDelta: Int
            if distance <= -threshold { committedDelta = 1 }
            else if distance >= threshold { committedDelta = -1 }
            else if speed <= -450 { committedDelta = 1 }
            else if speed >= 450 { committedDelta = -1 }
            else { committedDelta = 0 }
            if committedDelta != 0 {
                let target = committedDelta > 0 ? nextFrame() : previousFrame()
                if target != .empty {
                    settle(committedDelta, target: target, animated: true)
                    return
                }
            }
            if pageMode != .instant { settle(0, target: nil, animated: true) }
            else { moveFrames(0) }
        case .failed, .cancelled:
            if pageMode != .instant { settle(0, target: nil, animated: true) }
            else { moveFrames(0) }
        default: break
        }
    }
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var node = touch.view
        while let current = node, current !== view {
            if current is UIControl { return false }
            node = current.superview
        }
        guard let target = touch.view else { return false }
        if overlay.isPresented, target.isDescendant(of: overlay.topBar) || target.isDescendant(of: overlay.bottomBar) {
            return false
        }
        if let sheet, target.isDescendant(of: sheet) { return false }
        if !autoOverlay.panel.isHidden, target.isDescendant(of: autoOverlay.panel) { return false }
        if !topStatusBar.isHidden, target.isDescendant(of: topStatusBar) { return false }
        if !bottomStatusBar.isHidden, target.isDescendant(of: bottomStatusBar) { return false }
        return activePanel == .none || activePanel == .automatic
    }
    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan, let pan else { return true }
        let velocity = pan.velocity(in: view)
        return activePanel == .none && !session.loading && pageMode != .scroll
            && pan.location(in: view).x > 28 && abs(velocity.x) > abs(velocity.y)
    }

    private func syncActiveChapterForScroll(at scrollY: CGFloat) {
        guard !sectionFrames.isEmpty, !(session.chapterIndex == -1 && session.introNoAvailableSource) else { return }
        let readingLineY = scrollY + min(180, max(48, scroll.bounds.height * 0.35))
        let sorted = sectionFrames.sorted { $0.key < $1.key }
        let hit: Int
        if let matched = sorted.first(where: { $0.value.minY <= readingLineY && $0.value.maxY > readingLineY }) {
            hit = matched.key
        } else if let first = sorted.first, readingLineY < first.value.minY {
            hit = first.key
        } else if let last = sorted.last {
            hit = last.key
        } else {
            return
        }
        guard hit != session.chapterIndex else { return }
        let hitAnchor = anchorForScrollSection(hit, atScrollY: scrollY)
        let localY = sectionFrames[hit].map { max(0, scrollY - $0.minY) } ?? 0
        let oldSourceID = session.contentSource?.id
        session.activateStreamChapter(hit, initialAnchor: hitAnchor)
        let committedIndex = session.chapterIndex
        if committedIndex != hit || oldSourceID != session.contentSource?.id {
            pendingCrossSourceScrollPreserve = (chapterIndex: committedIndex, localY: localY)
            view.setNeedsLayout()
            layoutReady()
        }
        if committedIndex >= 0, let section = scrollSections.first(where: { $0.chapterIndex == committedIndex }) {
            pages = [section.page]
            currentPage = 0
        } else {
            pages = []
            currentPage = 0
        }
        renderedChapter = chapterKey
        updateChrome()
    }

    private func checkScrollBottomPreloadIfNeeded() {
        guard typographyKey?.scrolling == true, !session.loading, !session.isAutoSwitchingNextChapter,
              !(session.chapterIndex == -1 && session.introNoAvailableSource), activePanel != .catalog, activePanel != .sources else { return }
        let remaining = scroll.contentSize.height - scroll.bounds.height - globalScrollY
        let threshold: CGFloat = session.automatic ? max(480, scroll.bounds.height * 0.8) : 240
        guard remaining <= threshold else { return }
        let maxIdx = session.streamChapters.map(\.index).max() ?? session.chapterIndex
        guard session.chapters.indices.contains(maxIdx + 1) else { return }
        if session.hasPrefetchFailed(for: maxIdx + 1) {
            if session.feature.preferences.autoSwitchSource { session.loadNextChapterForBottom(after: maxIdx) }
            else { session.reportPrefetchFailure(for: maxIdx + 1) }
        } else { session.ensureAdjacentPreloaded(for: maxIdx, direction: 1) }
    }

    private func triggerScrollTopPreloadIfNeeded() {
        guard typographyKey?.scrolling == true, !session.loading else { return }
        let minIdx = session.streamChapters.map(\.index).min() ?? session.chapterIndex
        guard minIdx >= 0 else { return }
        if minIdx > 0 {
            topPullIndicator.center = CGPoint(x: scroll.bounds.width / 2, y: -28)
            topPullIndicator.startAnimating()
        }
        session.ensureAdjacentPreloaded(for: minIdx, direction: -1)
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !positioning, typographyKey?.scrolling == true else { return }
        let y = scrollView.contentOffset.y
        syncActiveChapterForScroll(at: max(0, y))
        updateViewport()
        loadVisibleImages()
        checkScrollBottomPreloadIfNeeded()
        if y < 0 {
            let minIdx = session.streamChapters.map(\.index).min() ?? session.chapterIndex
            if minIdx >= 0 {
                topPullIndicator.center = CGPoint(x: scroll.bounds.width / 2, y: max(-44, y / 2))
                if scrollView.isDragging && y <= -88 {
                    triggerScrollTopPreloadIfNeeded()
                }
            }
        }
        if session.automatic { publishAnchor() }
    }
    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        presentation.isUserDraggingScroll = true
        presentation.menuVisible = false; updateChrome(animated: true)
    }
    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if typographyKey?.scrolling == true, scrollView.contentOffset.y <= -88 {
            triggerScrollTopPreloadIfNeeded()
        }
        if !decelerate {
            finishScrollDrag()
            publishAnchor()
            if typographyKey?.scrolling == true {
                session.pruneStreamWindow(around: session.chapterIndex)
            }
        }
    }
    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        finishScrollDrag()
        publishAnchor()
        if typographyKey?.scrolling == true {
            session.pruneStreamWindow(around: session.chapterIndex)
        }
    }
    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        publishAnchor()
        if typographyKey?.scrolling == true {
            session.pruneStreamWindow(around: session.chapterIndex)
        }
    }
    public func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { publishAnchor() }

    private func finishScrollDrag() {
        automaticY = globalScrollY
        presentation.isUserDraggingScroll = false
        reconcileClock()
    }
    private func reconcileClock() {
        if session.automatic && isPageRendered && !presentation.isUserDraggingScroll && !session.loading { startClock() }
        else { stopClock() }
    }
    private func startClock() {
        guard displayLink == nil else { return }
        elapsed = 0; automaticY = globalScrollY
        let link = CADisplayLink(target: clock, selector: #selector(NovelReaderClock.tick(_:)))
        link.add(to: .main, forMode: .common); displayLink = link
    }
    private func stopClock() { displayLink?.invalidate(); displayLink = nil; elapsed = 0 }
    private func tick(_ link: CADisplayLink) {
        let dt = min(link.targetTimestamp - link.timestamp, 0.05)
        guard session.automatic, isPageRendered else { stopClock(); return }
        guard !session.loading, !animating, typographyKey?.scrolling == (pageMode == .scroll) else { return }
        if pageMode == .scroll {
            if automaticY >= maxScrollY {
                let maxIdx = session.streamChapters.map(\.index).max() ?? session.chapterIndex
                if session.nextChapterNoSourceIndex == maxIdx + 1 {
                    exitAutomaticReading(animated: true)
                } else if session.chapters.indices.contains(maxIdx + 1) {
                    if session.hasPrefetchFailed(for: maxIdx + 1) {
                        session.loadNextChapterForBottom(after: maxIdx)
                    } else {
                        session.ensureAdjacentPreloaded(for: maxIdx, direction: 1)
                    }
                } else {
                    exitAutomaticReading(animated: true)
                }
            } else {
                automaticY = min(maxScrollY, automaticY + CGFloat(dt * (12 + settings.automaticSpeed * 12)))
                scroll.contentOffset = CGPoint(x: 0, y: automaticY)
            }
        } else {
            elapsed += dt
            if elapsed >= max(3.5, 26 - settings.automaticSpeed * 2.25) {
                elapsed = 0
                if !turn(1, animated: true) { exitAutomaticReading(animated: true) }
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
            guard let self, isPageRendered, UIApplication.shared.applicationState == .active else { return }
            session.resume()
        }
        if !presentPageModal(confirmation) { session.resume() }
    }

    private func dismissPanel(keepingControls: Bool = false, preservingSourceSelection: Bool = false, animated: Bool = true) {
        if activePanel == .automatic { exitAutomaticReading(animated: animated); return }
        guard activePanel != .none else { presentation.menuVisible = keepingControls; updateChrome(animated: animated); return }
        let captured = formattingAnchor ?? currentAnchor()
        let wasBottomSheet = [.catalog, .settings, .font, .background, .spacing, .more].contains(activePanel)
        materialize()
        (sheet as? NovelReaderSourceSheet)?.stop()
        let outgoing = sheet
        sheet = nil
        if !preservingSourceSelection, activePanel == .catalog, session.sourceSelection != nil { session.cancelSourceSelection() }
        presentation.panel = .none
        if let captured { pendingTransitionAnchor = captured }
        formattingAnchor = nil
        Task { [session] in await session.flushSettings() }
        presentation.animating = false
        presentation.menuVisible = keepingControls
        if keepingControls { scrim.isHidden = true }
        let barSlide = max(overlay.bottomBar.bounds.height, 140)
        if wasBottomSheet, let outgoing, animated, !UIAccessibility.isReduceMotionEnabled {
            let slideY = keepingControls ? outgoing.bounds.height : max(outgoing.bounds.height + barSlide, 300)
            outgoing.isUserInteractionEnabled = false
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
        if session.automatic, panel != .automatic { exitAutomaticReading(animated: false) }
        if activePanel == .automatic, panel == .automatic { return }
        let captured = currentAnchor()
        let oldMode = pageMode
        let wasBottomSheet = [.catalog, .settings, .font, .background, .spacing, .more].contains(activePanel)
        let overlayWasPresented = overlay.isPresented
        let isBottomSheet = [.catalog, .settings, .font, .background, .spacing, .more].contains(panel)
        let isAutoPanel = panel == .automatic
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
        if isAutoPanel {
            presentation.autoPanelExpanded = false
            session.automatic = true
        }
        if oldMode != pageMode, let captured { pendingTransitionAnchor = captured }
        if panel == .settings || panel == .font || panel == .spacing || panel == .more || panel == .background {
            formattingAnchor = formattingAnchor ?? captured
        }
        let coversChrome = panel == .click || panel == .intro
        view.insertSubview(scrim, belowSubview: coversChrome ? dim : overlay)
        scrim.isHidden = panel == .none || isAutoPanel
        scrim.alpha = 1
        if isAutoPanel { view.setNeedsLayout(); scheduleLayout() }
        updateChrome(animated: animated)
        let content: UIView
        switch panel {
        case .none, .automatic: return
        case .catalog:
            let catalog = NovelReaderCatalogSheet(session: session, palette: readerPalette)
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
            let controls = NovelReaderSettingsSheet(settings: settings, panel: panel)
            controls.onPanel = { [weak self] in self?.selectTab($0) }
            controls.onChange = { [weak self] in self?.saveSettings($0) }
            controls.onRequestLayoutTransition = { [weak self] in self?.view.layoutIfNeeded() }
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
                picker.overrideUserInterfaceStyle = self.readerPalette.isNight ? .dark : .light
                picker.delegate = self
                self.colorUpdate = update
                self.present(picker, animated: true)
            }
            content = controls
        }
        sheet = content; content.accessibilityIdentifier = "novel.reader." + panel.rawValue
        view.insertSubview(content, belowSubview: isBottomSheet ? overlay : dim)
        content.translatesAutoresizingMaskIntoConstraints = false
        let sheetBottomAnchor = overlay.bottomBarTopAnchor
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
                content.bottomAnchor.constraint(lessThanOrEqualTo: overlay.bottomBarTopAnchor, constant: -12)
            ])
        case .sources:
            let preferredHeight = content.heightAnchor.constraint(equalTo: view.heightAnchor, multiplier: 0.54)
            preferredHeight.priority = .defaultHigh
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
                content.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
                content.topAnchor.constraint(equalTo: overlay.headerBarBottomAnchor, constant: 10),
                preferredHeight,
                content.bottomAnchor.constraint(lessThanOrEqualTo: overlay.bottomBarTopAnchor, constant: -10)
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
                let barSlide = max(overlay.bottomBar.bounds.height, 140)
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
            guard let name = params["panel"]?.stringValue else {
                throw DebugAPIError.invalidArgument("Invalid reader panel")
            }
            let expandsAutoPanel = name == "auto_panel" || name == "auto_pause"
            guard let panel = expandsAutoPanel ? .automatic : NovelReaderPanel(rawValue: name) else {
                throw DebugAPIError.invalidArgument("Invalid reader panel")
            }
            if panel == .automatic && session.content == nil {
                throw DebugAPIError.invalidState("Start reading first")
            }
            selectTab(panel, animated: false)
            if panel == .automatic { setAutoPanelExpanded(expandsAutoPanel, animated: false) }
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
