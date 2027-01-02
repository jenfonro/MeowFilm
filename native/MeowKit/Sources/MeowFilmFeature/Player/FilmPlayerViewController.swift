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
    enum PanelState: Equatable { case none, settings, rate }
    enum SeekState: Equatable { case idle, seeking(target: Double, cancelling: Bool) }
    enum HoldState: Equatable { case idle, active(rate: Double) }
    enum ScreenLockState: Equatable { case unlocked, locked(mask: UIInterfaceOrientationMask) }
    enum MenuID: Hashable { case pan, quality, rate }
    enum OrientationPreference { case portrait, landscape }
    struct FilmPlayerInteractionState {
        var controls: ControlsState = .visible
        var panel: PanelState = .none
        var showsInfo = false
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
        case episodeStep(forward: Bool), cancelGesture
        case openPanel(PanelState), closePanel, setInfo(Bool), lockToggle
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
            case .toggleControls: interaction.controls = isShortVideo ? .visible : (interaction.controls == .visible ? .hidden : .visible)
            case .playPause: dispatch(.playPause)
            case .seek: if region != .center { dispatch(.seekByStep(forward: region == .right)) }
            }
            if interaction.controls == .visible { controlsAutoHideScheduled() } else { cancelAutoHide() }
        case .playPause: model.pauseOrResume(); showControls()
        case .seekByStep(let forward): model.seekByStep(forward: forward); showControls()
        case .volumeChanged(let value):
            model.setVolume(value, persist: false)
            showAdjustmentHUD(value, volume: true)
            return
        case .brightnessChanged(let value):
            guard let screen = view.window?.screen else { break }
            if brightnessScreen !== screen { restoreBrightness(); brightnessScreen = screen; originalBrightness = screen.brightness }
            if panStartBrightness == nil { panStartBrightness = screen.brightness }
            screen.brightness = CGFloat(value)
            showAdjustmentHUD(value, volume: false)
            return
        case .episodeStep(let next):
            if (next ? model.snapshot?.player.canNext : model.snapshot?.player.canPrevious) == true { model.send(next ? "next" : "previous") }
            else { enqueueNotice(title: next ? "已是最后一集" : "已是第一集") }
        case .cancelGesture:
            finishAdjustmentGesture()
            clearHold()
            if let panStartBrightness { brightnessScreen?.brightness = panStartBrightness }
            panStartBrightness = nil
            model.cancelTemporaryRate()
            panInteraction = nil; sliderIdentity = nil; scrubbing = false
            interaction.seek = .idle
            clearSeekPreview()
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
            interaction.controls = isShortVideo ? .visible : .hidden
        case .endHold:
            let token = holdToken
            clearHold()
            if let token { model.endTemporaryRate(token) }
            interaction.controls = .visible
        case .openPanel(let panel):
            if panel == .settings { PagePopupMenu.dismissActive(animated: false) }
            interaction.panel = panel
        case .closePanel: interaction.panel = .none
        case .setInfo(let visible): interaction.showsInfo = visible
        case .lockToggle:
            if case .unlocked = interaction.screenLock {
                interaction.screenLock = .locked(mask: currentOrientationMask())
                interaction.controls = .hidden; interaction.panel = .none; interaction.showsInfo = false
                PagePopupMenu.dismissActive(animated: false); interaction.openMenus.removeAll()
                updateLockButton(); scheduleLockButtonFade()
            } else { interaction.screenLock = .unlocked; interaction.controls = .visible; lockFadeTask?.cancel(); lockFadeTask = nil; updateLockButton() }
            requestOrientationUpdate()
        case .menuWillOpen(let id): interaction.openMenus.insert(id)
        case .menuDidClose(let id): interaction.openMenus.remove(id)
        case .controlsAutoHideScheduled: controlsAutoHideScheduled()
        case .hideControls: interaction.controls = isShortVideo ? .visible : .hidden
        case .orientationChanged: requestOrientationUpdate()
        case .setShortVideo(let enabled):
            PagePopupMenu.dismissActive(animated: false)
            interaction.panel = .none
            interaction.shortVideo = enabled
            if enabled { interaction.controls = .visible }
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
        if interaction.panel == .settings { return drawerDanmaku.isHidden ? "settings" : "danmaku" }
        if interaction.showsInfo { return "info" }
        if rateButton.isSelected || shortVideoRateButton.isSelected { return "rate" }
        if pan.isSelected { return "pan" }
        if quality.isSelected { return "quality" }
        return "none"
    }
    public var debugInfoPanelState: DebugJSONValue {
        guard isViewLoaded, interaction.showsInfo else { return .object(["visible": .bool(false)]) }
        let url = model.mediaState.displayURL
        return .object(["visible": .bool(true), "urlPresent": .bool(url != nil),
            "urlIsLoopback": .bool(url?.host == "127.0.0.1"), "transportIsLoopback": .bool(model.mediaState.activeURL?.host == "127.0.0.1"),
            "urlScheme": .optional(url?.scheme), "urlHost": .optional(url?.host), "urlLength": .int(url?.absoluteString.count ?? 0),
            "urlTruncated": .bool(videoAddress.isTruncated), "urlExpanded": .bool(videoAddress.isExpanded),
            "urlToggleVisible": .bool(videoAddress.isTruncated), "urlToggleLabel": .optional(videoAddress.toggleLabel),
            "urlRenderedLines": .int(videoAddress.renderedLineCount), "urlTotalLines": .int(videoAddress.totalLineCount)])
    }
    public func debugShowVolumeHUD(_ value: Double) { dispatch(.volumeChanged(value: value)) }
    public var debugHeaderState: DebugJSONValue {
        .object(["title": .string(titleLabel.text ?? ""), "subtitle": .optional(sourceLabel.text), "subtitleHidden": .bool(sourceLabel.isHidden)])
    }
    public func debugToggleInfoURL(_ expanded: Bool?) throws {
        guard videoAddress.isTruncated else { throw DebugAPIError.invalidState("Video address is not truncated") }
        videoAddress.setExpanded(expanded)
    }
    public func debugCopyInfoURL() -> DebugJSONValue {
        let copied = videoAddress.copyAddress()
        let url = model.mediaState.displayURL
        let clipboard = UIPasteboard.general.string
        return .object([
            "copied": .bool(copied),
            "clipboardMatchesDisplayedUrl": .bool(copied && clipboard == url?.absoluteString),
            "clipboardIsLoopback": .bool(clipboard.flatMap { URL(string: $0) }?.host == "127.0.0.1"),
        ])
    }

    public var debugSeekPreview: DebugJSONValue {
        guard case .seeking(let target, let cancelling) = interaction.seek else { return .null }
        return .object(["target": .number(target), "duration": .number(model.mediaState.duration), "cancelling": .bool(cancelling)])
    }
    private func clearHold() {
        holdToken = nil
        holdLocked = false
        holdBadge.isHidden = true
        holdLockHint.isHidden = true
        interaction.hold = .idle
    }

    private func syncModelState() {
        if holdToken != nil && !model.hasTemporaryRate { clearHold() }
        if lastControlIdentity != model.controlIdentity {
            lastControlIdentity = model.controlIdentity
            if !isShortVideo || shortVideoDrag == nil { cancelVideoGestures() }
        }
        let effectiveShort = model.requestedShortVideoMode || model.snapshot?.player.shortVideo == true
        if effectiveShort != interaction.shortVideo {
            interaction.shortVideo = effectiveShort
            if effectiveShort { interaction.controls = .visible }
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
        if panel == "info" {
            dispatch(.setInfo(open ?? !interaction.showsInfo))
            showControls()
            return true
        }
        if open == false || panel == "none" || (open == nil && debugActivePanel == panel) {
            if panel == "none" { dispatch(.setInfo(false)) }
            PagePopupMenu.dismissActive(animated: false)
            dispatch(.closePanel); showControls(); return true
        }
        switch panel {
        case "settings", "danmaku":
            dispatch(.openPanel(.settings))
            showDanmakuPage(panel == "danmaku")
            showControls()
            return true
        case "pan", "quality", "rate":
            let button = panel == "pan" ? pan : panel == "quality" ? quality : (isShortVideo ? shortVideoRateButton : rateButton)
            guard button.isEnabled, !button.isHidden, !button.optionValues.isEmpty,
                  panel == "rate" || !isShortVideo else { return false }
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
    let edgeDismissTransition = HorizontalEdgeDismissTransition()
    let shortVideoPager = FilmShortVideoPagerView()
    let top = UIStackView(), bottom = UIStackView()
    private let topGradientView = UIView(), bottomGradientView = UIView()
    private var topLeading: NSLayoutConstraint!, topTrailing: NSLayoutConstraint!, topTop: NSLayoutConstraint!, topHeight: NSLayoutConstraint!, bottomLeading: NSLayoutConstraint!, bottomTrailing: NSLayoutConstraint!, bottomBottom: NSLayoutConstraint!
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
    let centerPlayButton = UIButton(type: .system)
    let holdBadge = FilmHoldSpeedCapsuleView()
    let holdLockHint = FilmHoldLockHintCapsuleView()
    private let switchFeedbackCapsule = FilmSwitchFeedbackCapsuleView()
    private let bottomCapsules = FilmBottomCapsuleStackView()
    private let adjustmentHUD = FilmAdjustmentHUDCapsuleView()
    private var adjustmentHUDDismissTask: Task<Void, Never>?
    var holdAnchorX: CGFloat = 0
    private let seekPreview = FilmSeekPreviewCardView()
    var panStartBrightness: CGFloat?
    var hasExitedCancelZone = false
    private let backButton = FilmPlayerButton(type: .system)
    private let exitShortVideoButton = FilmPlayerButton(type: .system)
    private let shortVideoRateButton = FilmPlayerMenuButton(type: .system)
    private let shortVideoAuxiliaryRow = UIStackView()
    private let shortVideoTimeLabel = UILabel()
    private var displayedShortMode: Bool?
    var isShortVideo: Bool { interaction.shortVideo }
    private var requiredGroupWidth: CGFloat = 0
    private var measuredButtonTitles: [String?] = []
    private let centralStatus = UIStackView()
    private let play = FilmPlayerButton(type: .system), previous = FilmPlayerButton(type: .system), nextButton = FilmPlayerButton(type: .system)
    private let seek = PlaybackScrubSlider()
    private let position = UILabel(), duration = UILabel()
    private let pip = FilmPlayerButton(type: .system), settings = FilmPlayerButton(type: .system)
    private let skipChapter = FilmPlayerButton(type: .system)
    private let pan = FilmPlayerMenuButton(type: .system), quality = FilmPlayerMenuButton(type: .system)
    private let change = FilmPlayerButton(type: .system)
    let block = FilmPlayerButton(type: .system)
    let settingsDrawerContainer = UIView()
    let settingsDrawerGradient = CAGradientLayer()
    var settingsDrawerOpen = false
    let settingsPanel = UIScrollView()
    let danmakuHeader = UIView()
    let scaleGrid = UIStackView()
    let scaleRowTop = UIStackView(), scaleRowBottom = UIStackView()
    let drawerContentStack = UIStackView()
    var scaleGridButtons: [UIButton] = []
    let danmaku = FilmDanmakuOverlayView()
    let danmakuButton = SlashedToggleButton(frame: .zero)
    let infoSwitch = CompactSettingsSwitch()
    let defaultRateButton = UIButton(type: .system)
    let videoTrackButton = UIButton(type: .system)
    let audioTrackButton = UIButton(type: .system)
    let engineButton = UIButton(type: .system)
    let drawerMain = UIStackView(), drawerDanmaku = UIStackView()
    var updateDrawerValues: [() -> Void] = []
    private let rateButton = FilmPlayerMenuButton(type: .system)
    var holdOrigin = CGPoint.zero
    var holdLocked = false
    var holdSelection = 2.0
    var holdOriginRate = 2.0
    let infoPanel = UIView()
    var landscapeStandalonePanels: [NSLayoutConstraint] = []
    var landscapeHorizontalPanels: [NSLayoutConstraint] = []
    var portraitStandalonePanels: [NSLayoutConstraint] = []
    var portraitVerticalPanels: [NSLayoutConstraint] = []
    let infoRows = UIStackView()
    var statValues: [UILabel] = []
    let videoAddress = FilmVideoAddressView()
    private var videoView: UIView?
    private var videoSession: UUID?
    var scrubbing = false
    var scaleMode: FilmVideoScale { model.playerPreferences.videoScale }
    var openMenus: Set<MenuID> {
        get { interaction.openMenus }
        set { interaction.openMenus = newValue }
    }
    var singleTap: UITapGestureRecognizer!, doubleTap: UITapGestureRecognizer!
    var videoPan: UIPanGestureRecognizer!, hold: UILongPressGestureRecognizer!
    var videoPinch: UIPinchGestureRecognizer!
    var shortVideoDrag: Bool?
    private var debugShortVideoDragDirection: Int?
    private var pendingShortVideoAutoAdvance = false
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
    private static let centerPlayIcon = PageIcon.image(.play, size: 26)
    private static let centerPauseIcon = PageIcon.image(.pause, size: 26)
    private static let standardSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 14, weight: .regular, scale: .medium)
    private static let wideSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .regular, scale: .medium)
    private static let wideSymbols: Set<PageIcon.SystemSymbol> = [.infoCircle, .speakerWave2Fill, .speakerSlashFill]
    /// Player-scoped dark menu theme seeded from the shared accent so
    /// `PagePopupMenu` never falls back to a light page palette over black video.
    private static let playerMenuTheme = PageTheme.neutralBlackDark
    private static let bottomContentInset: CGFloat = 10

    public init(model: FilmPlaybackModel, themeProvider: any PageThemeProviding) {
        self.model = model
        interaction.shortVideo = model.requestedShortVideoMode || model.snapshot?.player.shortVideo == true
        interaction.orientationPreference = interaction.shortVideo ? .portrait : .landscape
        super.init(themeProvider: themeProvider)
        modalPresentationStyle = .custom
        transitioningDelegate = edgeDismissTransition
        modalPresentationCapturesStatusBarAppearance = true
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
    public override var prefersStatusBarHidden: Bool { !isShortVideo }
    public override var prefersHomeIndicatorAutoHidden: Bool { top.alpha == 0 }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    public override func pageDidBecomeVisible() {
        model.onStageShortVideoWarmView = { [weak self] view, direction in
            guard let self, isShortVideo else { return }
            shortVideoPager.mount(view, direction: direction)
        }
        model.onShortVideoTransitionReset = { [weak self] onlyIfHoldingTarget in
            guard let self else { return }
            if !onlyIfHoldingTarget || self.shortVideoPager.isHoldingTarget {
                self.shortVideoPager.resetToIdle()
            }
        }
        model.media.onShortVideoFirstFrameCommitted = { [weak self] in self?.shortVideoPager.completeTargetCommit() }
        model.onShortVideoAutoAdvanceRequested = { [weak self] in
            guard let self, isShortVideo, !dismissing, isApplicationActive,
                  isPageVisible || edgeDismissTransition.isTransitioning else { return false }
            if panInteraction != nil || shortVideoPager.isSettling || edgeDismissTransition.isTransitioning {
                pendingShortVideoAutoAdvance = true
            }
            else { settleShortVideo(forward: true) }
            return true
        }
        model.media.setShortVideoAspectFit(isShortVideo)
        model.setPresentationVisible(true, owner: presentationOwner)
        if model.executionStage == nil { _ = model.open() }
        interaction.controls = .visible
        render()
    }

    public override func pageDidBecomeHidden() {
        danmaku.update(model, visible: false)
        guard !edgeDismissTransition.isTransitioning else { return }
        endPlayerVisibility()
    }

    public override func pageApplicationWillResignActive() {
        danmaku.update(model, visible: false)
        model.cancelTemporaryRate()
        cancelVideoGestures()
        restoreBrightness()
        cancelAutoHide()
        PagePopupMenu.dismissActive(animated: false)
    }

    public override func pageApplicationDidBecomeActive() {
        danmaku.update(model, visible: isPageRendered && !dismissing)
        if isPageRendered, interaction.controls == .visible { controlsAutoHideScheduled() }
    }

    private func endPlayerVisibility() {
        model.media.setShortVideoAspectFit(false)
        shortVideoPager.resetToIdle()
        pendingShortVideoAutoAdvance = false
        model.onStageShortVideoWarmView = nil
        model.onShortVideoAutoAdvanceRequested = nil
        model.onShortVideoTransitionReset = nil
        model.media.onShortVideoFirstFrameCommitted = nil
        model.setPresentationVisible(false, owner: presentationOwner)
        resetScreenLock()
        cancelVideoGestures()
        restoreBrightness()
        cancelAutoHide()
        interaction.showsInfo = false
        dispatch(.closePanel)
        PagePopupMenu.dismissActive(animated: false)
        openMenus.removeAll()
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        edgeDismissTransition.install(on: self)
        edgeDismissTransition.canBeginEdgeDismissal = { [weak self] in
            guard let self else { return false }
            return !isInteractionLocked && !dismissing && !hasOpenOverlayPanel && openMenus.isEmpty &&
                presentedViewController == nil && shortVideoDrag == nil && panInteraction == nil &&
                !scrubbing && holdToken == nil
        }
        edgeDismissTransition.onEdgeDismissalBegan = { [weak self] in
            self?.edgeReturnPresenter = self?.presentingViewController
            self?.shortVideoPager.resetToIdle()
        }
        edgeDismissTransition.onTransitionEnded = { [weak self] presenting, completed in
            guard let self, !presenting else { return }
            defer { edgeReturnPresenter = nil }
            guard completed else { continuePendingShortVideoAutoAdvance(); return }
            guard !dismissing else { return }
            dismissing = true
            endPlayerVisibility()
            model.beginPlayerExit()
            restoreReturnOrientation(on: edgeReturnPresenter)
            notifyDismiss()
        }
        overrideUserInterfaceStyle = .dark
        view.accessibilityIdentifier = "film.player"
        view.backgroundColor = .black
        video.backgroundColor = .black
        video.accessibilityIdentifier = "film.player.video"
        view.addSubview(shortVideoPager); shortVideoPager.pinEdges(to: view)
        shortVideoPager.install(video)
        shortVideoPager.onTransitionActiveChanged = { [weak self] in
            guard let self else { return }
            if self.shortVideoPager.isTransitionActive {
                self.updateControls()
            } else {
                self.render()
            }
        }
        danmaku.isUserInteractionEnabled = false
        danmaku.clipsToBounds = true
        view.addSubview(danmaku)
        danmaku.pinEdges(to: view)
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
            seekPreview.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        holdBadge.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4).isActive = true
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
        bottomCapsules.axis = .vertical
        bottomCapsules.alignment = .center
        bottomCapsules.spacing = 8
        bottomCapsules.addArrangedSubview(holdLockHint)
        bottomCapsules.addArrangedSubview(switchFeedbackCapsule)
        switchFeedbackCapsule.onCancel = { [weak model] in
            guard let model else { return }
            if model.switchFeedback == .searching { model.cancelActiveSourceSwitch() }
            else { model.undoLastSourceSwitch() }
        }
        bottomCapsules.translatesAutoresizingMaskIntoConstraints = false
        adjustmentHUD.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bottomCapsules)
        view.addSubview(adjustmentHUD)
        NSLayoutConstraint.activate([
            bottomCapsules.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            bottomCapsules.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -20),
            adjustmentHUD.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            adjustmentHUD.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 8),
        ])
        configureSettings()
        configureInfoPanel()
        videoAddress.onCopy = { [weak self] in self?.enqueueNotice(title: "已复制播放地址") }
        let owner = model.preferencesStore.danmaku
        observeDistinct(owner.$preferences.eraseToAnyPublisher(), immediateOnMain: false, whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(owner.$personMask.eraseToAnyPublisher(), immediateOnMain: false, whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(owner.$failure.eraseToAnyPublisher(), whenVisible: true) { [weak self] message in
            self?.syncErrorSource("film.danmaku", message: message)
        }
        configureSideButtons()
        configureGradients()
        configureVideoGestures()
        view.bringSubviewToFront(seekPreview)
        observeDistinct(model.$isBackgroundAudioOnlyActive.eraseToAnyPublisher()) { [weak self] audioOnly in
            guard let self else { return }
            self.danmaku.update(self.model, visible: self.isPageVisible && !self.dismissing && !audioOnly)
        }
        observeDistinct(model.$switchFeedback.eraseToAnyPublisher(), whenVisible: true) { [weak self] state in
            guard let self else { return }
            self.renderSwitchFeedback(state, controlsVisible: self.lastControlsVisible == true)
        }
        observeDistinct(model.$requestedShortVideoMode.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.syncModelState()
        }
        observeDistinct(model.$snapshot.removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSamePresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.syncModelState() }
        observeDistinct(model.$presentation.removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSamePresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$switchingEngine.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$opening.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$presentationStatus.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$errorState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observe(model.mediaStore.didChange.eraseToAnyPublisher(), immediateOnMain: true, whenVisible: true) { [weak self] change in
            guard let self else { return }
            if case .playbackProgress = change,
               lastControlIdentity == model.controlIdentity, holdToken == nil || model.hasTemporaryRate {
                renderPlaybackProgress(state: model.mediaState)
            } else {
                syncModelState()
            }
        }
        render()
    }

    private func configureTop() {
        configure(backButton, title: "返回", id: "close", image: PageIcon.image(.back, size: 24)) { [weak self] in self?.dismissPlayer() }
        configureFramelessButton(backButton)
        titleLabel.font = .systemFont(ofSize: 17, weight: .regular)
        titleLabel.textColor = .white; titleLabel.numberOfLines = 1
        titleLabel.accessibilityIdentifier = "film.player.title"
        sourceLabel.font = .systemFont(ofSize: 12, weight: .regular); sourceLabel.textColor = .lightGray
        sourceLabel.numberOfLines = 1; sourceLabel.accessibilityIdentifier = "film.player.source"
        let titles = UIStackView(arrangedSubviews: [titleLabel, sourceLabel])
        titles.axis = .vertical; titles.spacing = 3
        for child in [backButton, titles] { top.addArrangedSubview(child) }
        configure(exitShortVideoButton, title: "退出短视频", id: "exit-short-video",
                  image: PageIcon.image(.shortVideoExit, size: 22)) { [weak self] in
            guard let self else { return }; self.dispatch(.setShortVideo(enabled: false))
        }
        configureFramelessButton(exitShortVideoButton)
        configure(settings, title: "设置", id: "settings", image: PageIcon.image(.settings, size: 22)) { [weak self] in
            guard let self else { return }
            self.dispatch(.openPanel(.settings))
        }
        configureFramelessButton(settings)
        configure(pip, title: "画中画", id: "pip", image: Self.pictureInPictureIcon) { [weak model] in
            guard let model else { return }
            if model.mediaState.pictureInPicture { model.stopPictureInPicture() }
            else { model.startPictureInPicture() }
        }
        configureFramelessButton(pip)
        top.addArrangedSubview(exitShortVideoButton)
        top.addArrangedSubview(pip)
        top.addArrangedSubview(settings)
        top.spacing = 8
        top.alignment = .center; top.isLayoutMarginsRelativeArrangement = true
        top.directionalLayoutMargins = .init(top: 8, leading: 10, bottom: 8, trailing: 10)
        top.backgroundColor = .clear
        top.accessibilityIdentifier = "film.player.top-controls"
        top.translatesAutoresizingMaskIntoConstraints = false
        topLeading = top.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16)
        topTrailing = top.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16)
        topTop = top.topAnchor.constraint(equalTo: view.topAnchor)
        view.addSubview(top)
        topHeight = top.heightAnchor.constraint(equalToConstant: 50)
        NSLayoutConstraint.activate([topLeading, topTrailing, topTop, topHeight])
    }

    private static let pictureInPictureIcon: UIImage = {
        let symbol = PageIcon.system(.pip)
        // Match the adjacent top-bar icons' canvas and outline without UIButton rescaling the symbol.
        let canvas = CGSize(width: 22, height: 22)
        let width = symbol.size.width, height = symbol.size.height
        return UIGraphicsImageRenderer(size: canvas).image { _ in
            symbol.draw(in: CGRect(x: (canvas.width - width) / 2, y: (canvas.height - height) / 2,
                                   width: width, height: height))
        }.withRenderingMode(.alwaysTemplate)
    }()

    private func configureFramelessButton(_ button: UIButton) {
        button.configuration?.background.backgroundColor = .clear
        button.configuration?.background.strokeWidth = 0
        button.configuration?.contentInsets = .zero
        button.setNeedsUpdateConfiguration()
    }

    private func configureGradients() {
        for gradient in [topGradientView, bottomGradientView] {
            gradient.isUserInteractionEnabled = false
            gradient.translatesAutoresizingMaskIntoConstraints = false
            view.insertSubview(gradient, aboveSubview: danmaku)
        }
        topGradientView.accessibilityIdentifier = "film.player.top-gradient"
        bottomGradientView.accessibilityIdentifier = "film.player.bottom-gradient"
        topGradientLayer.locations = [0, 0.56, 1]
        topGradientLayer.startPoint = CGPoint(x: 0.5, y: 0); topGradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
        bottomGradientLayer.colors = [
            UIColor.clear.cgColor,
            UIColor.black.withAlphaComponent(0.54).cgColor,
            UIColor.black.withAlphaComponent(0.88).cgColor,
        ]
        bottomGradientLayer.locations = [0, 0.46, 1]
        bottomGradientLayer.startPoint = CGPoint(x: 0.5, y: 0); bottomGradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
        topGradientView.layer.addSublayer(topGradientLayer); bottomGradientView.layer.addSublayer(bottomGradientLayer)
        topGradientBottom = topGradientView.bottomAnchor.constraint(equalTo: top.bottomAnchor, constant: 36)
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
        rotateButton.accessibilityLabel = "切换竖屏"
        rotateButton.addAction(UIAction { [weak self] _ in
            self?.dispatch(.setShortVideo(enabled: true))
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
        edgeLeading = landscape ? max(cornerClearance, inset.left) : 16
        edgeTrailing = landscape ? max(cornerClearance, inset.right) : 16
        func update(_ c: NSLayoutConstraint, _ next: CGFloat) {
            if abs(c.constant - next) > 0.5 { c.constant = next }
        }
        update(topLeading, landscape ? max(18, inset.left) : 8); update(bottomLeading, edgeLeading)
        update(topTrailing, -(landscape ? max(18, inset.right) : 8)); update(bottomTrailing, -edgeTrailing)
        update(topTop, landscape ? inset.top : inset.top + 6)
        update(topHeight, landscape ? 50 : 44)
        top.directionalLayoutMargins = landscape ? .init(top: 8, leading: 10, bottom: 8, trailing: 10) : .zero
        update(bottomBottom, -(landscape ? max(0, inset.bottom - 10) : inset.bottom))
        if rotateLeading != nil {
            update(rotateLeading, edgeLeading)
            update(lockTrailing, -edgeTrailing)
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
            do { try await ContinuousClock().sleep(for: .milliseconds(3000)) } catch { return }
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
        configure(danmakuButton, title: "弹", id: "danmaku", isIconOnly: true) { [weak model] in
            model?.preferencesStore.danmaku.change { $0.enabled.toggle() }
        }
        configure(rateButton, title: "倍速", id: "rate", image: UIImage(systemName: "speedometer")) {}
        applyOptionMenu(rateButton, title: "倍速", command: "rate", parameter: "rate")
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
        for child in [previous, play, nextButton, danmakuButton, time] { transport.addArrangedSubview(child) }
        transport.backgroundColor = .clear; transport.layer.cornerRadius = 0
        transport.alignment = .center; transport.spacing = 4
        transport.accessibilityIdentifier = "film.player.transport-controls"
    }

    private func configureBottom() {
        seek.accessibilityIdentifier = "film.player.seek"; seek.accessibilityLabel = "播放进度"
        seek.isAccessibilityElement = true; seek.accessibilityTraits = .adjustable
        configure(shortVideoRateButton, title: "倍速", id: "short-rate") {}
        applyOptionMenu(shortVideoRateButton, title: "倍速", command: "rate", parameter: "rate")
        shortVideoRateButton.heightAnchor.constraint(equalToConstant: 34).isActive = true
        shortVideoTimeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        shortVideoTimeLabel.textColor = .white
        shortVideoTimeLabel.setContentHuggingPriority(.required, for: .horizontal)
        shortVideoAuxiliaryRow.alignment = .center; shortVideoAuxiliaryRow.spacing = 8
        for child in [shortVideoTimeLabel, UIView(), shortVideoRateButton] { shortVideoAuxiliaryRow.addArrangedSubview(child) }
        bottom.addArrangedSubview(shortVideoAuxiliaryRow)
        bottom.addArrangedSubview(seek)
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
            shortVideoTimeLabel.text = position.text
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
        configure(skipChapter, title: "跳过片头", id: "skip-chapter", symbol: nil) { [weak model] in model?.skipChapter() }
        skipChapter.isHidden = true
        for child in [pan, quality, change, rateButton] { sourceControls.addArrangedSubview(child) }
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
        bottom.backgroundColor = .clear
        bottom.addArrangedSubview(controlGroups)
        bottom.accessibilityIdentifier = "film.player.bottom-controls"
        bottom.translatesAutoresizingMaskIntoConstraints = false
        bottomLeading = bottom.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16)
        bottomTrailing = bottom.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16)
        bottomBottom = bottom.bottomAnchor.constraint(equalTo: view.bottomAnchor)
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
        let landscape = view.bounds.width > view.bounds.height
        let paired = interaction.panel == .settings && interaction.showsInfo
        let layout = paired ? (landscape ? landscapeHorizontalPanels : portraitVerticalPanels) :
            (landscape ? landscapeStandalonePanels : portraitStandalonePanels)
        if layout.first?.isActive == false {
            for group in [landscapeStandalonePanels, landscapeHorizontalPanels, portraitStandalonePanels, portraitVerticalPanels] where group.first?.isActive == true {
                NSLayoutConstraint.deactivate(group)
            }
            NSLayoutConstraint.activate(layout)
        }
        updateSettingsDrawerAppearance(landscape: landscape)
        let columnAxis: NSLayoutConstraint.Axis = landscape && !paired ? .horizontal : .vertical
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

    public var debugSettingsDrawerFrame: CGRect {
        guard isViewLoaded, interaction.panel == .settings, !settingsDrawerContainer.isHidden else { return .zero }
        return settingsDrawerContainer.frame
    }

    public var debugShortVideoPagerState: DebugJSONValue {
        let state = shortVideoPager.debugState
        let rectJSON: (CGRect) -> DebugJSONValue = { rect in
            .object(["x": .number(rect.origin.x), "y": .number(rect.origin.y),
                     "width": .number(rect.width), "height": .number(rect.height)])
        }
        let floatingClosed = interaction.panel == .none && !interaction.showsInfo &&
            openMenus.isEmpty && DebugPopupMenuRegistry.shared.active == nil
        return .object([
            "state": .string(state.state),
            "heldDirection": .optional(state.heldDirection),
            "canPrevious": .bool(shortVideoPager.canPrevious),
            "canNext": .bool(shortVideoPager.canNext),
            "mountedDirections": .array(state.mountedDirections.map(DebugJSONValue.int)),
            "hasTransitionCover": .bool(state.hasTransitionCover),
            "pagerOffsetY": .number(Double(state.offsetY)),
            "currentChromeOffsetY": .number(shortVideoPager.isTransitionActive ? Double(state.offsetY) : 0),
            "topFrame": rectJSON(top.frame),
            "bottomFrame": rectJSON(bottom.frame),
            "interactiveChromeHidden": .bool(top.isHidden && bottom.isHidden),
            "centerPlayButtonHidden": .bool(centerPlayButton.isHidden),
            "centralStatusHidden": .bool(centralStatus.isHidden),
            "floatingMenusClosed": .bool(floatingClosed),
            "currentSlotTitle": .string(state.currentSlotTitle),
            "previousSlotTitle": .string(state.previousSlotTitle),
            "nextSlotTitle": .string(state.nextSlotTitle),
            "currentSlotChromeVisible": .bool(state.currentSlotChromeVisible),
            "previousSlotChromeVisible": .bool(state.previousSlotChromeVisible),
            "nextSlotChromeVisible": .bool(state.nextSlotChromeVisible),
            "currentSlotLoading": .bool(state.currentSlotLoading),
            "previousSlotLoading": .bool(state.previousSlotLoading),
            "nextSlotLoading": .bool(state.nextSlotLoading),
        ])
    }

    public func debugTapPoint(x: Double, y: Double) {
        guard isViewLoaded else { return }
        let point = CGPoint(x: x, y: y)
        guard view.bounds.contains(point), canUseVideoGestures,
              let hit = view.hitTest(point, with: nil) else { return }
        if let control = hit as? UIControl {
            control.sendActions(for: .touchUpInside)
            return
        }
        if interaction.panel == .settings {
            let centerFrame = centerPlayButton.convert(centerPlayButton.bounds, to: view)
            if (!settingsDrawerContainer.isHidden && settingsDrawerContainer.frame.contains(point)) ||
                (!infoPanel.isHidden && infoPanel.frame.contains(point)) ||
                (!centerPlayButton.isHidden && centerFrame.contains(point)) { return }
            dispatch(.closePanel)
            showControls()
        } else if isShortVideo && (hit === shortVideoPager || hit.isDescendant(of: shortVideoPager)) {
            dispatch(.playPause)
        } else if hit === video || hit.isDescendant(of: video) {
            let videoPoint = view.convert(point, to: video)
            let region = FilmPlayerScreenRegion(x: Double(videoPoint.x), width: Double(video.bounds.width))
            dispatch(.tapVideo(region: region, tap: .single))
        }
    }

    @discardableResult
    public func debugShortVideoSwipe(direction: Int? = nil, deltaRatio: Double? = nil,
                                     velocityY: Double = 0, phase: String = "full") -> DebugJSONValue {
        let normalizedPhase = phase.lowercased()
        var effectiveDirection = direction
        var canMove = false
        var committed = false
        var rolledBack = false

        if isShortVideo {
            switch normalizedPhase {
            case "begin":
                let dir = (direction == -1 || direction == 1) ? direction! : 1
                debugShortVideoDragDirection = dir
                effectiveDirection = dir
                canMove = dir > 0 ? shortVideoPager.canNext : shortVideoPager.canPrevious
                beginShortVideoInteractiveDrag()
                if let deltaRatio {
                    shortVideoPager.follow(CGFloat(-dir) * view.bounds.height * CGFloat(deltaRatio),
                        canPrevious: shortVideoPager.canPrevious, canNext: shortVideoPager.canNext)
                }
            case "move":
                if let direction, direction == -1 || direction == 1 {
                    debugShortVideoDragDirection = direction
                }
                let dir = debugShortVideoDragDirection ?? 1
                effectiveDirection = dir
                canMove = dir > 0 ? shortVideoPager.canNext : shortVideoPager.canPrevious
                if !shortVideoPager.isTransitionActive {
                    beginShortVideoInteractiveDrag()
                }
                let ratio = deltaRatio ?? 0
                shortVideoPager.follow(CGFloat(-dir) * view.bounds.height * CGFloat(ratio),
                    canPrevious: shortVideoPager.canPrevious, canNext: shortVideoPager.canNext)
            case "cancel":
                let dir = (direction == -1 || direction == 1) ? direction! : (debugShortVideoDragDirection ?? 1)
                effectiveDirection = dir
                canMove = dir > 0 ? shortVideoPager.canNext : shortVideoPager.canPrevious
                rolledBack = true
                debugShortVideoDragDirection = nil
                settleShortVideo(forward: nil, velocityY: CGFloat(velocityY))
            case "end":
                if let direction, direction == -1 || direction == 1 {
                    debugShortVideoDragDirection = direction
                }
                let fallbackDir = debugShortVideoDragDirection ?? 1
                if let deltaRatio {
                    if !shortVideoPager.isTransitionActive { beginShortVideoInteractiveDrag() }
                    shortVideoPager.follow(CGFloat(-fallbackDir) * view.bounds.height * CGFloat(deltaRatio),
                        canPrevious: shortVideoPager.canPrevious, canNext: shortVideoPager.canNext)
                }
                let moved = Double(shortVideoPager.currentDragOffset)
                let height = Double(view.bounds.height)
                let forward = moved < 0 || (moved == 0 && fallbackDir > 0)
                effectiveDirection = forward ? 1 : -1
                let shouldSwitch = forward
                    ? (moved <= -min(110, height * 0.16) && velocityY <= 180) || (velocityY <= -460 && moved <= -24)
                    : (moved >= min(110, height * 0.16) && velocityY >= -180) || (velocityY >= 460 && moved >= 24)
                canMove = forward ? shortVideoPager.canNext : shortVideoPager.canPrevious
                committed = shouldSwitch && canMove
                rolledBack = !committed
                debugShortVideoDragDirection = nil
                if committed {
                    model.pauseAudioForShortVideoSlide()
                    settleShortVideo(forward: forward, velocityY: CGFloat(velocityY))
                } else {
                    settleShortVideo(forward: nil, velocityY: CGFloat(velocityY))
                    if shouldSwitch && !canMove { dispatch(.episodeStep(forward: forward)) }
                }
            default:
                if let dir = direction, dir == -1 || dir == 1 {
                    let ratio = deltaRatio ?? 0.4
                    effectiveDirection = dir
                    beginShortVideoInteractiveDrag()
                    shortVideoPager.follow(CGFloat(-dir) * view.bounds.height * CGFloat(ratio),
                        canPrevious: shortVideoPager.canPrevious, canNext: shortVideoPager.canNext)
                    let forward = dir > 0
                    let moved = -Double(dir) * ratio * Double(view.bounds.height)
                    let height = Double(view.bounds.height)
                    let shouldSwitch = forward
                        ? (moved <= -min(110, height * 0.16) && velocityY <= 180) || (velocityY <= -460 && moved <= -24)
                        : (moved >= min(110, height * 0.16) && velocityY >= -180) || (velocityY >= 460 && moved >= 24)
                    canMove = forward ? shortVideoPager.canNext : shortVideoPager.canPrevious
                    committed = shouldSwitch && canMove
                    rolledBack = !committed
                    debugShortVideoDragDirection = nil
                    if committed {
                        model.pauseAudioForShortVideoSlide()
                        settleShortVideo(forward: forward, velocityY: CGFloat(velocityY))
                    } else {
                        settleShortVideo(forward: nil, velocityY: CGFloat(velocityY))
                        if shouldSwitch && !canMove { dispatch(.episodeStep(forward: forward)) }
                    }
                }
            }
        }
        let pager = shortVideoPager.debugState
        let warmCount = model.shortVideoPreloadCoordinator?.residentWarmSlotCount ?? 0
        let warmOffsets = (model.shortVideoPreloadCoordinator?.warmSlotOffsets ?? []).map(DebugJSONValue.int)
        let activeDecoderCount = (model.liveResolution != nil || model.hasVideoOutput ? 1 : 0) + warmCount
        let diag = model.currentDiagnostics
        let floatingClosed = interaction.panel == .none && !interaction.showsInfo &&
            openMenus.isEmpty && DebugPopupMenuRegistry.shared.active == nil
        return .object([
            "phase": .string(normalizedPhase),
            "direction": .optional(effectiveDirection),
            "canMove": .bool(canMove),
            "committed": .bool(committed),
            "rolledBack": .bool(rolledBack),
            "transitionState": .string(pager.state),
            "pagerOffsetY": .number(Double(pager.offsetY)),
            "currentChromeOffsetY": .number(shortVideoPager.isTransitionActive ? Double(pager.offsetY) : 0),
            "currentSlotTitle": .string(pager.currentSlotTitle),
            "previousSlotTitle": .string(pager.previousSlotTitle),
            "nextSlotTitle": .string(pager.nextSlotTitle),
            "currentSlotChromeVisible": .bool(pager.currentSlotChromeVisible),
            "previousSlotChromeVisible": .bool(pager.previousSlotChromeVisible),
            "nextSlotChromeVisible": .bool(pager.nextSlotChromeVisible),
            "interactiveChromeHiddenDuringDrag": .bool(top.isHidden && bottom.isHidden),
            "floatingMenusClosed": .bool(floatingClosed),
            "residentWarmSlotCount": .int(warmCount),
            "warmSlotOffsets": .array(warmOffsets),
            "activeDecoderCount": .int(activeDecoderCount),
            "hardwareDecoding": .optional(diag?.hardwareDecoding),
            "hwDecodeFallback": .optional(diag?.hwDecodeFallback),
            "pipeline": .optional(diag?.pipeline),
        ])
    }

    public override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateEdgeInsets()
        view.setNeedsLayout()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        topGradientLayer.frame = topGradientView.bounds
        bottomGradientLayer.frame = bottomGradientView.bounds
        settingsDrawerGradient.frame = settingsDrawerContainer.bounds
        let topInset = max(top.frame.maxY, view.safeAreaInsets.top + 48) + 8
        let bottomInset = max(0, view.bounds.height - bottom.frame.minY) + 8
        danmaku.contentInsets = UIEdgeInsets(top: topInset, left: 0, bottom: bottomInset, right: 0)
        CATransaction.commit()
    }

    private func measureControlGroups() {
        let buttons: [UIButton] = [previous, play, nextButton, danmakuButton, pan, quality, change, rateButton]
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

    func isInsidePreview(_ point: CGPoint) -> Bool { seekPreview.frame.contains(point) }

    func updatePreview(_ target: Double, cancelling: Bool) {
        if case .seeking = interaction.seek { interaction.seek = .seeking(target: target, cancelling: cancelling) }
        centerPlayButton.isHidden = true
    }

    func clearSeekPreview() {
        seekPreview.isHidden = true
    }

    func confirmBlock() {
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

    private func renderPlaybackProgress(state: FilmMediaState) {
        let progressControlsVisible = interaction.panel != .settings &&
            (isShortVideo || scrubbing || (!isInteractionLocked && interaction.controls == .visible))
        if progressControlsVisible {
            let display = model.displayProgress
            seek.duration = display.duration
            seek.buffered = state.bufferedPosition
            if !scrubbing { seek.value = panInteraction?.previewPosition ?? display.position }
            let seekValue = model.playbackTime(seek.value) + " / " + model.playbackTime(display.duration)
            if seek.accessibilityValue != seekValue { seek.accessibilityValue = seekValue }
            let positionText = model.playbackTime(panInteraction?.previewPosition ?? (scrubbing ? seek.value : display.position))
            if position.text != positionText { position.text = positionText }
            let durationText = model.playbackTime(display.duration)
            if duration.text != durationText { duration.text = durationText }
            if shortVideoTimeLabel.text != positionText { shortVideoTimeLabel.text = positionText }
        }
        if !infoPanel.isHidden { updateInfoPanel() }
        danmaku.syncPlaybackClock(state: state)
        updateSkipChapter()
    }

    private func updateSkipChapter() {
        guard !isShortVideo, !hasOpenOverlayPanel, let segment = model.skipSegment else {
            skipChapter.isHidden = true
            return
        }
        let title = segment.kind == .intro ? "跳过片头" : "跳过片尾"
        if skipChapter.accessibilityLabel != title {
            setTitle(title, on: skipChapter)
            skipChapter.accessibilityLabel = title
        }
        skipChapter.isHidden = false
    }

    func render() {
        guard isViewLoaded else { return }
        if videoSession != model.sessionID, let surface = model.makeVideoView() {
            videoView?.removeFromSuperview(); videoView = surface; videoSession = model.sessionID
            video.insertSubview(surface, at: 0); surface.pinEdges(to: video)
        }
        let state = model.mediaState, snapshot = model.snapshot
        let displaySnapshot = snapshot ?? model.presentation
        if case .seeking(let target, let cancelling) = interaction.seek, state.duration > 0 {
            seekPreview.show(time: model.playbackTime(target) + " / " + model.playbackTime(state.duration), cancelling: cancelling)
        } else { seekPreview.isHidden = true }
        let short = interaction.shortVideo
        shortVideoPager.setNeighbors(
            previous: model.canSwipeShortVideo(direction: -1),
            next: model.canSwipeShortVideo(direction: 1)
        )
        syncShortVideoMountedViews(short: short)
        if displayedShortMode != short {
            displayedShortMode = short
            if isPageVisible && !dismissing { model.media.setShortVideoAspectFit(short) }
            setNeedsStatusBarAppearanceUpdate()
            topGradientLayer.colors = [
                UIColor.black.withAlphaComponent(short ? 0.42 : 0.86).cgColor,
                UIColor.black.withAlphaComponent(short ? 0.18 : 0.52).cgColor,
                UIColor.clear.cgColor,
            ]
            topGradientBottom.constant = short ? 16 : 36
            sourceLabel.isHidden = short
            exitShortVideoButton.isHidden = !short
            shortVideoAuxiliaryRow.isHidden = !short
            shortVideoRateButton.isHidden = !short
            controlGroups.isHidden = short
            top.backgroundColor = .clear
            bottom.backgroundColor = .clear
            bottom.directionalLayoutMargins = .init(top: short ? 2 : 8, leading: 10, bottom: short ? 2 : 8, trailing: 10)
        }
        let title = model.presentation?.work.title ?? snapshot?.work.title ?? ""
        let nextTitle = short ? shortVideoHeaderTitle(snapshot: displaySnapshot) : title
        if titleLabel.text != nextTitle { titleLabel.text = nextTitle }
        let activeSource = model.executionStage == nil ? nil : snapshot?.current
        let episodeLabel = displaySnapshot?.player.activeEpisodeLabel
        let nextSource = episodeLabel.flatMap { $0.isEmpty ? nil : $0 }
        if sourceLabel.text != nextSource { sourceLabel.text = nextSource }
        sourceLabel.isHidden = short || nextSource == nil
        let drawerOpen = interaction.panel == .settings
        if drawerOpen { updateSettingsGrids(state: state) }
        if settingsDrawerOpen != drawerOpen {
            setSettingsDrawerOpen(drawerOpen, animated: isPageRendered && !dismissing)
        }
        if infoPanel.isHidden == interaction.showsInfo {
            infoPanel.isHidden = !interaction.showsInfo
            if !infoPanel.isHidden {
                updateInfoPanel()
            } else {
                videoAddress.address = nil
            }
            view.setNeedsLayout()
        }
        let danmakuEnabled = model.preferencesStore.danmaku.preferences.enabled
        if danmakuButton.isOn != danmakuEnabled { danmakuButton.isOn = danmakuEnabled }
        danmaku.update(model, visible: isPageRendered && !dismissing && !model.isBackgroundAudioOnlyActive)
        let playing = model.canControlPlayback
        let playEnabled = playing || model.canStartPlayback || (model.snapshot?.noSources != true && !model.closed)
        if play.isEnabled != playEnabled { play.isEnabled = playEnabled }
        let paused = model.controlIdentity == nil ? !model.desiredPlaying : state.paused
        setImage(paused ? Self.playIcon : Self.pauseIcon, on: play)
        let playLabel = paused ? "播放" : "暂停"
        if play.accessibilityLabel != playLabel { play.accessibilityLabel = playLabel }
        renderPlaybackProgress(state: state)
        let seekEnabled = playing && state.duration > 0
        if seek.isEnabled != seekEnabled {
            seek.isEnabled = seekEnabled
            if !seekEnabled, scrubbing {
                scrubbing = false
                sliderIdentity = nil
            }
        }
        let pipEnabled = state.pictureInPicture || playing && state.pictureInPictureAvailable
        if pip.isEnabled != pipEnabled { pip.isEnabled = pipEnabled }
        if pip.isSelected != state.pictureInPicture { pip.isSelected = state.pictureInPicture }
        let pipLabel = state.pictureInPicture ? "退出画中画" : "画中画"
        if pip.accessibilityLabel != pipLabel { pip.accessibilityLabel = pipLabel }
        previous.isHidden = !(model.executionStage != nil && snapshot?.player.canPrevious == true)
        nextButton.isHidden = !(model.executionStage != nil && snapshot?.player.canNext == true)
        previous.isEnabled = !previous.isHidden
        nextButton.isEnabled = !nextButton.isHidden
        let playable = model.hasPlayableResolution
        let nextPanOptions: [(String, String)] = snapshot?.player.availablePans.map {
            ($0.key, FilmPanProvider(rawValue: $0.key)?.shortTitle ?? $0.label)
        } ?? []
        if !Self.equalOptions(pan.optionValues, nextPanOptions) { pan.optionValues = nextPanOptions }
        let nextQualityOptions: [(String, String)] = snapshot?.player.availableQualities.map {
            ($0.key, FilmResourceQuality(rawValue: $0.key)?.title ?? $0.label)
        } ?? []
        if !Self.equalOptions(quality.optionValues, nextQualityOptions) { quality.optionValues = nextQualityOptions }
        let nextRateOptions: [(String, String)] = model.availableRates.map { (String($0), rateTitle(for: $0)) }
        if !Self.equalOptions(shortVideoRateButton.optionValues, nextRateOptions) {
            shortVideoRateButton.optionValues = nextRateOptions
            rateButton.optionValues = nextRateOptions
        }
        let rateValue = String(state.rate)
        let rateLabel = rateTitle(for: state.rate)
        selectMenu(rateButton, value: rateValue)
        setTitle(rateLabel, on: rateButton)
        selectMenu(shortVideoRateButton, value: rateValue)
        setTitle(rateLabel, on: shortVideoRateButton)
        let provider = activeSource?.provider ?? snapshot?.player.activePan
        pan.isHidden = provider?.isEmpty != false
        pan.isEnabled = playable && !pan.optionValues.isEmpty
        quality.isEnabled = playable && !quality.optionValues.isEmpty
        change.isEnabled = playable && snapshot?.player.canSwitchSource == true
        block.isEnabled = playable && snapshot?.player.canBlockSource == true
        block.alpha = block.isEnabled ? 1 : 0.38
        let panTitle = provider.flatMap(FilmPanProvider.init(rawValue:))?.shortTitle ?? "网盘"
        let selectedQuality = snapshot?.player.availableQualities.first(where: { $0.active })?.key
            ?? snapshot?.player.activeQuality
        let qualityTitle = state.qualityBadge ?? selectedQuality.flatMap(FilmResourceQuality.init(rawValue:))?.title ?? "画质"
        setTitle(panTitle, on: pan)
        setTitle(qualityTitle, on: quality)
        if pan.accessibilityValue != panTitle { pan.accessibilityValue = panTitle }
        if quality.accessibilityValue != qualityTitle { quality.accessibilityValue = qualityTitle }
        selectMenu(pan, value: snapshot?.player.availablePans.first(where: { $0.active })?.key ?? provider)
        selectMenu(quality, value: selectedQuality?.isEmpty == false ? selectedQuality : state.decodedQuality?.rawValue)
        measureControlGroups()
        let notice = model.playerErrorMessage == nil ? model.currentErrorNotice : nil
        syncErrorSource("film.player.notice", message: notice?.message, token: notice?.token) { [weak model] in
            if let notice { model?.acknowledgeError(token: notice.token) }
        }
        let error = model.playerErrorMessage
        if short && shortVideoPager.isHoldingTarget && error != nil && model.playbackTask == nil {
            shortVideoPager.resetToIdle()
            return
        }
        let pagerTransitioning = short && shortVideoPager.isTransitionActive
        let message = error ?? model.playerStatusTitle
        let buffering = !pagerTransitioning && model.hasVideoOutput && state.buffering && error == nil
        centralStatus.isHidden = pagerTransitioning || (!buffering && message == nil)
        activity.isHidden = !buffering
        if buffering { activity.startAnimating() } else { activity.stopAnimating() }
        if stateLabel.text != message { stateLabel.text = message }
        stateLabel.isHidden = pagerTransitioning || message == nil
        stateLabel.textColor = error == nil
            ? UIColor(red: 248/255, green: 250/255, blue: 252/255, alpha: 245/255)
            : UIColor(red: 254/255, green: 226/255, blue: 226/255, alpha: 250/255)
        updateControls()
    }

    private func syncShortVideoMountedViews(short: Bool? = nil) {
        if short ?? isShortVideo {
            let previousView = model.shortVideoWarmSlot(offset: -1)?.output.presentationViewObject as? UIView
            let nextView = model.shortVideoWarmSlot(offset: 1)?.output.presentationViewObject as? UIView
            shortVideoPager.syncMountedViews(previous: previousView, next: nextView)
        } else {
            shortVideoPager.syncMountedViews(previous: nil, next: nil)
        }
    }

    func beginShortVideoInteractiveDrag() {
        collapseShortVideoFloatingOverlays()
        let controlsVisible = isShortVideo ? true : (lastControlsVisible ?? true)
        if !shortVideoPager.isTransitionActive {
            shortVideoPager.configureSlotChrome(direction: 0, state: makeCurrentShortVideoSlotChromeState(controlsVisible: controlsVisible))
            updateShortVideoNeighborSlotChromes(controlsVisible: controlsVisible)
        }
        let adoptedHeldTarget = shortVideoPager.beginInteractiveDrag(
            onInterruptCommit: { [weak model] in model?.detachDisplayForShortVideoTransition() },
            prepareHoldingTargetCover: { [weak model] in model?.detachDisplayForShortVideoTransition() }
        )
        if !adoptedHeldTarget {
            shortVideoPager.configureSlotChrome(direction: 0, state: makeCurrentShortVideoSlotChromeState(controlsVisible: controlsVisible))
        }
        shortVideoPager.setNeighbors(
            previous: model.canSwipeShortVideo(direction: -1),
            next: model.canSwipeShortVideo(direction: 1)
        )
        syncShortVideoMountedViews(short: true)
        updateShortVideoNeighborSlotChromes(controlsVisible: controlsVisible)
        updateControls()
    }

    private func collapseShortVideoFloatingOverlays() {
        var changed = false
        if interaction.panel != .none {
            interaction.panel = .none
            changed = true
        }
        if interaction.showsInfo {
            interaction.showsInfo = false
            changed = true
        }
        PagePopupMenu.dismissActive(animated: false)
        if !interaction.openMenus.isEmpty {
            interaction.openMenus.removeAll()
            changed = true
        }
        if settingsDrawerOpen {
            setSettingsDrawerOpen(false, animated: false)
        }
        if !infoPanel.isHidden {
            infoPanel.isHidden = true
            updateInfoPanel()
        }
        if changed { view.setNeedsLayout() }
    }

    private func makeCurrentShortVideoSlotChromeState(controlsVisible: Bool) -> FilmShortVideoPagerView.SlotChromeState {
        let display = model.displayProgress
        let state = model.mediaState
        let duration = display.duration.isFinite && display.duration > 0 ? display.duration : 0
        let currentPos = panInteraction?.previewPosition ?? (scrubbing ? seek.value : display.position)
        let playedRatio: CGFloat = duration > 0 ? CGFloat(min(1, max(0, currentPos / duration))) : 0
        let bufferedRatio: CGFloat = duration > 0 ? CGFloat(min(1, max(0, state.bufferedPosition / duration))) : 0
        let statusMessage = model.playerErrorMessage ?? model.playerStatusTitle
        let showsLoading = !model.hasVideoOutput && (statusMessage != nil || state.buffering)
        return FilmShortVideoPagerView.SlotChromeState(
            isVisible: true,
            controlsVisible: controlsVisible,
            title: titleLabel.text ?? shortVideoHeaderTitle(snapshot: model.snapshot ?? model.presentation),
            timeText: model.playbackTime(currentPos),
            playedRatio: playedRatio,
            bufferedRatio: bufferedRatio,
            rateTitle: rateTitle(for: state.rate),
            pipEnabled: pip.isEnabled,
            showsLoading: showsLoading,
            loadingMessage: statusMessage ?? "加载片源…"
        )
    }

    private func makeNeighborShortVideoSlotChromeState(direction: Int, controlsVisible: Bool) -> FilmShortVideoPagerView.SlotChromeState {
        let neighbor = model.shortVideoNeighborChrome(direction: direction)
        guard neighbor.available else {
            return FilmShortVideoPagerView.SlotChromeState(isVisible: false)
        }
        let duration = neighbor.duration.isFinite && neighbor.duration > 0 ? neighbor.duration : 0
        let pos = neighbor.position.isFinite && neighbor.position > 0 ? neighbor.position : 0
        let playedRatio: CGFloat = duration > 0 ? CGFloat(min(1, max(0, pos / duration))) : 0
        return FilmShortVideoPagerView.SlotChromeState(
            isVisible: true,
            controlsVisible: controlsVisible,
            title: neighbor.title,
            timeText: model.playbackTime(pos),
            playedRatio: playedRatio,
            bufferedRatio: 0,
            rateTitle: rateTitle(for: model.mediaState.rate),
            pipEnabled: pip.isEnabled,
            showsLoading: !neighbor.hasReadyWarmSlot,
            loadingMessage: "加载片源…"
        )
    }

    private func updateShortVideoNeighborSlotChromes(controlsVisible: Bool) {
        shortVideoPager.configureSlotChrome(direction: -1, state: makeNeighborShortVideoSlotChromeState(direction: -1, controlsVisible: controlsVisible))
        shortVideoPager.configureSlotChrome(direction: 1, state: makeNeighborShortVideoSlotChromeState(direction: 1, controlsVisible: controlsVisible))
    }

    func settleShortVideo(forward: Bool?, velocityY: CGFloat = 0) {
        let controlsVisible = isShortVideo ? true : (lastControlsVisible ?? true)
        if !shortVideoPager.isTransitionActive {
            collapseShortVideoFloatingOverlays()
            shortVideoPager.configureSlotChrome(direction: 0, state: makeCurrentShortVideoSlotChromeState(controlsVisible: controlsVisible))
            updateShortVideoNeighborSlotChromes(controlsVisible: controlsVisible)
        }
        if let forward {
            let dir = forward ? 1 : -1
            if let slot = model.shortVideoWarmSlot(offset: dir), slot.isReady,
               let view = slot.output.presentationViewObject as? UIView {
                shortVideoPager.mount(view, direction: dir)
            } else {
                shortVideoPager.clearMountedView(direction: dir)
            }
            shortVideoPager.configureSlotChrome(direction: dir, state: makeNeighborShortVideoSlotChromeState(direction: dir, controlsVisible: controlsVisible))
        }
        shortVideoPager.settle(direction: forward.map { $0 ? 1 : -1 }, initialVelocityY: velocityY) { [weak self] in
            guard let self else { return }
            guard let forward else { continuePendingShortVideoAutoAdvance(); return }
            pendingShortVideoAutoAdvance = false
            if model.send(forward ? "next" : "previous") == nil {
                shortVideoPager.resetToIdle()
            }
        }
    }

    func continuePendingShortVideoAutoAdvance() {
        guard pendingShortVideoAutoAdvance, panInteraction == nil, !shortVideoPager.isSettling else { return }
        pendingShortVideoAutoAdvance = false
        if isPageRendered, !dismissing, !edgeDismissTransition.isTransitioning {
            settleShortVideo(forward: true)
        } else {
            model.finishShortVideoAutoAdvance()
        }
    }

    private var keepsControlsVisible: Bool {
        isShortVideo || model.mediaState.paused || activity.isAnimating || model.mediaState.occurrenceID == nil ||
            scrubbing || panInteraction != nil ||
            hasOpenOverlayPanel || !openMenus.isEmpty || presentedViewController != nil ||
            model.playerErrorMessage != nil ||
            UIAccessibility.isVoiceOverRunning
    }

    func showControls() {
        interaction.controls = .visible
        cancelAutoHide()
        dispatch(.controlsAutoHideScheduled)
    }

    private func updateControls() {
        let pagerTransitioning = isShortVideo && shortVideoPager.isTransitionActive
        if pagerTransitioning {
            centralStatus.isHidden = true
            activity.isHidden = true
            activity.stopAnimating()
            stateLabel.isHidden = true
        }
        let showPausedControl = model.controlIdentity == nil ? !model.desiredPlaying : model.mediaState.paused
        let centerIcon = showPausedControl ? Self.centerPlayIcon : Self.centerPauseIcon
        if centerPlayButton.image(for: .normal) !== centerIcon {
            centerPlayButton.setImage(centerIcon, for: .normal)
        }
        let centerLabel = showPausedControl ? "播放" : "暂停"
        if centerPlayButton.accessibilityLabel != centerLabel { centerPlayButton.accessibilityLabel = centerLabel }
        centerPlayButton.isHidden = pagerTransitioning || isInteractionLocked || (!model.hasVideoOutput && model.liveResolution == nil) || !showPausedControl ||
            !centralStatus.isHidden || interaction.showsInfo || presentedViewController != nil ||
            interaction.seek != .idle || holdToken != nil
        let drawerOpen = interaction.panel == .settings
        for overlay in [top, bottom, topGradientView, bottomGradientView] {
            overlay.isHidden = drawerOpen || pagerTransitioning
        }
        rotateButton.isHidden = isShortVideo || drawerOpen
        lockButton.isHidden = isShortVideo || drawerOpen
        let visible = !drawerOpen && (isShortVideo || (!isInteractionLocked && interaction.controls == .visible))
        if pagerTransitioning {
            switchFeedbackCapsule.isHidden = true
        } else {
            renderSwitchFeedback(model.switchFeedback, controlsVisible: visible)
        }
        updateSkipChapter()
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
        for overlay in [top, bottom, skipChapter, rotateButton] {
            overlay.isUserInteractionEnabled = visible
            overlay.accessibilityElementsHidden = !visible
        }
        topGradientView.isUserInteractionEnabled = false
        bottomGradientView.isUserInteractionEnabled = false
        topGradientView.accessibilityElementsHidden = true
        bottomGradientView.accessibilityElementsHidden = true
        if !isInteractionLocked {
            lockButton.isUserInteractionEnabled = visible
            lockButton.accessibilityElementsHidden = !visible
        }
        if lastControlsVisible != visible {
            lastControlsVisible = visible
            setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
        if isInteractionLocked || keepsControlsVisible || !visible || !isPageRendered { cancelAutoHide() }
    }

    private func shortVideoHeaderTitle(snapshot: FilmPlaybackSnapshot?) -> String {
        guard snapshot?.work.kind != .movie else { return "" }
        if let episode = snapshot?.player.activeEpisode, episode > 0 { return "第\(episode)集" }
        if let episode = snapshot?.current?.episode, episode > 0 { return "第\(episode)集" }
        return snapshot?.player.activeEpisodeLabel ?? ""
    }

    private func renderSwitchFeedback(_ state: FilmSwitchFeedbackState, controlsVisible: Bool) {
        guard interaction.panel != .settings else { switchFeedbackCapsule.isHidden = true; return }
        switch state {
        case .none: switchFeedbackCapsule.isHidden = true
        case .searching:
            if controlsVisible { switchFeedbackCapsule.show("正在匹配片源", cancel: true) }
            else { switchFeedbackCapsule.isHidden = true }
        case .failed(let message): switchFeedbackCapsule.show(message, cancel: false)
        case .succeeded: switchFeedbackCapsule.show("换源成功", cancel: true)
        }
    }

    private func showAdjustmentHUD(_ value: Double, volume: Bool) {
        adjustmentHUDDismissTask?.cancel()
        adjustmentHUDDismissTask = nil
        adjustmentHUD.layer.removeAllAnimations()
        adjustmentHUD.alpha = 1
        adjustmentHUD.show(value, volume: volume)
    }

    func finishAdjustmentGesture() {
        if panInteraction?.mode == .volume { model.persistVolume() }
        guard panInteraction?.mode == .volume || panInteraction?.mode == .brightness else { return }
        adjustmentHUDDismissTask?.cancel()
        adjustmentHUDDismissTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(900)) }
            catch { return }
            guard let self else { return }
            UIView.animate(withDuration: 0.2) { self.adjustmentHUD.alpha = 0 }
        }
    }

    private func cancelAutoHide() { cancelObservationTask(key: "hideControls") }

    private func controlsAutoHideScheduled() {
        guard !isInteractionLocked, !keepsControlsVisible, isPageRendered,
              !hasActiveObservationTask(key: "hideControls") else { return }
        runObservationTask(key: "hideControls") { [weak self] in
            do { try await ContinuousClock().sleep(for: .milliseconds(4000)) } catch { return }
            guard let self, self.isPageRendered, !self.keepsControlsVisible else { return }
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
                    self.dispatch(.menuWillOpen(button === self.pan ? .pan : button === self.quality ? .quality : .rate))
                    button.isSelected = true
                    button.setNeedsUpdateConfiguration()
                    self.showControls()
                },
                onDidClose: { [weak self, weak button] in
                    guard let self, let button else { return }
                    self.dispatch(.menuDidClose(button === self.pan ? .pan : button === self.quality ? .quality : .rate))
                    button.isSelected = false
                    button.setNeedsUpdateConfiguration()
                    self.showControls()
                }
            )
        }) { [weak self, weak button] in
            let current = button?.selectedValue
            return PageMenu(title: title, items: (button?.optionValues ?? []).map { value, label in
                PageMenuItem(title: label, id: value, isSelected: current == value) { [weak self] in
                    guard let self else { return }
                    if command == "rate", let rate = Double(value) {
                        if holdToken != nil || holdLocked || model.hasTemporaryRate { dispatch(.endHold) }
                        model.setRate(rate)
                    } else { model.command(command, parameters: [parameter: .string(value)]) }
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
        guard interaction.panel == .settings else { return }
        updateDrawerValues.forEach { $0() }
        applyOptionPanel(FilmVideoScale.allCases, buttons: &scaleGridButtons, rows: [scaleRowTop, scaleRowBottom], columns: 3,
                         title: { $0.title }, id: { "scale-\($0.rawValue)" }, selected: { scaleMode == $0 }) { [weak self] mode in
            guard let self else { return }
            self.model.setVideoScale(mode); self.showControls()
        }
    }

    private func settingsGridButton(title: String, id: String, action: @escaping () -> Void) -> UIButton {
        let button = FilmPlayerButton(type: .system)
        button.accessibilityIdentifier = "film.player.\(id)"
        button.accessibilityLabel = title
        var configuration = UIButton.Configuration.plain()
        configuration.title = title
        configuration.cornerStyle = .capsule
        configuration.background.strokeWidth = 0
        configuration.contentInsets = .init(top: 0, leading: 4, bottom: 0, trailing: 4)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var next = attributes
            next.font = .systemFont(ofSize: 13, weight: .regular)
            return next
        }
        button.configuration = configuration
        button.configurationUpdateHandler = { button in
            guard var configuration = button.configuration else { return }
            let selected = button.isSelected
            let highlighted = button.isHighlighted
            configuration.background.backgroundColor = selected
                ? UIColor(PageColor(rgb: 0x2E2E2E))
                : UIColor(PageColor(rgb: highlighted ? 0x242424 : 0x1A1A1A))
            configuration.baseForegroundColor = .white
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
        if isViewLoaded {
            renderPlaybackProgress(state: model.mediaState)
            updateControls()
        }
    }

    private func dismissPlayer() {
        guard !dismissing else { return }
        model.media.setShortVideoAspectFit(false)
        resetScreenLock()
        cancelVideoGestures()
        restoreBrightness()
        dismissing = true; cancelAutoHide()
        danmaku.update(model, visible: false)
        model.beginPlayerExit()
        let presenter = presentingViewController
        dismissSelf(animated: false) { [weak self, weak presenter] in
            self?.restoreReturnOrientation(on: presenter)
            self?.notifyDismiss()
        }
    }

    private weak var edgeReturnPresenter: UIViewController?

    private func restoreReturnOrientation(on presenter: UIViewController?) {
        guard let presenter, let returnOrientation else { return }
        presenter.setNeedsUpdateOfSupportedInterfaceOrientations()
        let mask: UIInterfaceOrientationMask
        switch returnOrientation {
        case .portrait: mask = .portrait
        case .portraitUpsideDown: mask = .portraitUpsideDown
        case .landscapeLeft: mask = .landscapeLeft
        case .landscapeRight: mask = .landscapeRight
        default: return
        }
        presenter.viewIfLoaded?.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
    }

    public override func pageDidBecomeInactive() {
        guard !edgeDismissTransition.isTransitioning else { return }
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
        let task = model.beginPlayerExit()
        Task {
            await task?.value
            dismissCallback?()
        }
    }

    private func notifyDismiss() {
        guard !didNotifyDismiss else { return }
        didNotifyDismiss = true
        onDismiss?()
    }

    func row(_ children: [UIView], equal: Bool = false) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: children)
        stack.axis = .horizontal; stack.alignment = .center; stack.spacing = 8
        if equal { stack.distribution = .fillEqually }
        return stack
    }

    func settingRow(_ title: String, _ control: UIView) -> UIStackView {
        let label = UILabel()
        label.text = title; label.textColor = .white; label.font = .systemFont(ofSize: 14, weight: .regular)
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        let stack = row([label, UIView(), control])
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
        if button.selectedValue != value {
            button.selectedValue = value
        }
    }

    private static func equalOptions(_ lhs: [(String, String)], _ rhs: [(String, String)]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    func configure(_ button: UIButton, title: String, id: String, symbol: PageIcon.SystemSymbol? = nil, image: UIImage? = nil, isIconOnly: Bool? = nil, action: @escaping () -> Void) {
        let isIconOnly = isIconOnly ?? (symbol != nil || image != nil)
        let isTextIconOnly = isIconOnly && symbol == nil && image == nil
        button.tintColor = .white
        var configuration = UIButton.Configuration.plain()
        configuration.cornerStyle = .capsule
        configuration.baseForegroundColor = .white
        configuration.contentInsets = isTextIconOnly
            ? .zero
            : .init(top: 0, leading: isIconOnly ? 5 : 10, bottom: 0, trailing: isIconOnly ? 5 : 10)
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
            if button === rateButton { configuration.imagePadding = 4 }
            let width = button.widthAnchor.constraint(equalToConstant: button === rateButton ? 78 : 44)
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
        } else {
            configuration.title = title
            if isIconOnly {
                let width = button.widthAnchor.constraint(equalToConstant: 44)
                width.priority = UILayoutPriority(999)
                width.isActive = true
            }
        }
        button.configuration = configuration
        button.configurationUpdateHandler = { button in
            var configuration = button.configuration!
            let selected = button.isSelected
            let emphasized = button.isHighlighted || selected
            configuration.baseForegroundColor = UIColor.white.withAlphaComponent(button.isEnabled ? 0.92 : 0.38)
            configuration.background.backgroundColor = selected
                ? UIColor(PageTheme.neutralBlackDark.chip)
                : UIColor(white: emphasized ? 0.14 : 0.07, alpha: 1)
            configuration.background.strokeColor = selected
                ? UIColor(PageTheme.neutralBlackDark.border)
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
class FilmPlayerButton: UIButton {
    override var alignmentRectInsets: UIEdgeInsets { .zero }
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -max(0, (44 - bounds.width) / 2), dy: -max(0, (44 - bounds.height) / 2)).contains(point)
    }
}

private final class FilmSeekPreviewCardView: UIView {
    private let hint = UILabel(), clock = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true; isUserInteractionEnabled = false
        layer.cornerRadius = 12; backgroundColor = UIColor(PageTheme.neutralBlackDark.surface)
        hint.font = .systemFont(ofSize: 14)
        clock.font = .monospacedDigitSystemFont(ofSize: 18, weight: .regular)
        for label in [hint, clock] { label.textColor = .white; label.textAlignment = .center }
        let stack = UIStackView(arrangedSubviews: [hint, clock])
        stack.axis = .vertical; stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(time: String, cancelling: Bool) {
        isHidden = false
        hint.text = cancelling ? "松手取消" : "松手跳转"
        clock.text = time
    }
}

final class FilmHoldSpeedCapsuleView: UIView {
    private let hint = UILabel(), rates = UIStackView()
    private var arrows: [UIImageView] = []
    private var labels: [UILabel] = []
    override var isHidden: Bool {
        didSet { if isHidden { stopArrows() } }
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopArrows() }
    }
    private func stopArrows() {
        for arrow in arrows { arrow.layer.removeAnimation(forKey: "speed") }
    }
    private var dismissal: Task<Void, Never>?
    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true; isUserInteractionEnabled = false
        backgroundColor = UIColor(PageColor(rgb: 0x121212, alpha: 224)); layer.cornerRadius = 20
        layer.borderWidth = 1; layer.borderColor = UIColor(PageColor(rgb: 0x2E2E2E)).cgColor
        heightAnchor.constraint(equalToConstant: 40).isActive = true
        hint.isHidden = true
        hint.font = .systemFont(ofSize: 13); hint.textColor = .white; hint.textAlignment = .center
        rates.distribution = .fillEqually; rates.spacing = 8
        for value in ["1.5倍", "2倍", "3倍"] {
            let label = UILabel()
            label.font = .systemFont(ofSize: 16); label.textAlignment = .center
            label.text = value
            let arrow = UIImageView(image: UIImage(systemName: "forward.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 11)))
            arrow.tintColor = .white
            arrow.contentMode = .scaleAspectFit
            arrow.isHidden = true
            let content = UIStackView(arrangedSubviews: [arrow, label])
            content.alignment = .center
            content.spacing = 5
            let pill = UIView()
            pill.layer.cornerRadius = 15
            pill.widthAnchor.constraint(equalToConstant: 68).isActive = true
            pill.heightAnchor.constraint(equalToConstant: 30).isActive = true
            content.translatesAutoresizingMaskIntoConstraints = false
            pill.addSubview(content)
            NSLayoutConstraint.activate([
                content.centerXAnchor.constraint(equalTo: pill.centerXAnchor),
                content.centerYAnchor.constraint(equalTo: pill.centerYAnchor)
            ])
            labels.append(label)
            arrows.append(arrow)
            rates.addArrangedSubview(pill)
        }
        let content = UIStackView(arrangedSubviews: [rates, hint])
        content.axis = .vertical; content.spacing = 5
        addSubview(content); content.translatesAutoresizingMaskIntoConstraints = false
        let rateHeight = rates.heightAnchor.constraint(equalToConstant: 30)
        rateHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            rateHeight,
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(_ choices: [Double], selected: Double, text: String) {
        dismissal?.cancel()
        isHidden = false
        rates.isHidden = choices.isEmpty
        hint.isHidden = !choices.isEmpty
        hint.text = text
        for (i, item) in rates.arrangedSubviews.enumerated() {
            item.isHidden = !choices.indices.contains(i)
            let active = choices.indices.contains(i) && choices[i] == selected
            labels[i].textColor = active ? .white : UIColor.white.withAlphaComponent(0.78)
            item.backgroundColor = active ? UIColor(white: 0.26, alpha: 1) : .clear
            let arrow = arrows[i]
            arrow.isHidden = !active
            if active, arrow.layer.animation(forKey: "speed") == nil {
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 0.35; pulse.toValue = 1
                pulse.duration = 0.38; pulse.repeatCount = .infinity; pulse.autoreverses = true
                arrow.layer.add(pulse, forKey: "speed")
            } else if !active { arrow.layer.removeAnimation(forKey: "speed") }
        }
        if choices.isEmpty {
            dismissal = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.isHidden = true
            }
        }
    }
}

final class FilmHoldLockHintCapsuleView: UIView {
    private let icon = UIImageView(image: PageIcon.system(.lockOpen, pointSize: 13))
    private let label = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        isUserInteractionEnabled = false
        backgroundColor = UIColor(PageColor(rgb: 0x121212, alpha: 224))
        layer.cornerRadius = 18
        layer.borderWidth = 1; layer.borderColor = UIColor(PageColor(rgb: 0x2E2E2E)).cgColor
        let height = heightAnchor.constraint(equalToConstant: 36)
        height.priority = .init(999)
        height.isActive = true
        icon.tintColor = .white
        label.font = .systemFont(ofSize: 13, weight: .regular)
        label.textColor = .white
        let content = UIStackView(arrangedSubviews: [icon, label])
        content.axis = .horizontal; content.spacing = 6; content.alignment = .center
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(locked: Bool, willToggle: Bool) {
        isHidden = false
        let nextLocked = willToggle ? !locked : locked
        icon.image = PageIcon.system(nextLocked ? .lockFill : .lockOpen, pointSize: 13)
        label.text = locked
            ? (willToggle ? "松手取消锁定" : "下滑取消锁定")
            : (willToggle ? "松手锁定倍速" : "上滑锁定倍速")
    }
}

private final class FilmBottomCapsuleStackView: UIStackView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        hitTest(point, with: event) != nil
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, isUserInteractionEnabled, alpha >= 0.01 else { return nil }
        for capsule in arrangedSubviews.reversed() {
            if let hit = capsule.hitTest(capsule.convert(point, from: self), with: event) { return hit }
        }
        return nil
    }
}

