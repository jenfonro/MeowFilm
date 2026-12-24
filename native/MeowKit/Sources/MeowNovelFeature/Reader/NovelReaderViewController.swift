#if os(iOS)
import UIKit
import Combine
import MeowUI
import MeowDebug

@MainActor
public final class NovelReaderViewController: PageViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    public override var usesPageHeader: Bool { false }
    public override var pageChromePolicy: PageChromePolicy {
        PageChromePolicy(hidesDock: true, hidesMiniPlayer: true, isImmersiveReading: true)
    }
    public let session: NovelReadingSession
    private let scroll = UIScrollView(), backdrop = UIImageView(), dim = UIView()
    private let intro = NovelReaderIntroView(frame: .zero)
    private let prevFrame = NovelReaderTileView(), curFrame = NovelReaderTileView(), nextFrame = NovelReaderTileView()
    private struct TileSlot {
        let view: NovelReaderTileView
        var configuredSliceIndex: Int?
    }
    private var tiles: [TileSlot] = []
    private var tileWindow: (first: Int, size: CGSize)?
    private let top = UIStackView(), bottom = UIStackView(), quick = UIStackView()
    private let titleLabel = UILabel(), position = UILabel(), progress = UISlider()
    private let shelf = UIButton(type: .system), web = UIButton(type: .system), spinner = UIActivityIndicatorView(style: .medium)
    private let purchase = UIButton(type: .system), retryImages = UIButton(type: .system)
    private let previousButton = UIButton(type: .system), nextButton = UIButton(type: .system)
    private let auto = UIButton(type: .system), night = UIButton(type: .system)
    private let scrim = UIControl()
    private(set) var sheet: NovelReaderSheet?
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
    private var settings: NovelReadingSettings { session.feature.local.settings }
    var pageMode: NovelReadingMode {
        if activePanel == .automatic || activePanel == .paused {
            return settings.autoReadMode == .scroll ? .scroll : (settings.mode == .scroll ? .slide : settings.mode)
        }
        return settings.mode
    }
    private var palette: (name: String, background: String, foreground: String) { NovelReadingSettings.themes[settings.theme] }
    private var paper: UIColor { UIColor(novelHex: settings.background.isEmpty ? palette.background : settings.background) }
    private var ink: UIColor {
        let text = settings.bodyColor.isEmpty ? settings.foreground : settings.bodyColor
        return UIColor(novelHex: text.isEmpty ? palette.foreground : text)
    }
    private var surface: UIColor { settings.popupColor.isEmpty ? paper : UIColor(novelHex: settings.popupColor) }
    private var maxScrollY: CGFloat { max(0, scroll.contentSize.height + scroll.contentInset.bottom - scroll.bounds.height) }
    var offsetY: CGFloat { min(maxScrollY, max(0, scroll.contentOffset.y)) }
    private var chapterKey: String { session.book.installationId + "\n" + (session.anchor?.chapterUrl ?? "") }

    public init(session: NovelReadingSession, themeProvider: any PageThemeProviding) {
        self.session = session; super.init(themeProvider: themeProvider)
    }
    public override func loadView() { view = UIView() }
    public override func viewDidLoad() {
        super.viewDidLoad()
        updateBackdropImage(settings.theme == 7 ? nil : settings.backgroundImage)
        view.accessibilityIdentifier = "novel.reader"
        backdrop.contentMode = .scaleAspectFill; backdrop.clipsToBounds = true
        view.addSubview(backdrop); backdrop.pinEdges(to: view)
        scroll.delegate = self; scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsVerticalScrollIndicator = false; scroll.alwaysBounceVertical = true
        scroll.isDirectionalLockEnabled = true
        view.addSubview(scroll)
        for frame in [nextFrame, curFrame, prevFrame] {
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
        configureControls()
        scrim.backgroundColor = UIColor.black.withAlphaComponent(0.22)
        scrim.addAction(UIAction { [weak self] _ in self?.selectTab(.none) }, for: .touchUpInside)
        scrim.isHidden = true; view.addSubview(scrim); scrim.pinEdges(to: view)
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
            updateBackdropImage(settings.theme == 7 ? nil : settings.backgroundImage)
            layoutTasks.needsImageAdmission = true
            scheduleLayout()
        }
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(resigning), name: name, object: nil)
        }
        session.start()
    }

    private func configureControls() {
        for row in [top, bottom, quick] {
            row.layer.cornerRadius = 16; row.spacing = 6
            row.isLayoutMarginsRelativeArrangement = true
            row.directionalLayoutMargins = .init(top: 4, leading: 10, bottom: 4, trailing: 10)
            row.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(row)
        }
        top.alignment = .center; bottom.axis = .vertical; quick.axis = .vertical
        func button(_ item: UIButton, _ text: String, _ symbol: ReaderIcon?, _ id: String,
                    compactIcon: Bool = false, _ action: @escaping () -> Void) -> UIButton {
            item.accessibilityIdentifier = "novel.reader." + id; item.accessibilityLabel = text
            item.titleLabel?.font = .systemFont(ofSize: 14)
            if let symbol {
                item.setImage(icon(symbol), for: .normal)
                if compactIcon {
                    let width = item.widthAnchor.constraint(equalToConstant: 36)
                    width.priority = .init(999); width.isActive = true
                    item.setContentHuggingPriority(.required, for: .horizontal)
                    item.setContentCompressionResistancePriority(.init(999), for: .horizontal)
                }
            } else { item.setTitle(text, for: .normal) }
            let height = item.heightAnchor.constraint(greaterThanOrEqualToConstant: 40)
            height.priority = .init(999); height.isActive = true
            item.addAction(UIAction { _ in action() }, for: .touchUpInside)
            return item
        }
        top.addArrangedSubview(button(UIButton(type: .system), "返回", .back, "back", compactIcon: true) { [weak self] in
            self?.materialize(); self?.navigationController?.popViewController(animated: true)
        })
        titleLabel.font = .systemFont(ofSize: 16)
        titleLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        top.addArrangedSubview(titleLabel)
        top.addArrangedSubview(button(shelf, "放入书架", .shelf(session.shelfRetained), "shelf", compactIcon: true) { [weak self] in self?.toggleShelf() })
        top.addArrangedSubview(button(web, "打开书源网页", .web, "web", compactIcon: true) { [weak self] in
            guard let url = self?.bookURL else { return }
            UIApplication.shared.open(url)
        })
        quick.addArrangedSubview(button(auto, "自动阅读", .play, "automatic", compactIcon: true) { [weak self] in self?.selectTab(.automatic) })
        quick.addArrangedSubview(button(UIButton(type: .system), "刷新", .refresh, "refresh", compactIcon: true) { [weak self] in
            guard let self else { return }
            materialize()
            if session.chapters.isEmpty { session.start() } else { session.refreshCatalog() }
        })
        let chapter = UIStackView()
        chapter.spacing = 12
        chapter.addArrangedSubview(button(previousButton, "上一章", nil, "previous") { [weak self] in self?.changeChapter(-1) })
        progress.accessibilityIdentifier = "novel.reader.progress"
        progress.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            seek(Double(progress.value))
        }, for: .valueChanged)
        chapter.addArrangedSubview(progress)
        chapter.addArrangedSubview(button(nextButton, "下一章", nil, "next") { [weak self] in self?.changeChapter(1) })
        bottom.addArrangedSubview(chapter)
        let tabs = UIStackView()
        tabs.distribution = .fillEqually
        for (item, text, symbol, id, panel) in [
            (UIButton(type: .system), "目录", ReaderIcon.catalog, "catalog", NovelReaderPanel.catalog),
            (UIButton(type: .system), "换源", ReaderIcon.sources, "sources", .sources),
            (night, "日/夜", ReaderIcon.night(settings.theme == 7), "theme", .none),
            (UIButton(type: .system), "设置", ReaderIcon.settings, "settings", .settings)
        ] {
            tabs.addArrangedSubview(button(item, text, symbol, id) { [weak self] in
                if panel == .none { self?.toggleNight() } else { self?.selectTab(panel) }
            })
            var config = UIButton.Configuration.plain()
            config.image = icon(symbol); config.imagePlacement = .top; config.imagePadding = 5
            config.title = text; config.contentInsets = .init(top: 6, leading: 2, bottom: 6, trailing: 2)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { input in
                var input = input; input.font = .systemFont(ofSize: 13); return input
            }
            item.configuration = config
        }
        bottom.addArrangedSubview(tabs)
        bottom.addArrangedSubview(button(purchase, "购买本章", nil, "purchase") { [weak self] in self?.confirmPurchase() })
        bottom.addArrangedSubview(button(retryImages, "重试图片", nil, "retryImages") { [weak self] in
            self?.imageFailures.removeAll(); self?.imageTaskSlots.removeAll(); self?.retryImages.isHidden = true; self?.loadVisibleImages()
        })
        position.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); position.textAlignment = .center
        position.accessibilityIdentifier = "novel.reader.position"
        view.addSubview(position); position.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner); spinner.translatesAutoresizingMaskIntoConstraints = false
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            top.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 10),
            top.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -10),
            top.topAnchor.constraint(equalTo: safe.topAnchor),
            quick.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -10),
            quick.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
            bottom.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 10),
            bottom.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -10),
            bottom.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -24),
            position.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            position.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            position.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -2),
            position.heightAnchor.constraint(equalToConstant: 18),
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        updateChrome()
    }
    private enum ReaderIcon { case back, shelf(Bool), web, play, refresh, catalog, sources, night(Bool), settings }
    private func icon(_ item: ReaderIcon) -> UIImage? {
        switch item {
        case .back: return PageIcon.image(.back, size: PageIconMetrics.Size.menu)
        case .shelf(let retained): return PageIcon.system(retained ? .bookmarkFill : .bookmark, pointSize: PageIconMetrics.Size.menu)
        case .web: return PageIcon.system(.safari, pointSize: PageIconMetrics.Size.menu)
        case .play: return PageIcon.image(.play, size: PageIconMetrics.Size.menu)
        case .refresh: return PageIcon.image(.refresh, size: PageIconMetrics.Size.menu)
        case .catalog: return PageIcon.image(.list, size: PageIconMetrics.Size.menu)
        case .sources: return PageIcon.system(.arrowTriangle2Circlepath, pointSize: PageIconMetrics.Size.menu)
        case .night(let isNight): return PageIcon.system(isNight ? .sunMax : .moon, pointSize: PageIconMetrics.Size.menu)
        case .settings: return PageIcon.system(.textformatSize, pointSize: PageIconMetrics.Size.menu)
        }
    }
    private var bookURL: URL? {
        guard let url = URL(string: session.book.bookUrl), ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }
    private func updateChrome() {
        let inIntro = session.chapterIndex == -1
        let showing = menuShown && activePanel == .none
        top.isHidden = !showing && !inIntro
        bottom.isHidden = !showing || inIntro
        quick.isHidden = inIntro ? !session.chapters.isEmpty || session.loading : !showing
        auto.isHidden = inIntro; position.isHidden = inIntro
        titleLabel.text = inIntro ? session.book.name : session.content?.title
        web.isHidden = bookURL == nil
        shelf.setImage(icon(.shelf(session.shelfRetained)), for: .normal)
        shelf.accessibilityLabel = session.shelfRetained ? "已在书架" : "放入书架"
        night.configuration?.image = icon(.night(settings.theme == 7))
        nextButton.isEnabled = session.chapterIndex + 1 < session.chapters.count
        previousButton.isEnabled = session.chapterIndex >= 0
        purchase.isHidden = session.purchasableChapter == nil
        retryImages.isHidden = imageFailures.isEmpty
        for row in [top, bottom, quick] { row.backgroundColor = surface; row.tintColor = ink }
        position.textColor = ink; titleLabel.textColor = ink; spinner.color = ink
        if session.loading { spinner.startAnimating() } else { spinner.stopAnimating() }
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
        next.theme = settings.theme == 7 ? 0 : 7
        next.background = ""; next.foreground = ""; next.bodyColor = ""; next.popupColor = ""
        saveSettings(next)
    }
    private func saveSettings(_ value: NovelReadingSettings) {
        session.settingsChanged(value)
    }

    private func beginPositioning() { presentation.positioning = true }
    private func endPositioning() { presentation.positioning = false }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaLayoutGuide.layoutFrame
        intro.frame = CGRect(x: safe.minX, y: safe.minY + 48, width: safe.width, height: max(0, safe.height - 48))
        let isAutoBar = activePanel == .automatic || activePanel == .paused
        let bar: CGFloat = pageMode == .scroll ? 20 : (isAutoBar ? 164 : 20)
        let bottomInset: CGFloat = pageMode == .scroll && isAutoBar ? 144 : 0
        if scroll.contentInset.bottom != bottomInset {
            beginPositioning()
            scroll.contentInset.bottom = bottomInset
            endPositioning()
        }
        let frame = CGRect(x: safe.minX, y: safe.minY + settings.topMargin, width: safe.width,
                           height: max(1, safe.height - settings.topMargin - settings.bottomMargin - bar))
        if scroll.frame != frame {
            beginPositioning()
            scroll.frame = frame
            endPositioning()
            scheduleLayout()
        }
    }
    public override func applyTheme() {
        super.applyTheme()
        if isViewLoaded { updateBackdropImage(settings.theme == 7 ? nil : settings.backgroundImage); scheduleLayout() }
    }
    public override func pageDidBecomeVisible() {
        session.resume()
        layoutTasks.needsImageAdmission = true
        updateBackdropImage(settings.theme == 7 ? nil : settings.backgroundImage)
        (sheet as? NovelReaderSourceSheet)?.start()
        scheduleLayout()
    }
    public override func pageDidFinishAppearing() { scheduleLayout() }
    public override func viewWillDisappear(_ animated: Bool) {
        materialize()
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
        !animating && sheet == nil && (pageMode == .scroll || currentPage == 0 || point.x <= 24)
    }
    @objc private func resigning() {
        materialize()
        if activePanel == .automatic { selectTab(.paused) }
        session.pauseAutomatic(); stopClock()
    }

    private func consumeSessionFeedback() {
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
            intro.update(session: session, theme: theme, ink: ink, visible: isPageVisible)
        }
        let changed = renderedContent != session.content || renderedChapter != chapterKey
        if changed {
            images.removeAll(); imageSizes.removeAll(); imageFailures.removeAll(); imageTaskSlots.removeAll()
            retryImages.isHidden = true
            renderedChapter = chapterKey; renderedContent = session.content; layoutKey = nil
        }
        guard let content = session.content else {
            if !pages.isEmpty {
                invalidateTiles()
                for frame in [prevFrame, curFrame, nextFrame] { frame.clear() }
                pages = []; currentPage = 0; position.text = nil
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
        let reposition = layoutKey != key || placement == .end || session.needsPositioning
        var displayedAnchor: NovelAnchor?
        if reposition {
            let anchor = changed || session.needsPositioning ? session.anchor : currentAnchor()
            if key.scrolling || placement == .end { displayedAnchor = nil }
            else { displayedAnchor = anchor }
            if layoutKey != key {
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
        tileWindow = nil
        for slot in tiles.indices {
            tiles[slot].configuredSliceIndex = nil
            tiles[slot].view.clear()
        }
    }
    private func refreshFrames() {
        guard let key = layoutKey, !pages.isEmpty else { return }
        invalidateTiles()
        for (delta, frame) in [(-1, prevFrame), (0, curFrame), (1, nextFrame)] {
            frame.isHidden = key.scrolling || !pages.indices.contains(currentPage + delta)
            frame.transform = .identity
            guard !frame.isHidden else { frame.clear(); continue }
            frame.frame = CGRect(origin: .zero, size: key.size)
            frame.isOpaque = backdrop.image == nil
            frame.backgroundColor = backdrop.image == nil ? paper : .clear
            frame.configure(page: pages[currentPage + delta], originY: 0, images: images.reduce(into: [Int: UIImage]()) { $0[$1.key.blockIndex] = $1.value }, ink: ink)
            frame.layer.shadowColor = UIColor.black.cgColor
            frame.layer.shadowRadius = 6; frame.layer.shadowOffset = CGSize(width: 3, height: 0)
            frame.layer.shadowPath = UIBezierPath(rect: CGRect(x: key.size.width - 1, y: 0, width: 1, height: key.size.height)).cgPath
        }
        if key.scrolling { updateTiles() } else { moveFrames(0) }
    }
    private func updateTiles() {
        let height = NovelReaderTileView.tileHeight
        let start = max(0, Int(offsetY / height) - 1)
        let size = scroll.bounds.size
        guard tileWindow?.first != start || tileWindow?.size != size else { return }
        if let tileWindow, tileWindow.size != size { invalidateTiles() }
        tileWindow = (start, size)
        let count = Int(ceil(size.height / height)) + 3
        while tiles.count < count {
            let tile = NovelReaderTileView()
            tile.isHidden = true
            tile.isOpaque = false; tile.backgroundColor = .clear; tile.isUserInteractionEnabled = false
            scroll.addSubview(tile); tiles.append(TileSlot(view: tile))
        }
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
            tile.configure(page: pages[0], originY: y, images: images.reduce(into: [Int: UIImage]()) { $0[$1.key.blockIndex] = $1.value }, ink: ink)
            tiles[slot].configuredSliceIndex = index
            tile.isHidden = false
        }
    }
    private func updateViewport() {
        guard let key = layoutKey, pages.indices.contains(currentPage) else { return }
        if key.scrolling { updateTiles() }
        let ratio = key.scrolling ? offsetY / max(1, maxScrollY) : CGFloat(currentPage) / CGFloat(max(1, pages.count - 1))
        if !progress.isTracking { progress.value = Float(ratio) }
        let detail = key.scrolling ? "\(Int(ratio * 100))%" : "\(currentPage + 1)/\(pages.count)"
        let text = (session.content?.title ?? "") + "  " + detail
        if position.text != text { position.text = text }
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
    private func publishAnchor() {
        guard !positioning, !session.needsPositioning, let anchor = currentAnchor() else { return }
        session.display(anchor)
    }
    private func materialize() {
        publishAnchor()
        session.savePosition()
    }
    private func currentImageIdentity(for index: Int) -> NovelReaderImageIdentity? {
        guard let content = session.content, let source = session.contentSource,
              content.blocks.indices.contains(index), let url = content.blocks[index].src else { return nil }
        return NovelReaderImageIdentity(key: NovelImageStore.Key(source: source, bookUrl: session.book.bookUrl, url: url, kind: "content"), chapterUrl: chapterKey, blockIndex: index)
    }
    private func loadVisibleImages() {
        guard isPageVisible, !session.closed, renderedChapter == chapterKey, let content = session.content, pages.indices.contains(currentPage),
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
                } else if let error {
                    if (error as? NovelError) == .imageReleaseFailed { session.feature.error = error.localizedDescription }
                    imageFailures.insert(identity); retryImages.isHidden = false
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
        prevFrame.transform = CGAffineTransform(translationX: x - width, y: 0)
        curFrame.transform = CGAffineTransform(translationX: cover ? min(0, x) : x, y: 0)
        nextFrame.transform = CGAffineTransform(translationX: cover ? 0 : width + x, y: 0)
        nextFrame.isHidden = currentPage + 1 >= pages.count || (cover && x >= 0)
        prevFrame.layer.shadowOpacity = cover && x > 0 ? 0.4 : 0
        curFrame.layer.shadowOpacity = cover && x < 0 ? 0.4 : 0
        if backdrop.image != nil {
            curFrame.backgroundColor = x == 0 ? .clear : paper
            prevFrame.backgroundColor = paper; nextFrame.backgroundColor = paper
        }
    }
    private func settle(_ delta: Int, animated: Bool) {
        let target = currentPage + delta
        let duration = animated && pageMode != .instant && !UIAccessibility.isReduceMotionEnabled ? Double(settings.animateDurationMs) / 1000 : 0
        let complete: (Bool) -> Void = { [weak self] finished in
            guard let self else { return }
            presentation.animating = false
            if finished, pages.indices.contains(target), delta != 0 {
                currentPage = target
                refreshFrames(); updateViewport(); publishAnchor(); loadVisibleImages()
            } else { moveFrames(0) }
        }
        if duration == 0 { complete(true); return }
        presentation.animating = true
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut, .beginFromCurrentState], animations: {
            self.moveFrames(-CGFloat(delta) * self.scroll.bounds.width)
        }, completion: complete)
    }
    @discardableResult
    func turn(_ delta: Int, animated: Bool) -> Bool {
        guard !session.loading, !animating else { return false }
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
        let point = tap.location(in: view)
        let row = min(2, max(0, Int(3 * point.y / view.bounds.height)))
        let column = min(2, max(0, Int(3 * point.x / view.bounds.width)))
        let action = settings.clickAreaMode == .threeZone ? settings.threeZoneActions[row] : settings.nineGridActions[row * 3 + column]
        switch action {
        case .menu: presentation.menuVisible.toggle(); updateChrome()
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
            presentation.menuVisible = false; updateChrome()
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
        guard let target = touch.view, !(target is UIControl), !animating else { return false }
        if [top, bottom, quick].contains(where: { target.isDescendant(of: $0) }) { return false }
        if let sheet, target.isDescendant(of: sheet) { return false }
        return activePanel == .none || activePanel == .automatic || activePanel == .paused
    }
    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan, let pan else { return true }
        let velocity = pan.velocity(in: view)
        return activePanel == .none && !session.loading && (session.chapterIndex == -1 || pageMode != .scroll)
            && pan.location(in: view).x > 24 && abs(velocity.x) > abs(velocity.y)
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
        presentation.menuVisible = false; updateChrome()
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
        let dt = min(rawDt, 0.1); lastTick = link.timestamp
        guard session.automatic, isPageVisible else { stopClock(); return }
        guard !session.loading, !animating, layoutKey?.scrolling == (pageMode == .scroll) else { return }
        if pageMode == .scroll {
            if automaticY >= maxScrollY {
                if !jump(session.chapterIndex + 1) { selectTab(.paused) }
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

    private func dismissPanel(preservingSourceSelection: Bool = false) {
        guard activePanel != .none else { presentation.menuVisible = false; updateChrome(); return }
        materialize()
        (sheet as? NovelReaderSourceSheet)?.stop()
        sheet?.removeFromSuperview(); sheet = nil
        if !preservingSourceSelection, activePanel == .catalog, session.sourceSelection != nil { session.cancelSourceSelection() }
        presentation.panel = .none
        session.automatic = false
        scrim.isHidden = true
        presentation.animating = false
        presentation.menuVisible = false
        updateChrome()
    }
    private func selectTab(_ panel: NovelReaderPanel) {
        if panel == .none { dismissPanel(); return }
        let wasAutomatic = activePanel == .automatic || activePanel == .paused
        let isAutoPanel = panel == .automatic || panel == .paused
        materialize()
        (sheet as? NovelReaderSourceSheet)?.stop()
        sheet?.removeFromSuperview(); sheet = nil
        if activePanel == .catalog, panel != .catalog, session.sourceSelection != nil { session.cancelSourceSelection() }
        dismissPanel(preservingSourceSelection: panel == .catalog); presentation.panel = panel; presentation.menuVisible = false; session.automatic = panel == .automatic
        scrim.isHidden = panel == .none || isAutoPanel
        if wasAutomatic != isAutoPanel { view.setNeedsLayout(); scheduleLayout() }
        updateChrome()
        let content: NovelReaderSheet
        switch panel {
        case .none: return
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
            content = NovelReaderSheet(title: "简介", surface: surface, ink: ink)
            let text = UITextView()
            text.backgroundColor = .clear; text.textColor = ink; text.font = .systemFont(ofSize: 16)
            text.text = session.book.intro; text.isEditable = false
            content.body.addArrangedSubview(text)
        case .click:
            let editor = NovelClickAreaEditorView(settings: settings, surface: surface, ink: ink)
            editor.onSave = { [weak self] value in self?.saveSettings(value); self?.selectTab(.none) }
            content = editor
        default:
            let controls = NovelReaderSettingsSheet(settings: settings, panel: panel, surface: surface, ink: ink)
            controls.onPanel = { [weak self] in self?.selectTab($0) }
            controls.onChange = { [weak self] in self?.saveSettings($0) }
            controls.onTab = { [weak self] panel in
                guard let self else { return }
                presentation.panel = panel
                sheet?.accessibilityIdentifier = "novel.reader." + panel.rawValue
            }
            controls.onAuto = { [weak self] in self?.selectTab($0 ? .automatic : .paused) }
            controls.onPhoto = { [weak self] in self?.choosePhoto() }
            controls.onColor = { [weak self] name, value, update in
                guard let self else { return }
                let dialog = ManagementDialog(title: name, action: "保存", themeProvider: themeProvider)
                let input = ManagementDialog.input(placeholder: "#RRGGBB")
                input.text = value; dialog.addInput(input, title: name)
                dialog.submit = {
                    let value = (input.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard value.isEmpty || value.count == 7 && value.first == "#" && UInt64(value.dropFirst(), radix: 16) != nil else {
                        throw NovelError.invalidInput("颜色格式为 #RRGGBB")
                    }
                    update(value)
                    return true
                }
                presentPageModal(dialog)
            }
            content = controls
        }
        sheet = content; content.accessibilityIdentifier = "novel.reader." + panel.rawValue
        content.onClose = { [weak self] in self?.selectTab(.none) }
        view.insertSubview(content, belowSubview: dim)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        if panel == .click {
            content.topAnchor.constraint(equalTo: view.topAnchor).isActive = true
        } else if !isAutoPanel {
            let fraction: CGFloat = panel == .catalog || panel == .sources ? 0.78 : 0.64
            content.heightAnchor.constraint(equalTo: view.heightAnchor, multiplier: fraction).isActive = true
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
            selectTab(panel)
        default: throw DebugAPIError.invalidArgument("Unknown reader command")
        }
        await session.waitUntilLoaded(); consumeSessionFeedback(); layoutTasks.needsImageAdmission = true; layoutReady()
        return debugContent(maxItems: 50, includeRaw: false).toJSON()
    }
}
#endif
