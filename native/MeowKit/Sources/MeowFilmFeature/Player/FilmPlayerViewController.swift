#if os(iOS)
import UIKit
import Combine
import MeowUI

@MainActor
public protocol FilmPlaybackPage: AnyObject {
    var filmPlaybackModel: FilmPlaybackModel? { get }
}

/// Passive controls over the App's one native video surface.
@MainActor
public final class FilmPlayerViewController: PageViewController, FilmPlaybackPage, UIGestureRecognizerDelegate {
    private let presentationOwner = UUID()
    public var filmPlaybackModel: FilmPlaybackModel? { model }
    public var debugActivePanel: String { isViewLoaded && !settingsPanel.isHidden ? "settings" : isViewLoaded && !infoPanel.isHidden ? "info" : "none" }
    public var debugControlsVisible: Bool { isViewLoaded && top.alpha > 0.01 && !top.isHidden }
    public var debugPanOptionTitles: [String] { pan.optionValues.map(\.1) }
    public var debugQualityOptionTitles: [String] { quality.optionValues.map(\.1) }
    public func debugSetPanel(_ panel: String, open: Bool?) -> Bool {
        guard isViewLoaded else { return false }
        if open == false {
            settingsPanel.isHidden = true; settings.isSelected = false; infoPanel.isHidden = true; infoButton.isSelected = false; showControls(); return true
        }
        switch panel {
        case "none": settingsPanel.isHidden = true; settings.isSelected = false; infoPanel.isHidden = true; infoButton.isSelected = false; showControls(); return true
        case "settings":
            let wantOpen = open ?? settingsPanel.isHidden
            settingsPanel.isHidden = !wantOpen; settings.isSelected = wantOpen
            if wantOpen { infoPanel.isHidden = true; infoButton.isSelected = false }
            if wantOpen { view.layoutIfNeeded() }
            showControls(); return true
        case "info":
            let wantOpen = open ?? infoPanel.isHidden
            infoPanel.isHidden = !wantOpen
            if wantOpen { settingsPanel.isHidden = true; settings.isSelected = false }
            infoButton.isSelected = wantOpen
            updateInfoPanel(); showControls(); return true
        case "pan", "quality":
            let button = panel == "pan" ? pan : quality
            let options = panel == "pan" ? debugPanOptionTitles : debugQualityOptionTitles
            guard button.isEnabled, !options.isEmpty else { return false }
            settingsPanel.isHidden = true; settings.isSelected = false; showControls(); return true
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
    private enum OrientationPreference { case landscape, portrait }
    private var orientationPreference: OrientationPreference = .landscape
    private var isScreenLocked = false
    private var lockedOrientationMask: UIInterfaceOrientationMask?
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
    private let activity = UIActivityIndicatorView(style: .medium)
    private let centralStatus = UIStackView()
    private let play = FilmPlayerButton(type: .system), previous = FilmPlayerButton(type: .system), nextButton = FilmPlayerButton(type: .system)
    private let seek = FilmProgressSlider(), volume = UISlider()
    private let seekTrack = UIView(), bufferedTrackFill = UIView(), seekFill = UIView()
    private let seekThumb = UIView()
    private var seekFillWidth: NSLayoutConstraint!, bufferedFillWidth: NSLayoutConstraint!
    private var seekThumbCenter: NSLayoutConstraint!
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
    private var displayedInfo: [(String, String)] = []
    private var videoView: UIView?
    private var videoSession: UUID?
    var scrubbing = false
    private var scaleMode: FilmVideoScale = .fit
    private var controlsRequested = true
    private var controlsHiddenByTap = false
    var openMenus = Set<ObjectIdentifier>()
    var singleTap: UITapGestureRecognizer!, doubleTap: UITapGestureRecognizer!
    var videoPan: UIPanGestureRecognizer!, hold: UILongPressGestureRecognizer!
    var panInteraction: FilmPlayerPanInteraction?
    var holdToken: UUID?
    private var gestureIdentity: FilmPlayerControlIdentity?
    private var gesturePreferences: FilmPlayerPreferences?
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
    private static let mutedIcon = UIImage(systemName: "speaker.slash.fill")
    private static let soundIcon = UIImage(systemName: "speaker.wave.2.fill")
    private static let standardSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 14, weight: .regular, scale: .medium)
    private static let wideSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .regular, scale: .medium)
    private static let wideSymbols: Set<String> = [
        "info.circle", "pip", "pip.enter", "pip.exit",
        "speaker.wave.2.fill", "speaker.slash.fill",
    ]
    /// Player-scoped dark menu theme seeded from the player's `#22C55E` accent so
    /// `PagePopupMenu` never falls back to a light page palette over black video.
    private static let playerMenuTheme = PageTheme(colors: .custom(0x22C55E), dark: true)
    private static let bottomContentInset: CGFloat = 10