private final class FilmSwitchFeedbackCapsuleView: UIView {
    private let label = UILabel()
    private let cancelButton = UIButton(type: .system)
    var onCancel: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        backgroundColor = UIColor(PageColor(rgb: 0x121212, alpha: 224))
        layer.cornerRadius = 18
        layer.borderWidth = 1
        layer.borderColor = UIColor(PageColor(rgb: 0x2E2E2E)).cgColor
        let height = heightAnchor.constraint(equalToConstant: 36)
        height.priority = .init(999)
        height.isActive = true
        label.font = .systemFont(ofSize: 13, weight: .regular)
        label.textColor = .white
        cancelButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .regular)
        cancelButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        cancelButton.setTitle("取消", for: .normal)
        cancelButton.setTitleColor(UIColor(PageColor(rgb: 0x60A5FA)), for: .normal)
        cancelButton.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
        let content = UIStackView(arrangedSubviews: [label, cancelButton])
        content.alignment = .center
        content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String, cancel: Bool) {
        if label.text != text { label.text = text }
        cancelButton.isHidden = !cancel
        isHidden = false
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard !isHidden, !cancelButton.isHidden else { return false }
        return cancelButton.point(inside: cancelButton.convert(point, from: self), with: event)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        self.point(inside: point, with: event) ? cancelButton : nil
    }
}

