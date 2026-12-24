#if os(iOS)
import UIKit
import Combine
import MeowDebug
import MeowUI

@MainActor
public protocol FilmPlaybackPage: AnyObject {
    var filmPlaybackModel: FilmPlaybackModel? { get }
}

extension FilmPlaybackModel {
    public func makeVideoView() -> UIView? { sessionID.map { media.makeVideoView(sessionID: $0) } }
}

/// Passive controls over the App's one native video surface.
@MainActor
public final class FilmPlayerViewController: PageViewController, FilmPlaybackPage, UIGestureRecognizerDelegate {
    enum ControlsState: Equatable { case visible, hidden }
    enum PanelState: Equatable { case none, settings, info, rate }
    enum SeekState: Equatable { case idle, seeking(target: Double, cancelling: Bool) }
    enum HoldState: Equatable { case idle, active(rate: Double) }
    enum ScreenLockState: Equatable { case unlocked, locked(mask: UIInterfaceOrientationMask) }
    enum MenuID: Hashable { case pan, quality, rate, volume }
    enum OrientationPreference { case portrait, landscape }
    struct FilmPlayerInteractionState {
        var controls: ControlsState = .visible
        var panel: PanelState = .none
        var seek: SeekState = .idle
        var hold: HoldState = .idle
        var screenLock: ScreenLockState = .unlocked
        var orientationPreference: OrientationPreference = .landscape
        var shortVideo = false
        var openMenus = Set<MenuID>()
    }
    enum TapKind { case single, double }
    enum InteractionAction {
        case tapVideo(region: FilmPlayerScreenRegion, tap: TapKind)
        case playPause, seekByStep(forward: Bool)
        case beginSeek(target: Double, haptic: Bool), moveSeek(target: Double, cancelling: Bool), endSeek
        case beginHold(rate: Double), endHold
        case volumeChanged(value: Double), brightnessChanged(value: Double), panFeedbackStarted(haptic: Bool)
        case episodeStep(forward: Bool), cancelGesture, toggleOrientation
        case openPanel(PanelState), closePanel, lockToggle
        case menuWillOpen(MenuID), menuDidClose(MenuID), controlsAutoHideScheduled, hideControls
        case orientationChanged, setShortVideo(enabled: Bool)
    }
    private(set) var interaction = FilmPlayerInteractionState()
    func dispatch(_ action: InteractionAction) {
        switch action {
        case .tapVideo(let region, let kind):
            let preferences = model.playerPreferences
            let tap = kind == .single
                ? (region == .center ? preferences.singleTapCenter : preferences.singleTapSides)
                : (region == .center ? preferences.doubleTapCenter : preferences.doubleTapSides)
            switch tap {
            case .none: break
            case .toggleControls: interaction.controls = interaction.controls == .visible ? .hidden : .visible
            case .playPause: dispatch(.playPause)
            case .seek: if region != .center { dispatch(.seekByStep(forward: region == .right)) }
            }
            if interaction.controls == .visible { controlsAutoHideScheduled() } else { cancelAutoHide() }
        case .playPause: model.pauseOrResume(); showControls()
        case .seekByStep(let forward): model.seekByStep(forward: forward); showControls()
        case .volumeChanged(let value): model.setVolume(value)
        case .brightnessChanged(let value):
            guard let screen = view.window?.screen else { break }
            if brightnessScreen !== screen { restoreBrightness(); brightnessScreen = screen; originalBrightness = screen.brightness; panStartBrightness = screen.brightness }
            screen.brightness = CGFloat(value)
        case .episodeStep(let next):
            if (next ? model.snapshot?.player.canNext : model.snapshot?.player.canPrevious) == true { model.send(next ? "next" : "previous") }
            else { enqueueNotice(title: next ? "已是最后一集" : "已是第一集") }
        case .cancelGesture:
            if case .active = interaction.hold, let holdToken { model.endTemporaryRate(holdToken); self.holdToken = nil }
            if let panStartBrightness { brightnessScreen?.brightness = panStartBrightness }
            model.cancelTemporaryRate(); restoreBrightness()
            panInteraction = nil; sliderIdentity = nil; scrubbing = false
            interaction.seek = .idle; interaction.hold = .idle
            clearSeekPreview()
        case .toggleOrientation: interaction.orientationPreference = interaction.orientationPreference == .portrait ? .landscape : .portrait; requestOrientationUpdate()
        case .beginSeek(let target, let haptic):
            interaction.seek = .seeking(target: target, cancelling: false); cancelAutoHide()
            if haptic && model.playerPreferences.hapticSeek { feedback.selectionChanged() }
        case .moveSeek(let target, let cancelling):
            if case .seeking = interaction.seek { interaction.seek = .seeking(target: target, cancelling: cancelling) }
        case .endSeek:
            if case .seeking(let target, false) = interaction.seek { model.seek(to: target) }
            interaction.seek = .idle
            if interaction.controls == .visible { controlsAutoHideScheduled() }
        case .panFeedbackStarted(let haptic): if haptic { feedback.selectionChanged() }
        case .beginHold(let rate):
            holdToken = model.beginTemporaryRate()
            guard holdToken != nil else { return }
            interaction.hold = .active(rate: rate)
            if model.playerPreferences.hapticHold { feedback.selectionChanged() }
            interaction.controls = .hidden
        case .endHold:
            if let holdToken { model.endTemporaryRate(holdToken) }
            holdToken = nil
            interaction.hold = .idle
            interaction.controls = .visible
        case .openPanel(let panel): interaction.panel = panel
        case .closePanel: interaction.panel = .none
        case .lockToggle:
            if case .unlocked = interaction.screenLock {
                interaction.screenLock = .locked(mask: currentOrientationMask())
                interaction.controls = .hidden; interaction.panel = .none
                PagePopupMenu.dismissActive(animated: false); interaction.openMenus.removeAll()
                updateLockButton(); scheduleLockButtonFade()
            } else { interaction.screenLock = .unlocked; interaction.controls = .visible; lockFadeTask?.cancel(); lockFadeTask = nil; updateLockButton() }
            requestOrientationUpdate()
        case .menuWillOpen(let id): interaction.openMenus.insert(id)
        case .menuDidClose(let id): interaction.openMenus.remove(id)
        case .controlsAutoHideScheduled: controlsAutoHideScheduled()
        case .hideControls: interaction.controls = .hidden
        case .orientationChanged: requestOrientationUpdate()
        case .setShortVideo(let enabled):
            PagePopupMenu.dismissActive(animated: false)
            interaction.panel = .none
            interaction.shortVideo = enabled
            interaction.orientationPreference = enabled ? .portrait : .landscape
            interaction.screenLock = .unlocked
            lockFadeTask?.cancel(); lockFadeTask = nil; updateLockButton()
            model.requestedShortVideoMode = enabled
            model.command("shortvideo", parameters: ["enabled": .bool(enabled)])
            requestOrientationUpdate()
        }
        render()
    }
    private let presentationOwner = UUID()
    public var filmPlaybackModel: FilmPlaybackModel? { model }
    public var debugActivePanel: String {
        guard isViewLoaded else { return "none" }
        if !settingsPanel.isHidden { return "settings" }
        if !infoPanel.isHidden { return "info" }
        if shortVideoRateButton.isSelected { return "rate" }
        if pan.isSelected { return "pan" }
        if quality.isSelected { return "quality" }
        return "none"
    }
    public var debugSeekPreview: DebugJSONValue {
        guard case .seeking(let target, let cancelling) = interaction.seek else { return .null }
        return .object(["target": .number(target), "duration": .number(model.mediaState.duration), "cancelling": .bool(cancelling)])
    }
    private func syncModelState() {
        if lastControlIdentity != model.controlIdentity { lastControlIdentity = model.controlIdentity; cancelVideoGestures() }
        let effectiveShort = model.requestedShortVideoMode || model.snapshot?.player.shortVideo == true
        if effectiveShort != interaction.shortVideo {
            interaction.shortVideo = effectiveShort
            interaction.orientationPreference = effectiveShort ? .portrait : .landscape
            interaction.panel = .none; interaction.screenLock = .unlocked
            PagePopupMenu.dismissActive(animated: false)
            lockFadeTask?.cancel(); lockFadeTask = nil; updateLockButton(); requestOrientationUpdate()
        }
        let error = model.playerErrorMessage
        if !hadError && error != nil { interaction.controls = .visible }
        hadError = error != nil
        render()
        if interaction.controls == .visible && !keepsControlsVisible { controlsAutoHideScheduled() }
    }
    public var debugControlsVisible: Bool { isViewLoaded && top.alpha > 0.01 && !top.isHidden }
    public var debugPanOptionTitles: [String] { pan.optionValues.map(\.1) }
    public var debugQualityOptionTitles: [String] { quality.optionValues.map(\.1) }
    public func debugSetPanel(_ panel: String, open: Bool?) -> Bool {
        guard isViewLoaded else { return false }
        if open == false || panel == "none" || (open == nil && debugActivePanel == panel) {
            PagePopupMenu.dismissActive(animated: false)
            dispatch(.closePanel); showControls(); return true
        }
        switch panel {
        case "settings":
            dispatch(.openPanel(.settings)); showControls(); view.layoutIfNeeded(); return true
        case "info":
            dispatch(.openPanel(.info)); showControls(); return true
        case "pan", "quality", "rate":
            let button = panel == "pan" ? pan : panel == "quality" ? quality : shortVideoRateButton
            guard button.isEnabled, !button.isHidden, !button.optionValues.isEmpty,
                  (panel == "rate") == isShortVideo else { return false }
            dispatch(.closePanel)
            showControls()
            button.sendActions(for: .touchUpInside)
            return true
        default: return false
        }
    }
    public var onDismiss: (() -> Void)?
    let model: FilmPlaybackModel
    let video = UIView()
    private let top = UIStackView(), bottom = UIStackView()
    private let topGradientView = UIView(), bottomGradientView = UIView()
    private var topLeading: NSLayoutConstraint!, topTrailing: NSLayoutConstraint!, topTop: NSLayoutConstraint!, bottomLeading: NSLayoutConstraint!, bottomTrailing: NSLayoutConstraint!, bottomBottom: NSLayoutConstraint!
    private let rotateButton = FilmPlayerButton(type: .system), lockButton = FilmPlayerButton(type: .system)
    private var lockFadeTask: Task<Void, Never>?
    private var edgeLeading: CGFloat = 16
    private var edgeTrailing: CGFloat = 16
    private var rotateLeading: NSLayoutConstraint!
    private var lockTrailing: NSLayoutConstraint!
    private var topGradientBottom: NSLayoutConstraint!
    private var bottomGradientTop: NSLayoutConstraint!
    private let topGradientLayer = CAGradientLayer()
    private let bottomGradientLayer = CAGradientLayer()
    private let transport = UIStackView(), sourceControls = UIStackView(), controlGroups = UIStackView()
    private let titleLabel = UILabel(), sourceLabel = UILabel(), stateLabel = UILabel()
    private let activity = FilmBufferRingView()
    private let centerPlayButton = UIButton(type: .system)
    private let holdBadge = FilmHoldSpeedBadgeView()
    private let seekPreview = FilmSeekPreviewCardView()
    private var panStartBrightness: CGFloat?
    var hasExitedCancelZone = false
    private let backButton = FilmPlayerButton(type: .system)
    private let exitShortVideoButton = FilmPlayerButton(type: .system)
    private let shortVideoRateButton = FilmPlayerMenuButton(type: .system)
    private let seekRow = UIStackView()
    private var displayedShortMode: Bool?
    var isShortVideo: Bool { interaction.shortVideo }
    private var requiredGroupWidth: CGFloat = 0
    private var measuredButtonTitles: [String?] = []
    private let centralStatus = UIStackView()
    private let play = FilmPlayerButton(type: .system), previous = FilmPlayerButton(type: .system), nextButton = FilmPlayerButton(type: .system)
    private let seek = FilmProgressSlider(), volume = UISlider()
    private let position = UILabel(), duration = UILabel()
    private let pip = FilmPlayerButton(type: .system), settings = FilmPlayerButton(type: .system), shortVideo = FilmPlayerButton(type: .system)
    private let sound = FilmPlayerButton(type: .system)
    private let infoButton = FilmPlayerButton(type: .system)
    private let skipChapter = FilmPlayerButton(type: .system)
    private let rateGrid = UIStackView(), scaleGrid = UIStackView()
    private let rateRows = [UIStackView(), UIStackView()]
    private var rateGridButtons: [UIButton] = [], scaleGridButtons: [UIButton] = []
    private var rateGridValues: [Double] = []
    private let pan = FilmPlayerMenuButton(type: .system), quality = FilmPlayerMenuButton(type: .system)
    private let change = FilmPlayerButton(type: .system), block = FilmPlayerButton(type: .system)
    let settingsPanel = UIScrollView()
    let infoPanel = UIView()
    private let infoRows = UIStackView()
    private var statValues: [UILabel] = []
    private let videoAddress = FilmVideoAddressView()
    private var videoView: UIView?
    private var videoSession: UUID?
    var scrubbing = false
    private var scaleMode: FilmVideoScale = .fit
    var openMenus: Set<MenuID> {
        get { interaction.openMenus }
        set { interaction.openMenus = newValue }
    }
    var singleTap: UITapGestureRecognizer!, doubleTap: UITapGestureRecognizer!
    var videoPan: UIPanGestureRecognizer!, hold: UILongPressGestureRecognizer!
    var panInteraction: FilmPlayerPanInteraction?
    var holdToken: UUID?
    private var lastControlIdentity: FilmPlayerControlIdentity?
    private var hadError = false
    var sliderIdentity: FilmPlayerControlIdentity?
    var brightnessScreen: UIScreen?
    var originalBrightness: CGFloat?
    var cancellingVideoGestures = false
    let feedback = UISelectionFeedbackGenerator()
    private var returnOrientation: UIInterfaceOrientation?
    var dismissing = false
    private var didNotifyDismiss = false
    private var lastControlsVisible: Bool?
    private static let playIcon = PageIcon.image(.play, size: 14)
    private static let pauseIcon = PageIcon.image(.pause, size: 14)
    private static let mutedIcon = PageIcon.system(.speakerSlashFill, pointSize: 14)
    private static let soundIcon = PageIcon.system(.speakerWave2Fill, pointSize: 14)
    private static let standardSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 14, weight: .regular, scale: .medium)
    private static let wideSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .regular, scale: .medium)
    private static let wideSymbols: Set<PageIcon.SystemSymbol> = [.infoCircle, .pip, .speakerWave2Fill, .speakerSlashFill]
    /// Player-scoped dark menu theme seeded from the player's `#22C55E` accent so
    /// `PagePopupMenu` never falls back to a light page palette over black video.
    private static let playerMenuTheme = PageTheme(colors: .custom(0x22C55E), dark: true)
    private static let bottomContentInset: CGFloat = 10

    public init(model: FilmPlaybackModel, themeProvider: any PageThemeProviding) {
        self.model = model
        interaction.shortVideo = model.requestedShortVideoMode || model.snapshot?.player.shortVideo == true
        interaction.orientationPreference = interaction.shortVideo ? .portrait : .landscape
        super.init(themeProvider: themeProvider)
        modalPresentationStyle = .fullScreen
        pageTitle = "播放"
    }

    /// Capture the page orientation before UIKit rotates its scene for playback.
    public func present(from presenter: UIViewController, animated: Bool = false, completion: (() -> Void)? = nil) {
        returnOrientation = presenter.viewIfLoaded?.window?.windowScene?.interfaceOrientation ??
            presenter.preferredInterfaceOrientationForPresentation
        presenter.present(self, animated: animated, completion: completion)
    }

    public override var usesPageHeader: Bool { false }
    public override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        if case .locked(let mask) = interaction.screenLock { return mask }
        return interaction.orientationPreference == .portrait ? .portrait : .landscape
    }
    var isInteractionLocked: Bool { if case .locked = interaction.screenLock { true } else { false } }
    public override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { interaction.orientationPreference == .portrait ? .portrait : .landscapeRight }
    public override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    public override var prefersStatusBarHidden: Bool { true }
    public override var prefersHomeIndicatorAutoHidden: Bool { top.alpha == 0 }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    public override func pageDidBecomeVisible() {
        model.setPresentationVisible(true, owner: presentationOwner)
        if model.executionStage == nil { _ = model.open() }
        interaction.controls = .visible
        render()
    }

    public override func pageDidBecomeHidden() {
        model.setPresentationVisible(false, owner: presentationOwner)
        resetScreenLock()
        cancelVideoGestures()
        restoreBrightness()
        cancelAutoHide()
        dispatch(.closePanel)
        PagePopupMenu.dismissActive(animated: false)
        openMenus.removeAll()
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.accessibilityIdentifier = "film.player"
        view.backgroundColor = .black
        video.backgroundColor = .black
        video.accessibilityIdentifier = "film.player.video"
        view.addSubview(video); video.pinEdges(to: view)
        centerPlayButton.backgroundColor = UIColor(red: 0x14/255.0, green: 0x14/255.0, blue: 0x14/255.0, alpha: 0x7A/255.0)
        centerPlayButton.layer.borderWidth = 1
        centerPlayButton.layer.borderColor = UIColor(white: 1.0, alpha: 0x2E/255.0).cgColor
        centerPlayButton.tintColor = .white
        centerPlayButton.layer.cornerRadius = 31
        centerPlayButton.setImage(PageIcon.image(.play, size: 26), for: .normal)
        centerPlayButton.accessibilityLabel = "播放"
        centerPlayButton.addAction(UIAction { [weak model] _ in model?.pauseOrResume() }, for: .touchUpInside)
        for overlay in [centerPlayButton, holdBadge, seekPreview] as [UIView] {
            overlay.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(overlay)
            overlay.centerXAnchor.constraint(equalTo: view.centerXAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            centerPlayButton.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            centerPlayButton.widthAnchor.constraint(equalToConstant: 62),
            centerPlayButton.heightAnchor.constraint(equalToConstant: 62),
            holdBadge.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            seekPreview.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        stateLabel.font = .systemFont(ofSize: 15, weight: .regular)
        stateLabel.textColor = UIColor(red: 248/255, green: 250/255, blue: 252/255, alpha: 245/255)
        stateLabel.textAlignment = .center; stateLabel.numberOfLines = 0
        stateLabel.accessibilityIdentifier = "film.player.state"
        centralStatus.addArrangedSubview(activity)
        centralStatus.addArrangedSubview(stateLabel)
        centralStatus.axis = .vertical; centralStatus.spacing = 10; centralStatus.alignment = .center
        centralStatus.isUserInteractionEnabled = false; centralStatus.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(centralStatus)
        NSLayoutConstraint.activate([
            centralStatus.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            centralStatus.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            centralStatus.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, multiplier: 0.7),
        ])
        configureTop()
        configureTransport()
        configureBottom()
        configureSettings()
        configureInfoPanel()
        configureSideButtons()
        configureGradients()
        configureVideoGestures()
        view.bringSubviewToFront(seekPreview)
        observeDistinct(model.$switchingStatusTitle.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$requestedShortVideoMode.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.syncModelState()
        }
        observeDistinct(model.$snapshot.removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSamePresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.syncModelState() }
        observeDistinct(model.$presentation.removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSamePresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$opening.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$presentationStatus.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$observationError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$actionError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$mediaStopError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$sessionReleaseError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observe(model.mediaStore.didChange.eraseToAnyPublisher(), immediateOnMain: true, whenVisible: true) { [weak self] _ in
            self?.syncModelState()
        }
        render()
    }

    private func configureTop() {
        configure(backButton, title: "返回", id: "close", image: PageIcon.image(.back, size: 18)) { [weak self] in self?.dismissPlayer() }
        titleLabel.font = .systemFont(ofSize: 17, weight: .regular)
        titleLabel.textColor = .white; titleLabel.numberOfLines = 1
        titleLabel.accessibilityIdentifier = "film.player.title"
        sourceLabel.font = .systemFont(ofSize: 12, weight: .regular); sourceLabel.textColor = .lightGray
        sourceLabel.numberOfLines = 1; sourceLabel.accessibilityIdentifier = "film.player.source"
        let titles = UIStackView(arrangedSubviews: [titleLabel, sourceLabel])
        titles.axis = .vertical; titles.spacing = 3
        for child in [backButton, titles] { top.addArrangedSubview(child) }
        configure(infoButton, title: "统计信息", id: "info", symbol: .infoCircle) { [weak self] in self?.debugSetPanel("info", open: nil) }
        top.addArrangedSubview(infoButton)
        configure(exitShortVideoButton, title: "退出短视频", id: "exit-short-video",
                  image: PageIcon.image(.shortVideoExit, size: 18)) { [weak self] in
            guard let self else { return }; self.dispatch(.setShortVideo(enabled: false))
        }
        top.addArrangedSubview(exitShortVideoButton)
        top.spacing = 8
        top.alignment = .center; top.isLayoutMarginsRelativeArrangement = true
        top.directionalLayoutMargins = .init(top: 3, leading: 6, bottom: 3, trailing: 6); top.layer.cornerRadius = 25
        top.accessibilityIdentifier = "film.player.top-controls"
        top.translatesAutoresizingMaskIntoConstraints = false
        topLeading = top.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16)
        topTrailing = top.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16)
        topTop = top.topAnchor.constraint(equalTo: view.topAnchor, constant: 8)
        view.addSubview(top)
        NSLayoutConstraint.activate([
            topLeading, topTrailing, topTop,
            top.heightAnchor.constraint(equalToConstant: 50),
        ])
    }

    private func configureGradients() {
        for gradient in [topGradientView, bottomGradientView] {
            gradient.isUserInteractionEnabled = false
            gradient.translatesAutoresizingMaskIntoConstraints = false
            view.insertSubview(gradient, at: 1)
        }
        topGradientView.accessibilityIdentifier = "film.player.top-gradient"
        bottomGradientView.accessibilityIdentifier = "film.player.bottom-gradient"
        topGradientLayer.colors = [UIColor.black.withAlphaComponent(0.62).cgColor, UIColor.clear.cgColor]
        topGradientLayer.startPoint = CGPoint(x: 0.5, y: 0); topGradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
        bottomGradientLayer.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.72).cgColor]
        bottomGradientLayer.startPoint = CGPoint(x: 0.5, y: 0); bottomGradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
        topGradientView.layer.addSublayer(topGradientLayer); bottomGradientView.layer.addSublayer(bottomGradientLayer)
        topGradientBottom = topGradientView.bottomAnchor.constraint(equalTo: top.bottomAnchor)
        bottomGradientTop = bottomGradientView.topAnchor.constraint(equalTo: bottom.topAnchor, constant: -72)
        NSLayoutConstraint.activate([
            topGradientView.leadingAnchor.constraint(equalTo: view.leadingAnchor), topGradientView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topGradientView.topAnchor.constraint(equalTo: view.topAnchor), topGradientBottom,
            bottomGradientView.leadingAnchor.constraint(equalTo: view.leadingAnchor), bottomGradientView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomGradientTop, bottomGradientView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func configureSideButtons() {
        configureSideButton(rotateButton, symbol: .rectanglePortraitRotate, id: "rotate")
        rotateButton.accessibilityLabel = "旋转屏幕"
        rotateButton.addAction(UIAction { [weak self] _ in
            self?.dispatch(.toggleOrientation)
        }, for: .touchUpInside)
        view.addSubview(rotateButton)
        configureSideButton(lockButton, symbol: .lockOpen, id: "lock")
        lockButton.addAction(UIAction { [weak self] _ in self?.dispatch(.lockToggle) }, for: .touchUpInside)
        view.addSubview(lockButton)
        rotateLeading = rotateButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: edgeLeading)
        lockTrailing = lockButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -edgeTrailing)
        NSLayoutConstraint.activate([
            rotateLeading, rotateButton.centerYAnchor.constraint(equalTo: view.centerYAnchor), rotateButton.widthAnchor.constraint(equalToConstant: 44), rotateButton.heightAnchor.constraint(equalToConstant: 44),
            lockTrailing, lockButton.centerYAnchor.constraint(equalTo: view.centerYAnchor), lockButton.widthAnchor.constraint(equalToConstant: 44), lockButton.heightAnchor.constraint(equalToConstant: 44),
        ])
        updateLockButton()
    }

    private func configureSideButton(_ button: FilmPlayerButton, symbol: PageIcon.SystemSymbol, id: String) {
        var configuration = UIButton.Configuration.plain()
        configuration.cornerStyle = .capsule
        configuration.baseForegroundColor = .white
        configuration.contentInsets = .init(top: 0, leading: 0, bottom: 0, trailing: 0)
        configuration.background.backgroundInsets = .init(top: 4, leading: 4, bottom: 4, trailing: 4)
        configuration.background.backgroundColor = UIColor.black.withAlphaComponent(0.42)
        configuration.background.strokeWidth = 1
        configuration.background.strokeColor = UIColor.white.withAlphaComponent(0.10)
        configuration.image = PageIcon.system(symbol, pointSize: 14)
        configuration.preferredSymbolConfigurationForImage = Self.standardSymbolConfiguration
        button.configuration = configuration
        button.tintColor = .white
        button.accessibilityIdentifier = "film.player.\(id)"
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func updateEdgeInsets() {
        guard isViewLoaded, topLeading != nil else { return }
        let inset = view.safeAreaInsets
        let landscape = view.bounds.width > view.bounds.height
        let cornerClearance: CGFloat = 18
        edgeLeading = landscape ? cornerClearance : 16
        edgeTrailing = landscape ? cornerClearance : 16
        func update(_ c: NSLayoutConstraint, _ next: CGFloat) {
            if abs(c.constant - next) > 0.5 { c.constant = next }
        }
        update(topLeading, edgeLeading); update(bottomLeading, edgeLeading)
        update(topTrailing, -edgeTrailing); update(bottomTrailing, -edgeTrailing)
        update(topTop, max(8, inset.top))
        update(bottomBottom, -(landscape ? max(10, inset.bottom - 8) : max(12, inset.bottom)))
        if rotateLeading != nil {
            let orientation = view.window?.windowScene?.interfaceOrientation
            let leftCutout = landscape && orientation == .landscapeRight
            let rightCutout = landscape && orientation == .landscapeLeft
            update(rotateLeading, leftCutout ? max(cornerClearance, inset.left) : edgeLeading)
            update(lockTrailing, -(rightCutout ? max(cornerClearance, inset.right) : edgeTrailing))
        }
    }

    private func currentOrientationMask() -> UIInterfaceOrientationMask {
        return switch view.window?.windowScene?.interfaceOrientation {
        case .portrait: .portrait
        case .portraitUpsideDown: .portraitUpsideDown
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        default: interaction.orientationPreference == .portrait ? .portrait : .landscape
        }
    }

    private func requestOrientationUpdate() {
        setNeedsUpdateOfSupportedInterfaceOrientations()
        view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: supportedInterfaceOrientations))
    }

    private func updateLockButton() {
        lockButton.configuration?.image = PageIcon.system(isInteractionLocked ? .lockFill : .lockOpen, pointSize: 14)
        lockButton.accessibilityLabel = isInteractionLocked ? "解锁屏幕" : "锁定屏幕"
    }

    private func scheduleLockButtonFade() {
        lockFadeTask?.cancel()
        lockFadeTask = Task { [weak self] in
            do { try await ContinuousClock().sleep(for: .milliseconds(2200)) } catch { return }
            guard let self, isInteractionLocked else { return }
            UIView.animate(withDuration: 0.25, animations: {
                self.lockButton.alpha = 0
            }, completion: { _ in
                self.lockButton.isUserInteractionEnabled = false
                self.lockButton.accessibilityElementsHidden = true
            })
        }
    }

    func toggleLockButtonVisibility() {
        guard isInteractionLocked else { return }
        lockFadeTask?.cancel()
        if lockButton.alpha < 0.01 {
            lockButton.alpha = 1; lockButton.isUserInteractionEnabled = true
            lockButton.accessibilityElementsHidden = false; scheduleLockButtonFade()
        } else {
            lockButton.isUserInteractionEnabled = false
            lockButton.accessibilityElementsHidden = true
            UIView.animate(withDuration: 0.25) { self.lockButton.alpha = 0 }
            lockFadeTask?.cancel(); lockFadeTask = nil
        }
    }

    private func resetScreenLock() {
        guard isInteractionLocked else { return }
        interaction.screenLock = .unlocked
        lastControlsVisible = nil
        lockFadeTask?.cancel(); lockFadeTask = nil
        lockButton.alpha = 1; rotateButton.isUserInteractionEnabled = true
        requestOrientationUpdate(); updateLockButton()
    }

    private func configureTransport() {
        configure(previous, title: "上一集", id: "previous", symbol: .backwardEndFill) { [weak model] in model?.send("previous") }
        configure(play, title: "播放", id: "play-pause", image: Self.playIcon) { [weak model] in model?.pauseOrResume() }
        configure(nextButton, title: "下一集", id: "next", symbol: .forwardEndFill) { [weak model] in model?.send("next") }
        configure(sound, title: "音量", id: "volume-menu", symbol: .speakerWave2Fill) { [weak self] in
            guard let self else { return }
            dispatch(.openPanel(.settings))
            view.layoutIfNeeded()
            settingsPanel.scrollRectToVisible(volume.convert(volume.bounds, to: settingsPanel), animated: false)
        }
        let separator = UILabel()
        separator.text = "/"; separator.textColor = .lightGray
        separator.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        for label in [position, duration] {
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            label.textColor = .white
            label.setContentHuggingPriority(.required, for: .horizontal)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let time = row([position, separator, duration])
        time.spacing = 4
        time.isLayoutMarginsRelativeArrangement = true
        time.directionalLayoutMargins = .init(top: 0, leading: 6, bottom: 0, trailing: 6)
        for child in [previous, play, nextButton, sound, time] { transport.addArrangedSubview(child) }
                transport.backgroundColor = .clear; transport.layer.cornerRadius = 0
        transport.alignment = .center; transport.spacing = 4
        transport.accessibilityIdentifier = "film.player.transport-controls"
    }

    private func configureBottom() {
        seek.accessibilityIdentifier = "film.player.seek"; seek.accessibilityLabel = "播放进度"
        seek.isAccessibilityElement = true; seek.accessibilityTraits = .adjustable
        configure(shortVideoRateButton, title: "倍速", id: "short-rate") {}
        applyOptionMenu(shortVideoRateButton, title: "倍速", command: "rate", parameter: "rate")
        seekRow.alignment = .center; seekRow.spacing = 8
        seekRow.addArrangedSubview(shortVideoRateButton)
        seekRow.addArrangedSubview(seek)
        bottom.addArrangedSubview(seekRow)
        seek.heightAnchor.constraint(equalToConstant: 28).isActive = true
        seek.onBegin = { [weak self] in
            guard let self else { return }
            sliderIdentity = model.controlIdentity
            scrubbing = sliderIdentity != nil
            dispatch(.beginSeek(target: seek.value, haptic: false))
            showControls()
        }
        seek.onMove = { [weak self] target, point in
            guard let self, scrubbing else { return }
            if case .idle = interaction.seek { dispatch(.beginSeek(target: target, haptic: false)) }
            dispatch(.moveSeek(target: target, cancelling: isInsidePreview(seek.convert(point, to: view))))
            position.text = model.playbackTime(target)
        }
        seek.onFinish = { [weak self] completion in
            guard let self else { return }
            if let completion, let sliderIdentity, sliderIdentity == model.controlIdentity {
                let cancelling = completion.dragging && isInsidePreview(seek.convert(completion.point, to: view))
                if cancelling {
                    dispatch(.cancelGesture)
                } else {
                    dispatch(.moveSeek(target: completion.value, cancelling: false))
                    dispatch(.endSeek)
                }
            } else { dispatch(.cancelGesture) }
            sliderIdentity = nil; scrubbing = false
            clearSeekPreview()
            render()
            showControls()
        }
        seek.onStep = { [weak model] in model?.seekByStep(forward: $0) }
        configure(pan, title: "网盘", id: "pan", symbol: nil) {}
        pan.widthAnchor.constraint(lessThanOrEqualToConstant: 110).isActive = true
        pan.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        applyOptionMenu(pan, title: "网盘", command: "pan", parameter: "provider")
        configure(quality, title: "画质", id: "quality", symbol: nil) {}
        quality.widthAnchor.constraint(lessThanOrEqualToConstant: 74).isActive = true
        quality.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        applyOptionMenu(quality, title: "画质", command: "quality", parameter: "quality")
        configure(change, title: "换源", id: "switch", symbol: nil) { [weak model] in model?.send("switch") }
        configure(block, title: "错源", id: "block", symbol: nil) { [weak self] in self?.confirmBlock() }
        configure(skipChapter, title: "跳过片头", id: "skip-chapter", symbol: nil) { [weak model] in model?.skipChapter() }
        skipChapter.isHidden = true
        configure(pip, title: "画中画", id: "pip", symbol: .pip) { [weak model] in
            guard let model else { return }
            if model.mediaState.pictureInPicture { model.stopPictureInPicture() }
            else { model.startPictureInPicture() }
        }
        configure(settings, title: "设置", id: "settings", image: PageIcon.image(.settings, size: 15)) { [weak self] in
            guard let self else { return }
            dispatch(interaction.panel == .settings ? .closePanel : .openPanel(.settings))
            if interaction.panel == .settings { view.layoutIfNeeded() }
        }
        for child in [pan, quality, change, block, pip, settings] { sourceControls.addArrangedSubview(child) }
                sourceControls.backgroundColor = .clear; sourceControls.layer.cornerRadius = 0
        sourceControls.alignment = .center; sourceControls.spacing = 4
        sourceControls.accessibilityIdentifier = "film.player.source-controls"
        controlGroups.axis = .horizontal; controlGroups.alignment = .center
        controlGroups.distribution = .equalSpacing; controlGroups.spacing = 12
        controlGroups.addArrangedSubview(transport); controlGroups.addArrangedSubview(sourceControls)
        bottom.axis = .vertical
        bottom.isLayoutMarginsRelativeArrangement = true
        bottom.directionalLayoutMargins = .init(top: 8, leading: 10, bottom: 8, trailing: 10)
        bottom.spacing = 4
        bottom.backgroundColor = UIColor(white: 20.0 / 255, alpha: 0.45)
        bottom.layer.cornerRadius = 20
        bottom.layer.cornerCurve = .continuous
        bottom.clipsToBounds = true
        bottom.addArrangedSubview(controlGroups)
        bottom.accessibilityIdentifier = "film.player.bottom-controls"
        bottom.translatesAutoresizingMaskIntoConstraints = false
        bottomLeading = bottom.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16)
        bottomTrailing = bottom.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16)
        bottomBottom = bottom.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12)
        view.addSubview(bottom)
        NSLayoutConstraint.activate([bottomLeading, bottomTrailing, bottomBottom])
        skipChapter.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(skipChapter)
        NSLayoutConstraint.activate([
            skipChapter.trailingAnchor.constraint(equalTo: bottom.trailingAnchor),
            skipChapter.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -8),
            skipChapter.topAnchor.constraint(greaterThanOrEqualTo: top.bottomAnchor, constant: 8),
        ])
    }

    public override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        updateEdgeInsets()
        let columnAxis: NSLayoutConstraint.Axis = view.bounds.width > view.bounds.height ? .horizontal : .vertical
        if infoRows.axis != columnAxis {
            infoRows.axis = columnAxis
            infoRows.distribution = columnAxis == .horizontal ? .fillEqually : .fill
            infoRows.alignment = columnAxis == .horizontal ? .top : .fill
        }
        let available = view.bounds.width - edgeLeading - edgeTrailing -
            bottom.layoutMargins.left - bottom.layoutMargins.right
        let axis: NSLayoutConstraint.Axis = requiredGroupWidth <= available ? .horizontal : .vertical
        guard controlGroups.axis != axis else { return }
        controlGroups.axis = axis
        controlGroups.alignment = axis == .horizontal ? .center : .trailing
        controlGroups.distribution = axis == .horizontal ? .equalSpacing : .fill
    }

    public override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateEdgeInsets()
        view.setNeedsLayout()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        topGradientLayer.frame = topGradientView.bounds
        bottomGradientLayer.frame = bottomGradientView.bounds
    }

    private func measureControlGroups() {
        let buttons = [previous, play, nextButton, sound, pan, quality, change, block, pip, settings]
        let titles: [String?] = buttons.map { $0.isHidden ? nil : ($0.configuration?.title ?? "") }
        guard titles != measuredButtonTitles else { return }
        measuredButtonTitles = titles
        let visible = buttons.filter { !$0.isHidden }
        let buttonWidth = visible.reduce(CGFloat.zero) { result, button in
            result + max(44, button.intrinsicContentSize.width)
        }
        let clock = ("00:00:00 / 00:00:00" as NSString).size(withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)]).width
        requiredGroupWidth = buttonWidth + clock + 12 + 24 + 12 + CGFloat(visible.count - 1) * 4
        view.setNeedsLayout()
    }

    private func configureSettings() {
        rateGrid.axis = .vertical
        rateGrid.spacing = 8
        rateGrid.distribution = .fillEqually
        scaleGrid.axis = .horizontal
        scaleGrid.spacing = 8
        scaleGrid.distribution = .fillEqually
        rateGrid.translatesAutoresizingMaskIntoConstraints = false
        rateGrid.heightAnchor.constraint(equalToConstant: 72).isActive = true
        for row in rateRows {
            row.axis = .horizontal
            row.spacing = 8
            row.distribution = .fillEqually
            row.translatesAutoresizingMaskIntoConstraints = false
            row.heightAnchor.constraint(equalToConstant: 32).isActive = true
            rateGrid.addArrangedSubview(row)
        }
        scaleGrid.translatesAutoresizingMaskIntoConstraints = false
        scaleGrid.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let rateTitle = UILabel()
        rateTitle.text = "播放速度"
        rateTitle.font = .systemFont(ofSize: 12, weight: .regular)
        rateTitle.textColor = .lightGray
        let scaleTitle = UILabel()
        scaleTitle.text = "画面比例"
        scaleTitle.font = .systemFont(ofSize: 12, weight: .regular)
        scaleTitle.textColor = .lightGray
        volume.accessibilityIdentifier = "film.player.volume"
        volume.accessibilityLabel = "播放音量"
        volume.heightAnchor.constraint(equalToConstant: 44).isActive = true
        volume.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            model.setVolume(Double(volume.value))
        }, for: .valueChanged)
        configure(shortVideo, title: "短视频", id: "short-video", symbol: nil) { [weak self] in guard let self else { return }; self.dispatch(.setShortVideo(enabled: !self.isShortVideo)) }
        let content = UIStackView(arrangedSubviews: [
            rateTitle, rateGrid, scaleTitle, scaleGrid,
            settingRow("音量", volume), row([shortVideo], equal: true),
        ])
        content.axis = .vertical
        content.spacing = 8
        content.isLayoutMarginsRelativeArrangement = true
        content.directionalLayoutMargins = .init(top: 8, leading: 12, bottom: 8, trailing: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        settingsPanel.backgroundColor = UIColor(red: 18/255, green: 18/255, blue: 18/255, alpha: 0.92)
        settingsPanel.layer.cornerRadius = 14
        settingsPanel.layer.borderWidth = 1
        settingsPanel.layer.borderColor = UIColor.white.withAlphaComponent(0.12).cgColor
        settingsPanel.clipsToBounds = true
        settingsPanel.isHidden = true
        settingsPanel.accessibilityIdentifier = "film.player.settings-panel"
        settingsPanel.translatesAutoresizingMaskIntoConstraints = false
        settingsPanel.addSubview(content)
        view.addSubview(settingsPanel)
        let height = settingsPanel.heightAnchor.constraint(equalTo: content.heightAnchor)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([
            settingsPanel.topAnchor.constraint(greaterThanOrEqualTo: top.bottomAnchor, constant: 8),
            settingsPanel.trailingAnchor.constraint(equalTo: bottom.trailingAnchor),
            settingsPanel.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
            settingsPanel.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
            settingsPanel.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, constant: -24),
            settingsPanel.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -4),
            height,
            content.leadingAnchor.constraint(equalTo: settingsPanel.contentLayoutGuide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: settingsPanel.contentLayoutGuide.trailingAnchor),
            content.topAnchor.constraint(equalTo: settingsPanel.contentLayoutGuide.topAnchor),
            content.bottomAnchor.constraint(equalTo: settingsPanel.contentLayoutGuide.bottomAnchor),
            content.widthAnchor.constraint(equalTo: settingsPanel.frameLayoutGuide.widthAnchor),
        ])
    }

    private func configureInfoPanel() {
        let heading = UILabel()
        heading.text = "统计信息"; heading.font = .systemFont(ofSize: 16, weight: .regular); heading.textColor = .white
        let close = UIButton(type: .system)
        close.setImage(PageIcon.image(.close, size: 13), for: .normal)
        close.tintColor = .white
        close.widthAnchor.constraint(equalToConstant: 44).isActive = true
        close.heightAnchor.constraint(equalToConstant: 44).isActive = true
        close.accessibilityLabel = "关闭"
        close.addAction(UIAction { [weak self] _ in
            self?.dispatch(.closePanel); self?.showControls()
        }, for: .touchUpInside)
        let header = UIStackView(arrangedSubviews: [heading, UIView(), close]); header.axis = .horizontal
        let scroll = UIScrollView()
        infoRows.spacing = 16
        infoRows.alignment = .top
        infoRows.distribution = .fillEqually
        infoRows.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(infoRows)
        let technical = UIStackView(), business = UIStackView()
        for column in [technical, business] {
            column.axis = .vertical; column.spacing = 10
            infoRows.addArrangedSubview(column)
        }
        func addRow(_ name: String, value: UIView, to column: UIStackView) {
            let label = UILabel()
            label.text = name
            label.font = .systemFont(ofSize: 12)
            label.textColor = .lightGray
            column.addArrangedSubview(label)
            column.setCustomSpacing(3, after: label)
            column.addArrangedSubview(value)
        }
        for (index, entry) in model.statsRows.enumerated() {
            let value = UILabel()
            value.font = .systemFont(ofSize: 15)
            value.textColor = .white
            value.numberOfLines = 0
            statValues.append(value)
            addRow(entry.name, value: value, to: index < 5 ? technical : business)
            if index == 0 { addRow("Video url", value: videoAddress, to: technical) }
        }
        let content = UIStackView(arrangedSubviews: [header, scroll]); content.axis = .vertical; content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false
        infoPanel.backgroundColor = UIColor(red: 18/255, green: 18/255, blue: 18/255, alpha: 0.92)
        infoPanel.layer.cornerRadius = 14; infoPanel.layer.borderWidth = 1
        infoPanel.layer.borderColor = UIColor.white.withAlphaComponent(0.12).cgColor
        infoPanel.clipsToBounds = true; infoPanel.isHidden = true
        infoPanel.translatesAutoresizingMaskIntoConstraints = false
        infoPanel.addSubview(content); view.addSubview(infoPanel)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: infoPanel.leadingAnchor, constant: 12), content.trailingAnchor.constraint(equalTo: infoPanel.trailingAnchor, constant: -12),
            content.topAnchor.constraint(equalTo: infoPanel.topAnchor, constant: 8), content.bottomAnchor.constraint(equalTo: infoPanel.bottomAnchor, constant: -8),
            infoPanel.trailingAnchor.constraint(equalTo: bottom.trailingAnchor), infoPanel.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -4),
            infoPanel.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 8),
            infoPanel.widthAnchor.constraint(equalTo: bottom.widthAnchor, multiplier: 0.9),
            infoRows.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            infoRows.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            infoRows.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            infoRows.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            infoRows.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        ])
    }

    private func updateInfoPanel() {
        guard !infoPanel.isHidden else {
            videoAddress.address = nil
            return
        }
        for (label, entry) in zip(statValues, model.statsRows) where label.text != entry.value {
            label.text = entry.value
        }
        videoAddress.address = model.mediaState.activeURL?.absoluteString ?? "-"
    }

    func isInsidePreview(_ point: CGPoint) -> Bool { seekPreview.frame.contains(point) }

    func updatePreview(_ target: Double, cancelling: Bool) {
        if case .seeking = interaction.seek { interaction.seek = .seeking(target: target, cancelling: cancelling) }
        centerPlayButton.isHidden = true
    }

    func clearSeekPreview() {
        seekPreview.isHidden = true
    }

    private func confirmBlock() {
        guard let snapshot = model.snapshot,
              let occurrenceID = snapshot.current?.occurrenceID else { return }
        let alert = presentPageConfirmation(
            title: "错源",
            message: snapshot.work.title,
            confirmTitle: "屏蔽并换源",
            destructive: true,
            onConfirm: { [weak self, weak model] in
                model?.send("block", parameters: ["occurrenceId": .string(occurrenceID)])
                self?.showControls()
            },
            onCancel: { [weak self] in
                self?.showControls()
            }
        )
        alert?.overrideUserInterfaceStyle = .dark
    }

    func render() {
        guard isViewLoaded else { return }
        if videoSession != model.sessionID, let surface = model.makeVideoView() {
            videoView?.removeFromSuperview(); videoView = surface; videoSession = model.sessionID
            video.insertSubview(surface, at: 0); surface.pinEdges(to: video)
            model.setVideoScale(scaleMode)
        }
        let state = model.mediaState, snapshot = model.snapshot
        if case .seeking(let target, let cancelling) = interaction.seek, state.duration > 0 {
            seekPreview.show(time: model.playbackTime(target) + " / " + model.playbackTime(state.duration), cancelling: cancelling)
        } else { seekPreview.isHidden = true }
        let kind = snapshot?.work.kind
        let short = interaction.shortVideo
        if displayedShortMode != short {
            displayedShortMode = short
            sourceLabel.isHidden = short; infoButton.isHidden = short
            exitShortVideoButton.isHidden = !short
            shortVideoRateButton.isHidden = !short
            rotateButton.isHidden = short; lockButton.isHidden = short
            controlGroups.isHidden = short
            for button in [backButton, exitShortVideoButton] {
                button.configuration?.background.strokeWidth = short ? 0 : 1
                button.setNeedsUpdateConfiguration()
            }
            top.backgroundColor = short ? .clear : UIColor(white: 20.0 / 255, alpha: 0.45)
            bottom.backgroundColor = top.backgroundColor
        }
        let title = model.presentation?.work.title ?? snapshot?.work.title ?? ""
        let episode = snapshot?.player.activeEpisodeLabel ?? ""
        let nextTitle = short && !episode.isEmpty ? title + " · " + episode : title
        if titleLabel.text != nextTitle { titleLabel.text = nextTitle }
        let activeSource = model.executionStage == nil ? nil : snapshot?.current
        let nextSource: String? = if let snap = snapshot, model.executionStage != nil {
            [snap.player.activeSourceLabel, snap.player.activeEpisodeLabel].filter { !$0.isEmpty }.joined(separator: " · ")
        } else {
            nil
        }
        if sourceLabel.text != nextSource { sourceLabel.text = nextSource }
        settingsPanel.isHidden = interaction.panel != .settings
        infoPanel.isHidden = interaction.panel != .info
        updateInfoPanel()
        let playing = model.canControlPlayback
        play.isEnabled = playing || model.canStartPlayback || (model.snapshot?.noSources != true && !model.closed)
        let paused = !playing || state.paused
        setImage(paused ? Self.playIcon : Self.pauseIcon, on: play)
        play.accessibilityLabel = paused ? "播放" : "暂停"
        seek.duration = state.duration
        seek.buffered = state.bufferedPosition
        if !scrubbing { seek.value = panInteraction?.previewPosition ?? state.position }
        seek.accessibilityValue = model.playbackTime(seek.value) + " / " + model.playbackTime(state.duration)
        let seekEnabled = playing && state.duration > 0
        if seek.isEnabled != seekEnabled {
            seek.isEnabled = seekEnabled
            if !seekEnabled, scrubbing {
                scrubbing = false
                sliderIdentity = nil
            }
        }
        let positionText = model.playbackTime(panInteraction?.previewPosition ?? (scrubbing ? seek.value : state.position))
        if position.text != positionText { position.text = positionText }
        let durationText = model.playbackTime(state.duration)
        if duration.text != durationText { duration.text = durationText }
        let volumeValue = Float(state.volume)
        if volume.value != volumeValue { volume.value = volumeValue }
        volume.isEnabled = playing
        sound.isEnabled = playing
        setImage(state.volume == 0 ? Self.mutedIcon : Self.soundIcon, on: sound)
        sound.accessibilityValue = "\(Int(state.volume * 100))%"
        updateSettingsGrids(state: state)
        pip.isEnabled = state.pictureInPicture || playing && state.pictureInPictureAvailable
        pip.isSelected = state.pictureInPicture
        pip.accessibilityLabel = state.pictureInPicture ? "退出画中画" : "画中画"
        previous.isHidden = !(model.executionStage != nil && snapshot?.player.canPrevious == true)
        nextButton.isHidden = !(model.executionStage != nil && snapshot?.player.canNext == true)
        previous.isEnabled = !previous.isHidden
        nextButton.isEnabled = !nextButton.isHidden
        shortVideo.isSelected = snapshot?.player.shortVideo == true
        setTitle(shortVideo.isSelected ? "短视频：开" : "短视频", on: shortVideo)
        shortVideo.isEnabled = model.executionStage != nil && kind != .movie && model.playbackStatus != .unavailable
        if let segment = model.skipSegment {
            let skipTitle = segment.kind == .intro ? "跳过片头" : "跳过片尾"
            setTitle(skipTitle, on: skipChapter)
            skipChapter.accessibilityLabel = skipTitle
            skipChapter.isHidden = false
        } else { skipChapter.isHidden = true }
        let playable = model.hasPlayableResolution
        pan.optionValues = snapshot?.player.availablePans.map {
            ($0.key, FilmPanProvider(rawValue: $0.key)?.shortTitle ?? $0.label)
        } ?? []
        quality.optionValues = snapshot?.player.availableQualities.map {
            ($0.key, FilmResourceQuality(rawValue: $0.key)?.title ?? $0.label)
        } ?? []
        shortVideoRateButton.optionValues = model.availableRates.map { (String($0), rateTitle(for: $0)) }
        shortVideoRateButton.selectedValue = String(state.rate)
        setTitle(rateTitle(for: state.rate), on: shortVideoRateButton)
        let provider = activeSource?.provider ?? snapshot?.player.activePan
        pan.isHidden = provider?.isEmpty != false
        pan.isEnabled = playable && !pan.optionValues.isEmpty
        quality.isEnabled = playable && !quality.optionValues.isEmpty
        change.isEnabled = playable && snapshot?.player.canSwitchSource == true
        block.isEnabled = playable && snapshot?.player.canBlockSource == true
        let panTitle = provider.flatMap(FilmPanProvider.init(rawValue:))?.shortTitle ?? "网盘"
        let selectedQuality = snapshot?.player.availableQualities.first(where: { $0.active })?.key
            ?? snapshot?.player.activeQuality
        let qualityTitle = state.qualityBadge ?? selectedQuality.flatMap(FilmResourceQuality.init(rawValue:))?.title ?? "画质"
        setTitle(panTitle, on: pan)
        setTitle(qualityTitle, on: quality)
        pan.accessibilityValue = panTitle; quality.accessibilityValue = qualityTitle
        selectMenu(pan, value: snapshot?.player.availablePans.first(where: { $0.active })?.key ?? provider)
        selectMenu(quality, value: selectedQuality?.isEmpty == false ? selectedQuality : state.decodedQuality?.rawValue)
        measureControlGroups()
        let notice = model.playerErrorMessage == nil ? model.currentErrorNotice : nil
        syncErrorSource("film.player.notice", message: notice?.message, token: notice?.token) { [weak model] in
            if let notice { model?.acknowledgeError(token: notice.token) }
        }
        holdBadge.setActive(holdToken != nil)
        let error = model.playerErrorMessage
        let message = error ?? model.playerStatusTitle
        let buffering = model.hasVideoOutput && state.buffering && model.switchingStatusTitle == nil && error == nil
        centralStatus.isHidden = !buffering && message == nil
        activity.isHidden = !buffering
        if buffering { activity.startAnimating() } else { activity.stopAnimating() }
        if stateLabel.text != message { stateLabel.text = message }
        stateLabel.isHidden = message == nil
        stateLabel.textColor = error == nil
            ? UIColor(red: 248/255, green: 250/255, blue: 252/255, alpha: 245/255)
            : UIColor(red: 254/255, green: 226/255, blue: 226/255, alpha: 250/255)
        settingsPanel.isHidden = interaction.panel != .settings
        settings.isSelected = interaction.panel == .settings
        infoPanel.isHidden = interaction.panel != .info
        infoButton.isSelected = interaction.panel == .info
        updateControls()
    }

    private var keepsControlsVisible: Bool {
        model.mediaState.paused || activity.isAnimating || model.mediaState.occurrenceID == nil ||
            scrubbing || panInteraction != nil ||
            hasOpenOverlayPanel || !openMenus.isEmpty || presentedViewController != nil ||
            model.playerErrorMessage != nil ||
            UIAccessibility.isVoiceOverRunning
    }

    func showControls() {
        interaction.controls = .visible
        cancelAutoHide()
        updateControls()
        dispatch(.controlsAutoHideScheduled)
    }

    private func updateControls() {
        centerPlayButton.isHidden = isInteractionLocked || !model.hasVideoOutput || !model.mediaState.paused ||
            !centralStatus.isHidden || hasOpenOverlayPanel || !openMenus.isEmpty || presentedViewController != nil ||
            interaction.seek != .idle || holdToken != nil
        let visible = !isInteractionLocked && interaction.controls == .visible
        skipChapter.isHidden = isShortVideo || model.skipSegment == nil || hasOpenOverlayPanel
        let controlsAlpha: CGFloat = visible ? 1 : 0
        if lastControlsVisible != visible {
            UIView.animate(withDuration: 0.22) {
                for overlay in [self.top, self.bottom, self.skipChapter, self.topGradientView, self.bottomGradientView, self.rotateButton] {
                    overlay.alpha = controlsAlpha
                }
                if !self.isInteractionLocked { self.lockButton.alpha = controlsAlpha }
            }
        } else if !isInteractionLocked, lockButton.alpha != controlsAlpha {
            lockButton.alpha = controlsAlpha
        }
        for overlay in [top, bottom, skipChapter, topGradientView, bottomGradientView, rotateButton] {
            overlay.isUserInteractionEnabled = visible
            overlay.accessibilityElementsHidden = !visible
        }
        if !isInteractionLocked {
            lockButton.isUserInteractionEnabled = visible
            lockButton.accessibilityElementsHidden = !visible
        }
        if lastControlsVisible != visible {
            lastControlsVisible = visible
            setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
        if isInteractionLocked || keepsControlsVisible || !visible || !isPageVisible { cancelAutoHide() }
    }

    private func cancelAutoHide() { cancelObservationTask(key: "hideControls") }

    private func controlsAutoHideScheduled() {
        guard !isInteractionLocked, !keepsControlsVisible, isPageVisible,
              !hasActiveObservationTask(key: "hideControls") else { return }
        runObservationTask(key: "hideControls") { [weak self] in
            do { try await ContinuousClock().sleep(for: .milliseconds(2200)) } catch { return }
            guard let self, self.isPageVisible, !self.keepsControlsVisible else { return }
            self.dispatch(.hideControls)
        }
    }

    @objc func toggleControls() {
        dispatch(.tapVideo(region: .center, tap: .single))
    }

    private func applyOptionMenu(_ button: FilmPlayerMenuButton, title: String, command: String, parameter: String) {
        button.menuTitle = title
        button.setPageMenu(options: { [weak self, weak button] in
            PagePopupMenu.PresentationOptions(
                preferredAnchorEdge: .above,
                themeOverride: Self.playerMenuTheme,
                onWillOpen: { [weak self, weak button] in
                    guard let self, let button else { return }
                    self.dispatch(.menuWillOpen(button === self.pan ? .pan : button === self.quality ? .quality : button === self.shortVideoRateButton ? .rate : .volume))
                    button.isSelected = true
                    button.setNeedsUpdateConfiguration()
                    self.showControls()
                },
                onDidClose: { [weak self, weak button] in
                    guard let self, let button else { return }
                    self.dispatch(.menuDidClose(button === self.pan ? .pan : button === self.quality ? .quality : button === self.shortVideoRateButton ? .rate : .volume))
                    button.isSelected = false
                    button.setNeedsUpdateConfiguration()
                    self.showControls()
                }
            )
        }) { [weak model, weak button] in
            let current = button?.selectedValue
            return PageMenu(title: title, items: (button?.optionValues ?? []).map { value, label in
                PageMenuItem(title: label, id: value, isSelected: current == value) {
                    if command == "rate", let rate = Double(value) { model?.setRate(rate) }
                    else { model?.command(command, parameters: [parameter: .string(value)]) }
                }
            })
        }
    }

    private func applyOptionPanel<Value>(_ values: [Value], buttons: inout [UIButton], rows: [UIStackView],
                                        columns: Int, title: (Value) -> String, id: (Value) -> String,
                                        selected: (Value) -> Bool, action: @escaping (Value) -> Void) {
        if buttons.count != values.count {
            for button in buttons {
                for row in rows { row.removeArrangedSubview(button) }
                button.removeFromSuperview()
            }
            buttons = values.enumerated().map { index, value in
                let button = settingsGridButton(title: title(value), id: id(value)) { action(value) }
                rows[index / columns].addArrangedSubview(button)
                return button
            }
        }
        for (button, value) in zip(buttons, values) { setGridSelection(button, selected: selected(value)) }
    }

    private func updateSettingsGrids(state: FilmMediaState) {
        rateGridValues = model.availableRates.filter { $0 <= 2 }
        applyOptionPanel(rateGridValues, buttons: &rateGridButtons, rows: rateRows, columns: 3,
                         title: rateTitle, id: { "rate-\($0)" }, selected: { abs(state.rate - $0) < 0.001 }) { [weak self] value in
            self?.model.setRate(value); self?.showControls()
        }
        applyOptionPanel(FilmVideoScale.allCases, buttons: &scaleGridButtons, rows: [scaleGrid], columns: 3,
                         title: { $0.title }, id: { "scale-\($0.rawValue)" }, selected: { scaleMode == $0 }) { [weak self] mode in
            guard let self else { return }
            self.scaleMode = mode; self.model.setVideoScale(mode); self.showControls()
        }
    }

    private func settingsGridButton(title: String, id: String, action: @escaping () -> Void) -> UIButton {
        let button = FilmPlayerButton(type: .system)
        button.accessibilityIdentifier = "film.player.\(id)"
        button.accessibilityLabel = title
        var configuration = UIButton.Configuration.plain()
        configuration.title = title
        configuration.cornerStyle = .fixed
        configuration.background.cornerRadius = 16
        configuration.background.strokeWidth = 1
        configuration.contentInsets = .init(top: 0, leading: 4, bottom: 0, trailing: 4)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var next = attributes
            next.font = .systemFont(ofSize: 12, weight: .regular)
            return next
        }
        button.configuration = configuration
        button.configurationUpdateHandler = { button in
            guard var configuration = button.configuration else { return }
            let selected = button.isSelected
            let highlighted = button.isHighlighted
            let green = UIColor(red: 34/255, green: 197/255, blue: 94/255, alpha: 1)
            configuration.background.backgroundColor = selected
                ? green.withAlphaComponent(0.30)
                : UIColor.white.withAlphaComponent(highlighted ? 0.24 : 0.06)
            configuration.background.strokeColor = selected
                ? green.withAlphaComponent(0.80)
                : UIColor.white.withAlphaComponent(highlighted ? 0.28 : 0.10)
            configuration.baseForegroundColor = selected
                ? UIColor(red: 134/255, green: 239/255, blue: 172/255, alpha: 1)
                : UIColor.white.withAlphaComponent(0.92)
            button.configuration = configuration
        }
        button.updateConfiguration()
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    private func setGridSelection(_ button: UIButton, selected: Bool) {
        guard button.isSelected != selected else { return }
        button.isSelected = selected
        button.setNeedsUpdateConfiguration()
    }

    private func rateTitle(for value: Double) -> String {
        switch value {
        case 0.5: "0.5x"
        case 0.75: "0.75x"
        case 1: "1.0x"
        case 1.25: "1.25x"
        case 1.5: "1.5x"
        case 2: "2.0x"
        default: "\(value)x"
        }
    }

    public override func present(_ viewControllerToPresent: UIViewController, animated flag: Bool, completion: (() -> Void)? = nil) {
        cancelVideoGestures()
        cancelAutoHide()
        interaction.controls = .visible
        super.present(viewControllerToPresent, animated: flag, completion: completion)
        updateControls()
    }

    private func dismissPlayer() {
        guard !dismissing else { return }
        resetScreenLock()
        cancelVideoGestures()
        restoreBrightness()
        dismissing = true; cancelAutoHide()
        Task { [weak self] in
            guard let self else { return }
            await model.exitPlayer(allowSystemOwner: true)
            let presenter = presentingViewController
            let orientation = returnOrientation
            let finish: () -> Void = { [weak self, weak presenter] in
                if let presenter, let orientation {
                    presenter.setNeedsUpdateOfSupportedInterfaceOrientations()
                    let mask: UIInterfaceOrientationMask?
                    switch orientation {
                    case .portrait: mask = .portrait
                    case .portraitUpsideDown: mask = .portraitUpsideDown
                    case .landscapeLeft: mask = .landscapeLeft
                    case .landscapeRight: mask = .landscapeRight
                    default: mask = nil
                    }
                    if let mask {
                        presenter.viewIfLoaded?.window?.windowScene?.requestGeometryUpdate(.iOS(
                            interfaceOrientations: mask
                        ))
                    }
                }
                self?.notifyDismiss()
            }
            dismissSelf(animated: false, completion: finish)
        }
    }

    public override func pageDidBecomeInactive() {
        cancelVideoGestures()
        restoreBrightness()
        cancelAutoHide()
        guard !dismissing else { return }
        let model = self.model
        let dismissCallback: (() -> Void)?
        if didNotifyDismiss {
            dismissCallback = nil
        } else {
            didNotifyDismiss = true
            dismissCallback = onDismiss
            onDismiss = nil
        }
        Task {
            await model.exitPlayer(allowSystemOwner: true)
            dismissCallback?()
        }
    }

    private func notifyDismiss() {
        guard !didNotifyDismiss else { return }
        didNotifyDismiss = true
        onDismiss?()
    }

    private func row(_ children: [UIView], equal: Bool = false) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: children)
        stack.axis = .horizontal; stack.alignment = .center; stack.spacing = 8
        if equal { stack.distribution = .fillEqually }
        return stack
    }

    private func settingRow(_ title: String, _ control: UIView) -> UIStackView {
        let label = UILabel()
        label.text = title; label.textColor = .lightGray; label.font = .systemFont(ofSize: 14, weight: .regular)
        label.widthAnchor.constraint(equalToConstant: 44).isActive = true
        let stack = row([label, control])
        stack.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return stack
    }

    private func setTitle(_ title: String, on button: UIButton) {
        if button.configuration?.title != title {
            button.configuration?.title = title
        }
    }

    private func setImage(_ image: UIImage?, on button: UIButton) {
        if button.configuration?.image !== image {
            button.configuration?.image = image
        }
    }

    private func selectMenu(_ button: FilmPlayerMenuButton, value: String?) {
        button.selectedValue = value
    }

    private func configure(_ button: UIButton, title: String, id: String, symbol: PageIcon.SystemSymbol? = nil, image: UIImage? = nil, action: @escaping () -> Void) {
        let isIconOnly = symbol != nil || image != nil
        button.tintColor = .white
        var configuration = UIButton.Configuration.plain()
        configuration.cornerStyle = .capsule
        configuration.baseForegroundColor = .white
        configuration.contentInsets = .init(top: 0, leading: isIconOnly ? 5 : 10, bottom: 0, trailing: isIconOnly ? 5 : 10)
        configuration.background.backgroundInsets = .init(top: isIconOnly ? 4 : 5, leading: isIconOnly ? 4 : 0, bottom: isIconOnly ? 4 : 5, trailing: isIconOnly ? 4 : 0)
        configuration.background.strokeWidth = 1
        configuration.titleLineBreakMode = .byTruncatingTail
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0
            attributes.font = .systemFont(ofSize: 12, weight: .regular)
            return attributes
        }
        if let image {
            configuration.image = image
            let width = button.widthAnchor.constraint(equalToConstant: 44)
            width.priority = UILayoutPriority(999)
            width.isActive = true
        } else if let symbol {
            configuration.image = PageIcon.system(symbol, pointSize: Self.wideSymbols.contains(symbol) ? 13 : 14)
            configuration.preferredSymbolConfigurationForImage = Self.wideSymbols.contains(symbol)
                ? Self.wideSymbolConfiguration
                : Self.standardSymbolConfiguration
            let width = button.widthAnchor.constraint(equalToConstant: 44)
            width.priority = UILayoutPriority(999)
            width.isActive = true
        } else { configuration.title = title }
        button.configuration = configuration
        button.configurationUpdateHandler = { button in
            var configuration = button.configuration!
            let selected = button.isSelected
            let emphasized = button.isHighlighted || selected
            configuration.baseForegroundColor = selected
                ? UIColor(red: 134/255, green: 239/255, blue: 172/255, alpha: 1)
                : UIColor.white.withAlphaComponent(button.isEnabled ? 0.92 : 0.38)
            configuration.background.backgroundColor = selected
                ? UIColor(red: 34/255, green: 197/255, blue: 94/255, alpha: 0.30)
                : UIColor.white.withAlphaComponent(emphasized ? 0.24 : 0.06)
            configuration.background.strokeColor = selected
                ? UIColor(red: 34/255, green: 197/255, blue: 94/255, alpha: 0.80)
                : UIColor.white.withAlphaComponent(emphasized ? 0.28 : (isIconOnly ? 0.08 : 0.12))
            if configuration.background.strokeWidth == 0 {
                configuration.background.backgroundColor = .clear
            }
            button.configuration = configuration
        }
        button.accessibilityIdentifier = "film.player.\(id)"; button.accessibilityLabel = title
        let height = button.heightAnchor.constraint(equalToConstant: 44)
        let width = button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44)
        height.priority = .defaultHigh; width.priority = .defaultHigh
        NSLayoutConstraint.activate([height, width])
        button.addAction(UIAction { [weak self] _ in
            action(); self?.showControls()
        }, for: .touchUpInside)
    }
}