    public init(model: FilmPlaybackModel, themeProvider: any PageThemeProviding) {
        self.model = model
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
        if isScreenLocked { return lockedOrientationMask ?? currentOrientationMask() }
        return orientationPreference == .portrait ? .portrait : .landscape
    }
    var isInteractionLocked: Bool { isScreenLocked }
    public override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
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
        controlsRequested = true
        controlsHiddenByTap = false
        render()
    }

    public override func pageDidBecomeHidden() {
        model.setPresentationVisible(false, owner: presentationOwner)
        resetScreenLock()
        cancelVideoGestures()
        restoreBrightness()
        cancelAutoHide()
        settingsPanel.isHidden = true
        infoPanel.isHidden = true
        settings.isSelected = false
        infoButton.isSelected = false
        PagePopupMenu.dismissActive(animated: false)
        openMenus.removeAll()
    }

    public override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        seek.minimumTrackTintColor = .clear
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.accessibilityIdentifier = "film.player"
        view.backgroundColor = .black
        video.backgroundColor = .black
        video.accessibilityIdentifier = "film.player.video"
        view.addSubview(video); video.pinEdges(to: view)
        activity.color = .white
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
        observeDistinct(model.$snapshot.removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSamePresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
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
            self?.render()
        }
        render()
    }

    private func configureTop() {
        let close = FilmPlayerButton(type: .system)
        configure(close, title: "返回", id: "close", image: PageIcon.image(.back, size: 18)) { [weak self] in self?.dismissPlayer() }
        titleLabel.font = .systemFont(ofSize: 17, weight: .regular)
        titleLabel.textColor = .white; titleLabel.numberOfLines = 1
        titleLabel.accessibilityIdentifier = "film.player.title"
        sourceLabel.font = .systemFont(ofSize: 12, weight: .regular); sourceLabel.textColor = .lightGray
        sourceLabel.numberOfLines = 1; sourceLabel.accessibilityIdentifier = "film.player.source"
        let titles = UIStackView(arrangedSubviews: [titleLabel, sourceLabel])
        titles.axis = .vertical; titles.spacing = 3
        for child in [close, titles] { top.addArrangedSubview(child) }
        configure(infoButton, title: "详细信息", id: "info", symbol: "info.circle") { [weak self] in self?.debugSetPanel("info", open: nil) }
        top.addArrangedSubview(infoButton)
        configureCapsule(top)
        top.spacing = 8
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
        configureSideButton(rotateButton, symbol: "rectangle.portrait.rotate", id: "rotate")
        rotateButton.accessibilityLabel = "旋转屏幕"
        rotateButton.addAction(UIAction { [weak self] _ in
            self?.toggleOrientationPreference()
            self?.showControls()
        }, for: .touchUpInside)
        view.addSubview(rotateButton)
        configureSideButton(lockButton, symbol: "lock.open", id: "lock")
        lockButton.addAction(UIAction { [weak self] _ in self?.toggleScreenLock() }, for: .touchUpInside)
        view.addSubview(lockButton)
        rotateLeading = rotateButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: edgeLeading)
        lockTrailing = lockButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -edgeTrailing)
        NSLayoutConstraint.activate([
            rotateLeading, rotateButton.centerYAnchor.constraint(equalTo: view.centerYAnchor), rotateButton.widthAnchor.constraint(equalToConstant: 44), rotateButton.heightAnchor.constraint(equalToConstant: 44),
            lockTrailing, lockButton.centerYAnchor.constraint(equalTo: view.centerYAnchor), lockButton.widthAnchor.constraint(equalToConstant: 44), lockButton.heightAnchor.constraint(equalToConstant: 44),
        ])
        updateLockButton()
    }

    private func configureSideButton(_ button: FilmPlayerButton, symbol: String, id: String) {
        var configuration = UIButton.Configuration.plain()
        configuration.cornerStyle = .capsule
        configuration.baseForegroundColor = .white
        configuration.contentInsets = .init(top: 0, leading: 0, bottom: 0, trailing: 0)
        configuration.background.backgroundInsets = .init(top: 4, leading: 4, bottom: 4, trailing: 4)
        configuration.background.backgroundColor = UIColor.black.withAlphaComponent(0.42)
        configuration.background.strokeWidth = 1
        configuration.background.strokeColor = UIColor.white.withAlphaComponent(0.10)
        configuration.image = UIImage(systemName: symbol)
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
        topLeading.constant = edgeLeading; bottomLeading.constant = edgeLeading
        topTrailing.constant = -edgeTrailing; bottomTrailing.constant = -edgeTrailing
        topTop.constant = max(8, inset.top)
        bottomBottom.constant = -(landscape ? max(10, inset.bottom - 8) : max(12, inset.bottom))
        if rotateLeading != nil {
            let orientation = view.window?.windowScene?.interfaceOrientation
            let leftCutout = landscape && orientation == .landscapeRight
            let rightCutout = landscape && orientation == .landscapeLeft
            rotateLeading.constant = leftCutout ? max(cornerClearance, inset.left) : edgeLeading
            lockTrailing.constant = -(rightCutout ? max(cornerClearance, inset.right) : edgeTrailing)
        }
    }

    private func currentOrientationMask() -> UIInterfaceOrientationMask {
        return switch view.window?.windowScene?.interfaceOrientation {
        case .portrait: .portrait
        case .portraitUpsideDown: .portraitUpsideDown
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        default: orientationPreference == .portrait ? .portrait : .landscape
        }
    }

    private func requestOrientationUpdate() {
        setNeedsUpdateOfSupportedInterfaceOrientations()
        view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: supportedInterfaceOrientations))
    }

    private func toggleOrientationPreference() {
        orientationPreference = orientationPreference == .landscape ? .portrait : .landscape
        requestOrientationUpdate()
    }

    private func toggleScreenLock() {
        isScreenLocked.toggle()
        lastControlsVisible = nil
        if isScreenLocked {
            lockedOrientationMask = currentOrientationMask()
            settingsPanel.isHidden = true; infoPanel.isHidden = true
            settings.isSelected = false; infoButton.isSelected = false
            PagePopupMenu.dismissActive(animated: false); openMenus.removeAll()
            controlsRequested = false; controlsHiddenByTap = true
            top.alpha = 0; bottom.alpha = 0; topGradientView.alpha = 0; bottomGradientView.alpha = 0; rotateButton.alpha = 0
            top.isUserInteractionEnabled = false; bottom.isUserInteractionEnabled = false; rotateButton.isUserInteractionEnabled = false
            lockButton.alpha = 1; lockButton.isUserInteractionEnabled = true; lockButton.accessibilityElementsHidden = false
            cancelAutoHide(); requestOrientationUpdate(); scheduleLockButtonFade()
        } else {
            lockedOrientationMask = nil; lockFadeTask?.cancel(); lockFadeTask = nil
            lockButton.alpha = 1; lockButton.isUserInteractionEnabled = true; lockButton.accessibilityElementsHidden = false
            controlsRequested = true; controlsHiddenByTap = false
            requestOrientationUpdate(); updateControls()
        }
        updateLockButton()
    }

    private func updateLockButton() {
        let symbol = isScreenLocked ? "lock.fill" : "lock.open"
        lockButton.configuration?.image = UIImage(systemName: symbol)
        lockButton.accessibilityLabel = isScreenLocked ? "解锁屏幕" : "锁定屏幕"
    }

    private func scheduleLockButtonFade() {
        lockFadeTask?.cancel()
        lockFadeTask = Task { [weak self] in
            do { try await ContinuousClock().sleep(for: .milliseconds(2200)) } catch { return }
            guard let self, isScreenLocked else { return }
            UIView.animate(withDuration: 0.25, animations: {
                self.lockButton.alpha = 0
            }, completion: { _ in
                self.lockButton.isUserInteractionEnabled = false
                self.lockButton.accessibilityElementsHidden = true
            })
        }
    }

    func toggleLockButtonVisibility() {
        guard isScreenLocked else { return }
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
        guard isScreenLocked else { return }
        isScreenLocked = false; lockedOrientationMask = nil
        lastControlsVisible = nil
        lockFadeTask?.cancel(); lockFadeTask = nil
        lockButton.alpha = 1; rotateButton.isUserInteractionEnabled = true
        requestOrientationUpdate(); updateLockButton()
    }

    private func configureTransport() {
        configure(previous, title: "上一集", id: "previous", symbol: "backward.end.fill") { [weak model] in model?.send("previous") }
        configure(play, title: "播放", id: "play-pause", image: Self.playIcon) { [weak model] in model?.pauseOrResume() }
        configure(nextButton, title: "下一集", id: "next", symbol: "forward.end.fill") { [weak model] in model?.send("next") }
        configure(sound, title: "音量", id: "volume-menu", symbol: "speaker.wave.2.fill") { [weak self] in
            guard let self else { return }
            infoPanel.isHidden = true; infoButton.isSelected = false
            settingsPanel.isHidden = false; settings.isSelected = true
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
        configureCapsule(transport)
        transport.backgroundColor = .clear; transport.layer.cornerRadius = 0
        transport.accessibilityIdentifier = "film.player.transport-controls"
    }

    private func configureBottom() {
        seek.accessibilityIdentifier = "film.player.seek"; seek.accessibilityLabel = "播放进度"
        seek.minimumValue = 0; seek.maximumValue = 1; seek.isContinuous = true
        seek.isAccessibilityElement = true; seek.accessibilityTraits = .adjustable
        seek.translatesAutoresizingMaskIntoConstraints = false
        seek.minimumTrackTintColor = .clear; seek.maximumTrackTintColor = .clear
        seek.setThumbImage(UIImage(), for: .normal); seek.setThumbImage(UIImage(), for: .highlighted)
        bufferedTrackFill.backgroundColor = UIColor.white.withAlphaComponent(0.60)
        bufferedTrackFill.layer.cornerRadius = 2
        bufferedTrackFill.isUserInteractionEnabled = false
        seekTrack.backgroundColor = UIColor.white.withAlphaComponent(0.25)
        seekTrack.layer.cornerRadius = 2; seekTrack.clipsToBounds = true
        seekTrack.isUserInteractionEnabled = false
        seekFill.backgroundColor = UIColor(red: 255/255, green: 0, blue: 51/255, alpha: 1)
        seekFill.layer.cornerRadius = 2
        seekFill.isUserInteractionEnabled = false
        for child in [seekTrack, seekThumb] {
            child.translatesAutoresizingMaskIntoConstraints = false
            bottom.addSubview(child)
        }
        seekTrack.addSubview(bufferedTrackFill)
        bufferedTrackFill.translatesAutoresizingMaskIntoConstraints = false
        seekTrack.addSubview(seekFill); seekFill.translatesAutoresizingMaskIntoConstraints = false
        seekThumb.backgroundColor = UIColor(red: 255/255, green: 0, blue: 51/255, alpha: 1)
        seekThumb.layer.cornerRadius = 6
        seekThumb.isUserInteractionEnabled = false
        seekFillWidth = seekFill.widthAnchor.constraint(equalToConstant: 0)
        bufferedFillWidth = bufferedTrackFill.widthAnchor.constraint(equalToConstant: 0)
        seekThumbCenter = seekThumb.centerXAnchor.constraint(equalTo: seek.leadingAnchor)
        bottom.addArrangedSubview(seek)
        NSLayoutConstraint.activate([
            seek.heightAnchor.constraint(equalToConstant: 24),
            bufferedTrackFill.leadingAnchor.constraint(equalTo: seekTrack.leadingAnchor),
            bufferedTrackFill.topAnchor.constraint(equalTo: seekTrack.topAnchor),
            bufferedTrackFill.bottomAnchor.constraint(equalTo: seekTrack.bottomAnchor),
            bufferedFillWidth,
            seekTrack.leadingAnchor.constraint(equalTo: seek.leadingAnchor),
            seekTrack.trailingAnchor.constraint(equalTo: seek.trailingAnchor),
            seekTrack.centerYAnchor.constraint(equalTo: seek.centerYAnchor),
            seekTrack.heightAnchor.constraint(equalToConstant: 4),
            seekFill.leadingAnchor.constraint(equalTo: seekTrack.leadingAnchor),
            seekFill.topAnchor.constraint(equalTo: seekTrack.topAnchor),
            seekFill.bottomAnchor.constraint(equalTo: seekTrack.bottomAnchor),
            seekFillWidth,
            seekThumb.widthAnchor.constraint(equalToConstant: 12),
            seekThumb.heightAnchor.constraint(equalToConstant: 12),
            seekThumb.centerYAnchor.constraint(equalTo: seek.centerYAnchor),
            seekThumbCenter,
        ])
        seek.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            sliderIdentity = model.controlIdentity
            scrubbing = sliderIdentity != nil; showControls()
        }, for: .touchDown)
        seek.addAction(UIAction { [weak self] _ in
            guard let self, scrubbing else { return }
            let fraction = CGFloat(seek.value)
            updateSeekVisuals(fraction: fraction)
            position.text = time(Double(seek.value) * model.mediaState.duration)
            showControls()
        }, for: .valueChanged)
        seek.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            scrubbing = false
            if sliderIdentity == model.controlIdentity, sliderIdentity != nil {
                model.seek(to: Double(seek.value) * model.mediaState.duration)
            }
            sliderIdentity = nil; showControls()
        }, for: [.touchUpInside, .touchUpOutside])
        seek.addAction(UIAction { [weak self] _ in
            self?.sliderIdentity = nil; self?.scrubbing = false; self?.showControls()
        }, for: .touchCancel)
        configure(pan, title: "网盘", id: "pan", symbol: nil) {}
        pan.widthAnchor.constraint(lessThanOrEqualToConstant: 110).isActive = true
        pan.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        applyOptionMenu(pan, title: "网盘", values: FilmPanProvider.allCases.map { ($0.rawValue, $0.title) }, command: "pan", parameter: "provider")
        configure(quality, title: "画质", id: "quality", symbol: nil) {}
        quality.widthAnchor.constraint(lessThanOrEqualToConstant: 74).isActive = true
        quality.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        applyOptionMenu(quality, title: "画质", values: FilmResourceQuality.allCases.map { ($0.rawValue, $0.title) }, command: "quality", parameter: "quality")
        configure(change, title: "换源", id: "switch", symbol: nil) { [weak model] in model?.send("switch") }
        configure(block, title: "片源错误", id: "block", symbol: nil) { [weak self] in self?.confirmBlock() }
        configure(skipChapter, title: "跳过片头", id: "skip-chapter", symbol: nil) { [weak model] in model?.skipChapter() }
        skipChapter.isHidden = true
        configure(pip, title: "画中画", id: "pip", symbol: "pip") { [weak model] in
            guard let model else { return }
            if model.mediaState.pictureInPicture { model.stopPictureInPicture() }
            else { model.startPictureInPicture() }
        }
        configure(settings, title: "设置", id: "settings", image: PageIcon.image(.settings, size: 15)) { [weak self] in
            guard let self else { return }
            settingsPanel.isHidden.toggle()
            if !settingsPanel.isHidden { infoPanel.isHidden = true; infoButton.isSelected = false }
            settings.isSelected = !settingsPanel.isHidden
            if !settingsPanel.isHidden { view.layoutIfNeeded() }
        }
        for child in [pan, quality, change, block, pip, settings] { sourceControls.addArrangedSubview(child) }
        configureCapsule(sourceControls)
        sourceControls.backgroundColor = .clear; sourceControls.layer.cornerRadius = 0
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
        let width = transport.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width +
            sourceControls.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width + 12
        updateEdgeInsets()
        let available = view.bounds.width - edgeLeading - edgeTrailing -
            bottom.layoutMargins.left - bottom.layoutMargins.right
        let axis: NSLayoutConstraint.Axis = width <= available ? .horizontal : .vertical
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
        let fraction = CGFloat(seek.value)
        updateSeekVisuals(fraction: fraction)
        bufferedFillWidth.constant = seek.bounds.width * CGFloat(model.mediaState.duration > 0
            ? min(1, model.mediaState.bufferedPosition / model.mediaState.duration) : 0)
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
        configure(shortVideo, title: "短视频", id: "short-video", symbol: nil) { [weak model] in
            guard let model, let snapshot = model.snapshot else { return }
            model.command("shortvideo", parameters: ["enabled": .bool(!snapshot.player.shortVideo)])
        }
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
        heading.text = "详细信息"; heading.font = .systemFont(ofSize: 16, weight: .regular); heading.textColor = .white
        let close = UIButton(type: .system)
        close.setImage(PageIcon.image(.close, size: 13), for: .normal)
        close.tintColor = .white
        close.widthAnchor.constraint(equalToConstant: 44).isActive = true
        close.heightAnchor.constraint(equalToConstant: 44).isActive = true
        close.accessibilityLabel = "关闭"
        close.addAction(UIAction { [weak self] _ in
            self?.infoPanel.isHidden = true; self?.infoButton.isSelected = false; self?.showControls()
        }, for: .touchUpInside)
        let header = UIStackView(arrangedSubviews: [heading, UIView(), close]); header.axis = .horizontal
        infoRows.axis = .vertical; infoRows.spacing = 10
        let content = UIStackView(arrangedSubviews: [header, infoRows]); content.axis = .vertical; content.spacing = 12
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
            infoPanel.topAnchor.constraint(greaterThanOrEqualTo: top.bottomAnchor, constant: 8), infoPanel.widthAnchor.constraint(lessThanOrEqualToConstant: 340), infoPanel.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
        ])
        updateInfoPanel()
    }

    private func updateInfoPanel() {
        let snapshot = model.snapshot
        let current = snapshot?.current
        let workTitle = snapshot?.work.title ?? ""
        let titleText = workTitle.isEmpty ? (current?.title ?? "") : workTitle
        let candidates: [(String, String)] = [
            ("名称", titleText),
            ("站源", current?.siteLabel ?? ""),
            ("网盘", current?.lineLabel ?? ""),
            ("路径", current?.path ?? ""),
            ("文件", current?.fileName ?? ""),
        ]
        let values = candidates.filter { !$0.1.isEmpty }
        if values.count == displayedInfo.count {
            var identical = true
            for index in values.indices {
                if values[index].0 != displayedInfo[index].0 || values[index].1 != displayedInfo[index].1 {
                    identical = false
                    break
                }
            }
            if identical { return }
        }
        displayedInfo = values
        infoRows.arrangedSubviews.forEach { infoRows.removeArrangedSubview($0); $0.removeFromSuperview() }
        for (name, value) in values {
            let label = UILabel()
            label.text = name
            label.font = .systemFont(ofSize: 12, weight: .regular)
            label.textColor = .lightGray
            let text = UITextView()
            text.text = value
            text.font = .systemFont(ofSize: 15, weight: .regular)
            text.textColor = .white
            text.backgroundColor = .clear
            text.isEditable = false
            text.isSelectable = true
            text.isScrollEnabled = false
            text.textContainerInset = .zero
            text.textContainer.lineFragmentPadding = 0
            let row = UIStackView(arrangedSubviews: [label, text])
            row.axis = .vertical
            row.spacing = 3
            infoRows.addArrangedSubview(row)
        }
    }
    private func confirmBlock() {
        guard let snapshot = model.snapshot,
              let occurrenceID = snapshot.current?.occurrenceID else { return }
        let alert = presentPageConfirmation(
            title: "片源错误",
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
        if gestureIdentity != model.controlIdentity ||
            gesturePreferences?.hasSameGestureSettings(as: model.playerPreferences) != true {
            gestureIdentity = model.controlIdentity
            gesturePreferences = model.playerPreferences
            cancelVideoGestures()
        }
        if videoSession != model.sessionID, let surface = model.makeVideoView() {
            videoView?.removeFromSuperview(); videoView = surface; videoSession = model.sessionID
            video.insertSubview(surface, at: 0); surface.pinEdges(to: video)
            model.setVideoScale(scaleMode)
        }
        let state = model.mediaState, snapshot = model.snapshot
        let kind = snapshot?.work.kind
        let nextTitle = model.presentation?.work.title ?? snapshot?.work.title
        if titleLabel.text != nextTitle { titleLabel.text = nextTitle }
        let activeSource = model.executionStage == nil ? nil : snapshot?.current
        let nextSource: String? = if let snap = snapshot, model.executionStage != nil {
            [snap.player.activeSourceLabel, snap.player.activeEpisodeLabel].filter { !$0.isEmpty }.joined(separator: " · ")
        } else {
            nil
        }
        if sourceLabel.text != nextSource { sourceLabel.text = nextSource }
        updateInfoPanel()
        let playing = model.canControlPlayback
        play.isEnabled = playing || model.canStartPlayback || (model.snapshot?.noSources != true && !model.closed)
        let paused = !playing || state.paused
        setImage(paused ? Self.playIcon : Self.pauseIcon, on: play)
        play.accessibilityLabel = paused ? "播放" : "暂停"
        let maxSeek = Float(state.duration)
        seek.maximumValue = 1
        if let preview = panInteraction?.previewPosition {
            let previewValue = Float(state.duration > 0 ? preview / state.duration : 0)
            if seek.value != previewValue { seek.value = previewValue }
            updateSeekVisuals(fraction: CGFloat(previewValue))
        } else if !scrubbing {
            let positionValue = Float(state.duration > 0 ? state.position / state.duration : 0)
            if seek.value != positionValue { seek.value = positionValue }
            updateSeekVisuals(fraction: CGFloat(positionValue))
        }
        bufferedFillWidth.constant = seek.bounds.width * CGFloat(maxSeek > 0 ? min(1, state.bufferedPosition / state.duration) : 0)
        let seekEnabled = playing && state.duration > 0
        if seek.isEnabled != seekEnabled {
            seek.isEnabled = seekEnabled
            if !seekEnabled, scrubbing {
                scrubbing = false
                sliderIdentity = nil
            }
        }
        let positionText = time(panInteraction?.previewPosition ?? (scrubbing ? Double(seek.value) * state.duration : state.position))
        if position.text != positionText { position.text = positionText }
        let durationText = time(state.duration)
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
        pan.isEnabled = playable; quality.isEnabled = playable
        change.isEnabled = playable && snapshot?.player.canSwitchSource == true
        block.isEnabled = playable && snapshot?.player.canBlockSource == true
        let panTitle = (snapshot?.player.activePan).flatMap(FilmPanProvider.init(rawValue:))?.title ??
            activeSource?.provider.flatMap(FilmPanProvider.init(rawValue:))?.title ?? "网盘"
        let qualityTitle = (snapshot?.player.activeQuality).flatMap(FilmResourceQuality.init(rawValue:))?.title ??
            (activeSource?.quality.isEmpty == false ? activeSource!.quality : "画质")
        setTitle(panTitle, on: pan)
        setTitle(qualityTitle, on: quality)
        pan.accessibilityValue = panTitle; quality.accessibilityValue = qualityTitle
        selectMenu(pan, value: snapshot?.player.activePan.isEmpty == false ? snapshot?.player.activePan : activeSource?.provider)
        selectMenu(quality, value: snapshot?.player.activeQuality)
        if let errorMessage = model.playerErrorMessage {
            activity.stopAnimating()
            activity.isHidden = true
            centralStatus.isHidden = false
            if stateLabel.text != errorMessage { stateLabel.text = errorMessage }
            stateLabel.isHidden = false
            stateLabel.textColor = UIColor(red: 254/255, green: 226/255, blue: 226/255, alpha: 250/255)
        } else if let stageTitle = model.playerStatusTitle {
            activity.isHidden = false
            activity.startAnimating()
            centralStatus.isHidden = false
            if stateLabel.text != stageTitle { stateLabel.text = stageTitle }
            stateLabel.isHidden = false
            stateLabel.textColor = UIColor(red: 248/255, green: 250/255, blue: 252/255, alpha: 245/255)
        } else {
            activity.stopAnimating()
            activity.isHidden = true
            centralStatus.isHidden = true
            if stateLabel.text != nil { stateLabel.text = nil }
            stateLabel.isHidden = true
        }
        if keepsControlsVisible && !controlsHiddenByTap { controlsRequested = true }
        updateControls()
    }

    private var keepsControlsVisible: Bool {
        model.mediaState.paused || activity.isAnimating || model.mediaState.occurrenceID == nil ||
            scrubbing || panInteraction != nil || holdToken != nil ||
            hasOpenOverlayPanel || !openMenus.isEmpty || presentedViewController != nil ||
            model.playerErrorMessage != nil ||
            UIAccessibility.isVoiceOverRunning
    }

    func showControls() {
        controlsRequested = true
        controlsHiddenByTap = false
        cancelAutoHide()
        updateControls()
    }

    private func updateControls() {
        let visible = !isScreenLocked && !controlsHiddenByTap && (controlsRequested || keepsControlsVisible)
        skipChapter.isHidden = model.skipSegment == nil || hasOpenOverlayPanel
        let controlsAlpha: CGFloat = visible ? 1 : 0
        if lastControlsVisible != visible {
            UIView.animate(withDuration: 0.22) {
                for overlay in [self.top, self.bottom, self.skipChapter, self.topGradientView, self.bottomGradientView, self.rotateButton] {
                    overlay.alpha = controlsAlpha
                }
                if !self.isScreenLocked { self.lockButton.alpha = controlsAlpha }
            }
        } else if !isScreenLocked, lockButton.alpha != controlsAlpha {
            lockButton.alpha = controlsAlpha
        }
        for overlay in [top, bottom, skipChapter, topGradientView, bottomGradientView, rotateButton] {
            overlay.isUserInteractionEnabled = visible
            overlay.accessibilityElementsHidden = !visible
        }
        if !isScreenLocked {
            lockButton.isUserInteractionEnabled = visible
            lockButton.accessibilityElementsHidden = !visible
        }
        if lastControlsVisible != visible {
            lastControlsVisible = visible
            setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
        if isScreenLocked || keepsControlsVisible || !visible || !isPageVisible {
            cancelAutoHide()
        } else if !hasActiveObservationTask(key: "hideControls") {
            runObservationTask(key: "hideControls") { [weak self] in
                do { try await ContinuousClock().sleep(for: .milliseconds(2200)) } catch { return }
                guard let self, self.isPageVisible, !self.keepsControlsVisible else { return }
                self.controlsRequested = false
                self.updateControls()
            }
        }
    }

    private func cancelAutoHide() { cancelObservationTask(key: "hideControls") }

    @objc func toggleControls() {
        if hasOpenOverlayPanel {
            settingsPanel.isHidden = true; infoPanel.isHidden = true
            settings.isSelected = false; infoButton.isSelected = false
            showControls()
        } else {
            controlsHiddenByTap = top.alpha != 0
            controlsRequested = !controlsHiddenByTap
            cancelAutoHide(); updateControls()
        }
    }

    private func applyOptionMenu(_ button: FilmPlayerMenuButton, title: String, values: [(String, String)], command: String, parameter: String) {
        button.menuTitle = title
        button.optionValues = values
        button.setPageMenu(options: { [weak self, weak button] in
            PagePopupMenu.PresentationOptions(
                preferredAnchorEdge: .above,
                themeOverride: Self.playerMenuTheme,
                onWillOpen: { [weak self, weak button] in
                    guard let self, let button else { return }
                    self.openMenus.insert(ObjectIdentifier(button))
                    button.isSelected = true
                    button.setNeedsUpdateConfiguration()
                    self.showControls()
                },
                onDidClose: { [weak self, weak button] in
                    guard let self, let button else { return }
                    self.openMenus.remove(ObjectIdentifier(button))
                    button.isSelected = false
                    button.setNeedsUpdateConfiguration()
                    self.showControls()
                }
            )
        }) { [weak model, weak button] in
            let current = button?.selectedValue
            return PageMenu(title: title, items: values.map { value, label in
                PageMenuItem(title: label, id: value, isSelected: current == value) {
                    model?.command(command, parameters: [parameter: .string(value)])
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

    private func updateSeekVisuals(fraction: CGFloat) {
        let width = seek.bounds.width
        let thumbCenter = 6 + max(0, width - 12) * fraction
        seekThumbCenter.constant = thumbCenter
        seekFillWidth.constant = fraction <= 0 ? 0 : (fraction >= 1 ? width : thumbCenter)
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
        controlsRequested = true
        controlsHiddenByTap = false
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

    private func time(_ value: Double) -> String {
        let seconds = value.isFinite && value >= 0 ? Int(min(value, Double(Int32.max))) : 0
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) :
            String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func row(_ children: [UIView], equal: Bool = false) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: children)
        stack.axis = .horizontal; stack.alignment = .center; stack.spacing = 8
        if equal { stack.distribution = .fillEqually }
        return stack
    }

    private func configureCapsule(_ stack: UIStackView) {
        stack.axis = .horizontal; stack.alignment = .center; stack.spacing = 4
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = .init(top: 3, leading: 6, bottom: 3, trailing: 6)
        stack.backgroundColor = UIColor(white: 20.0 / 255, alpha: 0.45)
        stack.layer.cornerRadius = 25
        stack.setContentHuggingPriority(.required, for: .horizontal)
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

    private func configure(_ button: UIButton, title: String, id: String, symbol: String? = nil, image: UIImage? = nil, action: @escaping () -> Void) {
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
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true
        } else if let symbol {
            configuration.image = UIImage(systemName: symbol)
            configuration.preferredSymbolConfigurationForImage = Self.wideSymbols.contains(symbol)
                ? Self.wideSymbolConfiguration
                : Self.standardSymbolConfiguration
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true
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
            button.configuration = configuration
        }
        button.accessibilityIdentifier = "film.player.\(id)"; button.accessibilityLabel = title
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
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
private final class FilmProgressSlider: UISlider {
    private var suspendedRecognizers: [UIGestureRecognizer]?
    private var followingTrackTouch: Bool { suspendedRecognizers != nil }

    override var isEnabled: Bool {
        didSet {
            if !isEnabled { cancelTrackTouch() }
        }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        CGRect(x: -8, y: -8, width: bounds.width + 16, height: bounds.height + 8).contains(point)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if !isTracking, let touch = touches.first { beginTrackTouch(at: touch.location(in: self)) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        if let touch = touches.first { moveTrackTouch(to: touch.location(in: self)) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        if let touch = touches.first { endTrackTouch(at: touch.location(in: self)) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        cancelTrackTouch()
    }

    private func beginTrackTouch(at point: CGPoint) {
        guard isEnabled, !followingTrackTouch else { return }
        let recognizers = (gestureRecognizers ?? []).filter(\.isEnabled)
        recognizers.forEach { $0.isEnabled = false }
        suspendedRecognizers = recognizers
        sendActions(for: .touchDown)
        moveTrackTouch(to: point)
    }

    private func moveTrackTouch(to point: CGPoint) {
        guard followingTrackTouch else { return }
        let target = value(at: point.x)
        guard target != value else { return }
        value = target
        sendActions(for: .valueChanged)
    }

    private func endTrackTouch(at point: CGPoint) {
        guard followingTrackTouch else { return }
        moveTrackTouch(to: point)
        stopFollowing()
        sendActions(for: bounds.contains(point) ? .touchUpInside : .touchUpOutside)
    }

    private func cancelTrackTouch() {
        guard followingTrackTouch else { return }
        stopFollowing()
        sendActions(for: .touchCancel)
    }

    private func stopFollowing() {
        suspendedRecognizers?.forEach { $0.isEnabled = true }
        suspendedRecognizers = nil
    }

    private func value(at x: CGFloat) -> Float {
        let fraction = Float(min(1, max(0, (x - 6) / max(1, bounds.width - 12))))
        return minimumValue + fraction * (maximumValue - minimumValue)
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