private final class FilmAdjustmentHUDCapsuleView: UIView {
    private let icon = UIImageView()
    private let track = UIView()
    private let fill = CALayer()
    private let percent = UILabel()
    private var isVolume: Bool?
    private var value: Double = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        alpha = 0
        isUserInteractionEnabled = false
        backgroundColor = UIColor(PageColor(rgb: 0x121212, alpha: 224))
        layer.cornerRadius = 18
        layer.borderWidth = 1
        layer.borderColor = UIColor(PageColor(rgb: 0x2E2E2E)).cgColor
        icon.tintColor = .white
        percent.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        percent.textColor = .white
        percent.textAlignment = .right
        track.backgroundColor = UIColor.white.withAlphaComponent(0.22)
        track.layer.cornerRadius = 2
        fill.backgroundColor = UIColor.white.cgColor
        fill.cornerRadius = 2
        track.layer.addSublayer(fill)
        let content = UIStackView(arrangedSubviews: [icon, track, percent])
        content.alignment = .center
        content.spacing = 8
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 36),
            icon.widthAnchor.constraint(equalToConstant: 20), icon.heightAnchor.constraint(equalToConstant: 20),
            track.widthAnchor.constraint(equalToConstant: 110), track.heightAnchor.constraint(equalToConstant: 4),
            percent.widthAnchor.constraint(greaterThanOrEqualToConstant: 42),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        icon.contentMode = .center
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ value: Double, volume: Bool) {
        if isVolume != volume {
            isVolume = volume
            icon.image = UIImage(systemName: volume ? "speaker.wave.2" : "sun.max",
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .regular))
        }
        self.value = value
        let text = "\(Int((value * 100).rounded()))%"
        if percent.text != text { percent.text = text }
        updateFill()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateFill()
    }

    private func updateFill() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.frame = CGRect(x: 0, y: 0, width: track.bounds.width * CGFloat(value), height: track.bounds.height)
        CATransaction.commit()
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
@MainActor
final class FilmVideoAddressView: UIView {
    var address: String? {
        didSet {
            guard address != oldValue else { return }
            expanded = false
            recalculate()
        }
    }
    var onCopy: (() -> Void)?
    private var expanded = false
    private var measuredWidth: CGFloat = 0
    private var totalLines = 1
    private var renderedLines = 1
    private let canvas = AddressCanvasView()
    private let toggle = UIButton(type: .system)
    private let lineHeight = UIFont.systemFont(ofSize: 14, weight: .regular).lineHeight
    var totalLineCount: Int { totalLines }
    var isTruncated: Bool { totalLines > 2 }
    var isExpanded: Bool { expanded }
    var renderedLineCount: Int { renderedLines }
    var toggleLabel: String? { isTruncated ? (expanded ? "收起" : "更多") : nil }