/// Keep the 44-point hit bounds independent of an SF Symbol's optical alignment.
@MainActor
private class FilmPlayerButton: UIButton {
    override var alignmentRectInsets: UIEdgeInsets { .zero }
}

@MainActor
private final class FilmProgressSlider: UIControl {
    private let track = UIView(), buffer = UIView(), fill = UIView(), thumb = UIView()
    private var start: CGPoint?
    private var dragging = false
    var onBegin: (() -> Void)?
    var onMove: ((Double, CGPoint) -> Void)?
    var onFinish: (((value: Double, point: CGPoint, dragging: Bool)?) -> Void)?
    var onStep: ((Bool) -> Void)?
    var duration: Double = 0 { didSet { if duration != oldValue { setNeedsLayout() } } }
    var value: Double = 0 { didSet { if value != oldValue { setNeedsLayout() } } }
    var buffered: Double = 0 { didSet { if buffered != oldValue { setNeedsLayout() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        for part in [track, buffer, fill, thumb] {
            part.isUserInteractionEnabled = false
            part.layer.cornerRadius = part === thumb ? 6 : 2
            addSubview(part)
        }
        track.backgroundColor = UIColor.white.withAlphaComponent(0.25)
        buffer.backgroundColor = UIColor.white.withAlphaComponent(0.60)
        fill.backgroundColor = UIColor(red: 1, green: 0, blue: 0.2, alpha: 1)
        thumb.backgroundColor = fill.backgroundColor
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        let played = duration > 0 ? CGFloat(min(1, max(0, value / duration))) : 0
        let cached = duration > 0 ? CGFloat(min(1, max(0, buffered / duration))) : 0
        track.frame = CGRect(x: 0, y: bounds.midY - 2, width: width, height: 4)
        buffer.frame = CGRect(x: 0, y: bounds.midY - 2, width: width * cached, height: 4)
        fill.frame = CGRect(x: 0, y: bounds.midY - 2, width: width * played, height: 4)
        thumb.frame = CGRect(x: max(0, width - 12) * played, y: bounds.midY - 6, width: 12, height: 12)
    }

    override func accessibilityIncrement() { onStep?(true) }
    override func accessibilityDecrement() { onStep?(false) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isEnabled, let touch = touches.first else { return }
        start = touch.location(in: self)
        dragging = false
        onBegin?()
    }

    private func move(_ point: CGPoint) {
        guard let start else { return }
        value = Double(min(1, max(0, (point.x - 6) / max(1, bounds.width - 12)))) * duration
        if hypot(point.x - start.x, point.y - start.y) >= 4 { dragging = true }
        if dragging { onMove?(value, point) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first { move(touch.location(in: self)) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard start != nil, let touch = touches.first else { return }
        let location = touch.location(in: self)
        move(location)
        let wasDragging = dragging
        start = nil
        dragging = false
        onFinish?((value: value, point: location, dragging: wasDragging))
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        start = nil
        dragging = false
        onFinish?(nil)
    }
}

private final class FilmSeekPreviewCardView: UIView {
    private let hint = UILabel(), clock = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true; isUserInteractionEnabled = false
        layer.cornerRadius = 16; backgroundColor = UIColor.black.withAlphaComponent(0.72)
        hint.font = .systemFont(ofSize: 14)
        clock.font = .monospacedDigitSystemFont(ofSize: 18, weight: .regular)
        for label in [hint, clock] { label.textColor = .white; label.textAlignment = .center }
        let stack = UIStackView(arrangedSubviews: [hint, clock])
        stack.axis = .vertical; stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 216), heightAnchor.constraint(equalToConstant: 88),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(time: String, cancelling: Bool) {
        isHidden = false
        hint.text = cancelling ? "松手取消" : "松手跳转"
        clock.text = time
    }
}

private final class FilmHoldSpeedBadgeView: UIView {
    private let arrows = [CAShapeLayer(), CAShapeLayer()]
    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true; isUserInteractionEnabled = false
        backgroundColor = UIColor.black.withAlphaComponent(0.62); layer.cornerRadius = 17
        let label = UILabel(frame: CGRect(x: 42, y: 0, width: 50, height: 34))
        label.textColor = .white; label.font = .systemFont(ofSize: 14); label.text = "倍速中"
        addSubview(label)
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 98), heightAnchor.constraint(equalToConstant: 34)])
        let path = UIBezierPath()
        path.move(to: CGPoint(x: 0, y: 0)); path.addLine(to: CGPoint(x: 8, y: 5))
        path.addLine(to: CGPoint(x: 0, y: 10)); path.close()
        for (index, arrow) in arrows.enumerated() {
            arrow.frame = CGRect(x: CGFloat(14 + index * 11), y: 12, width: 8, height: 10)
            arrow.path = path.cgPath; arrow.fillColor = UIColor.white.cgColor
            arrow.strokeColor = UIColor.white.cgColor; arrow.lineJoin = .round; arrow.lineWidth = 2
            layer.addSublayer(arrow)
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    func setActive(_ active: Bool) {
        guard active == isHidden else { return }
        isHidden = !active
        for (index, arrow) in arrows.enumerated() {
            guard active else { arrow.removeAnimation(forKey: "wave"); continue }
            let wave = CAKeyframeAnimation(keyPath: "opacity")
            wave.values = [0.35, 1, 0.35]; wave.duration = 0.76; wave.repeatCount = .infinity
            wave.beginTime = CACurrentMediaTime() + Double(index) * 0.16
            arrow.add(wave, forKey: "wave")
        }
    }
}

private final class FilmBufferRingView: UIView {
    var isAnimating: Bool { layer.animation(forKey: "spin") != nil }
    override init(frame: CGRect) {
        super.init(frame: frame)
        let height = heightAnchor.constraint(equalToConstant: 62)
        height.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 62), height])
        let gradient = CAGradientLayer()
        gradient.type = .conic
        gradient.frame = CGRect(x: 0, y: 0, width: 62, height: 62)
        gradient.startPoint = CGPoint(x: 0.5, y: 0.5); gradient.endPoint = CGPoint(x: 0.5, y: 0)
        gradient.colors = [UIColor(white: 1, alpha: 0).cgColor, UIColor(white: 1.0, alpha: 0xB3/255.0).cgColor]
        let mask = CAShapeLayer()
        mask.frame = gradient.bounds
        mask.path = UIBezierPath(ovalIn: gradient.bounds.insetBy(dx: 1.5, dy: 1.5)).cgPath
        mask.fillColor = nil; mask.strokeColor = UIColor.white.cgColor; mask.lineWidth = 3
        gradient.mask = mask
        layer.addSublayer(gradient)
    }
    required init?(coder: NSCoder) { fatalError() }
    func startAnimating() {
        guard !isAnimating else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.toValue = 2 * Double.pi; spin.duration = 0.9; spin.repeatCount = .infinity
        layer.add(spin, forKey: "spin")
    }
    func stopAnimating() { layer.removeAnimation(forKey: "spin") }
}