    override init(frame: CGRect) {
        super.init(frame: frame)
        canvas.onTap = { [weak self] in self?.copyAddress() }
        addSubview(canvas)
        toggle.setTitleColor(UIColor(PageColor(rgb: 0x60A5FA)), for: .normal)
        toggle.titleLabel?.font = .systemFont(ofSize: 13, weight: .regular)
        toggle.contentHorizontalAlignment = .left
        toggle.accessibilityIdentifier = "film.player.info.url.toggle"
        toggle.addTarget(self, action: #selector(toggleExpanded), for: .touchUpInside)
        addSubview(toggle)
        recalculate()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: ceil(CGFloat(renderedLines) * lineHeight + (isTruncated ? 44 : 0)))
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        if abs(measuredWidth - bounds.width) > 0.5 {
            measuredWidth = bounds.width
            recalculate()
        }
        let canvasHeight = CGFloat(renderedLines) * lineHeight
        canvas.frame = CGRect(x: 0, y: 0, width: bounds.width, height: canvasHeight)
        toggle.frame = CGRect(x: 0, y: canvasHeight, width: bounds.width, height: isTruncated ? 44 : 0)
    }
    private func attributed(_ text: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byCharWrapping
        return NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: 14, weight: .regular),
            .foregroundColor: UIColor.white,
            .paragraphStyle: paragraph,
        ])
    }
    private func lineCount(for text: String) -> Int {
        guard measuredWidth > 0 else { return 1 }
        let storage = NSTextStorage(attributedString: attributed(text))
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: measuredWidth, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        var count = 0
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, _, _, _, _ in count += 1 }
        return max(1, count)
    }
    private func collapsedText(_ source: String) -> String {
        let characters = Array(source)
        var low = 0, high = characters.count
        while low < high {
            let mid = (low + high + 1) / 2
            if lineCount(for: String(characters.prefix(mid)) + "…") <= 2 { low = mid } else { high = mid - 1 }
        }
        return String(characters.prefix(low)) + "…"
    }
    private func recalculate() {
        let source = address.flatMap { $0.isEmpty || $0 == "-" ? nil : $0 } ?? "—"
        totalLines = lineCount(for: source)
        if totalLines <= 2 { expanded = false }
        renderedLines = expanded || totalLines <= 2 ? totalLines : 2
        canvas.text = expanded || totalLines <= 2 ? source : collapsedText(source)
        toggle.isHidden = !isTruncated
        toggle.setTitle(toggleLabel, for: .normal)
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }
    func setExpanded(_ value: Bool?) {
        guard isTruncated else { return }
        if let value { expanded = value } else { expanded.toggle() }
        recalculate()
    }
    func copyAddress() -> Bool {
        guard let address, !address.isEmpty, address != "-" else { return false }
        UIPasteboard.general.string = address
        onCopy?()
        return true
    }
    @objc private func toggleExpanded() { setExpanded(nil) }
}

@MainActor
private final class AddressCanvasView: UIView {
    var text = "" { didSet { setNeedsDisplay() } }
    var onTap: (() -> Void)?
    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        clearsContextBeforeDrawing = true
        contentMode = .redraw
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        addGestureRecognizer(tap)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ rect: CGRect) {
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byCharWrapping
        NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: 14, weight: .regular),
            .foregroundColor: UIColor.white,
            .paragraphStyle: paragraph,
        ]).draw(with: bounds, options: [.usesLineFragmentOrigin], context: nil)
    }
    @objc private func tapped() { onTap?() }
}

/// Custom popup menu trigger button tracking selection metadata for video overlay controls.
@MainActor
private final class FilmPlayerMenuButton: FilmPlayerButton {
    var menuTitle: String = ""
    var optionValues: [(String, String)] = []
    var selectedValue: String?
}
#endif