/// Draw directly: ordinary text controls are exported by debug view inspection.
private final class FilmVideoAddressView: UIView {
    var address: String? {
        didSet {
            guard address != oldValue else { return }
            invalidateIntrinsicContentSize()
            setNeedsDisplay()
        }
    }
    private var measuredWidth: CGFloat = 0
    private var text: NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byCharWrapping
        return NSAttributedString(string: address ?? "—", attributes: [
            .font: UIFont.systemFont(ofSize: 14), .foregroundColor: UIColor.white, .paragraphStyle: style,
        ])
    }
    override var intrinsicContentSize: CGSize {
        let size = CGSize(width: max(1, measuredWidth), height: .greatestFiniteMagnitude)
        let height = text.boundingRect(with: size, options: .usesLineFragmentOrigin, context: nil).height
        return CGSize(width: UIView.noIntrinsicMetric, height: ceil(height))
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        if measuredWidth != bounds.width {
            measuredWidth = bounds.width
            invalidateIntrinsicContentSize()
            setNeedsDisplay()
        }
    }
    override func draw(_ rect: CGRect) {
        text.draw(with: bounds, options: .usesLineFragmentOrigin, context: nil)
    }
}

/// Custom popup menu trigger button tracking selection metadata for video overlay controls.
@MainActor
private final class FilmPlayerMenuButton: FilmPlayerButton {
    var menuTitle: String = ""
    var optionValues: [(String, String)] = []
    var selectedValue: String?
}
#endif
