#if os(iOS)
import MeowContracts
import MeowMusicPlatform
import UIKit
import MeowUI

/// A distinct player page. Its presentation owner is shared with the dock, not its views.
@MainActor
public final class MusicPlayerViewController: MusicPageViewController {
    public var onDismiss: (() -> Void)?
    public var onPresent: ((MusicPlaybackDestination) -> Void)?
    let presentation: MusicPlayerPresentationController
    private let playerView: MusicFullPlayerView
    private let transition = VerticalPageTransition(edge: .bottom)
    private var closeQueued = false
    private var sourcesQueued = false
    private var finished = false

    public init(presentation: MusicPlayerPresentationController, appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        self.presentation = presentation
        playerView = MusicFullPlayerView(presentation: presentation)
        super.init(appearance: appearance, themeProvider: themeProvider)
        modalPresentationStyle = .custom
        transitioningDelegate = transition
        modalPresentationCapturesStatusBarAppearance = true
        transition.onTransitionEnded = { [weak self] presenting, completed in
            guard let self else { return }
            if !presenting && completed || self.presentingViewController == nil { self.finishDismissal() }
            else {
                if presenting && completed { self.playerView.installRoutePickerIfNeeded() }
                self.drainRequests()
            }
        }
    }

    public override var prefersStatusBarHidden: Bool { false }
    public override var preferredStatusBarStyle: UIStatusBarStyle {
        traitCollection.userInterfaceStyle == .dark ? .lightContent : .darkContent
    }
    public override func loadView() { view = playerView }
    public override var usesPageHeader: Bool { false }
    var isLyricExpanded: Bool { playerView.lyricExpanded }

    func setLyricExpanded(_ expanded: Bool) {
        if playerView.lyricExpanded != expanded {
            playerView.toggleLyrics()
        }
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        transition.installEdgeDismissal(on: self)
        playerView.prioritizeEdgeGesture(transition.edgeGesture)
        playerView.onError = { [weak self] in self?.enqueueError($0) }
        playerView.onClose = { [weak self] in self?.requestClose() }
        playerView.onPresent = { [weak self] destination in self?.onPresent?(destination) }
        playerView.onMore = { [weak self] in self?.showMore() }
        playerView.onFMSettings = { [weak self] in self?.openFMSettings() }
        playerView.onSources = { [weak self] in self?.requestSources() }
    }

    public override func pageDidBecomeActive() { reconcileAccess() }
    public override func pageDidBecomeVisible() {
        playerView.setRendering(isPageRendered)
        reconcileAccess()
        drainRequests()
    }
    public override func pageDidBecomeHidden() { playerView.setRendering(false) }
    public override func pageApplicationWillResignActive() { playerView.setRendering(false) }
    public override func pageApplicationDidBecomeActive() {
        playerView.setRendering(isPageRendered)
        drainRequests()
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !transition.isTransitioning {
            playerView.installRoutePickerIfNeeded()
        }
        drainRequests()
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !transition.isTransitioning && (isBeingDismissed || presentingViewController == nil) { finishDismissal() }
    }

    public override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        transition.cancelInteractiveDismissal()
        super.viewWillTransition(to: size, with: coordinator)
    }

    public func requestSources() {
        guard !finished else { return }
        if isBeingPresented || transition.isTransitioning || !isPageRendered { sourcesQueued = true }
        else { loadSources() }
    }

    private func reconcileAccess() {
        if presentation.playback.isClosed { requestClose() }
    }

    private func requestClose() {
        guard !finished else { return }
        if isBeingPresented || transition.isTransitioning {
            closeQueued = true
            transition.cancelInteractiveDismissal()
            return
        }
        guard !isBeingDismissed else { return }
        if let child = presentedViewController {
            dismissPageModal(child, animated: false) { [weak self] in self?.requestClose() }
            return
        }
        dismissSelf(animated: !UIAccessibility.isReduceMotionEnabled) { [weak self] in self?.finishDismissal() }
    }

    private func drainRequests() {
        guard !finished, !isBeingPresented, !isBeingDismissed, !transition.isTransitioning, isPageRendered else { return }
        if closeQueued { closeQueued = false; requestClose() }
        else if sourcesQueued { sourcesQueued = false; loadSources() }
    }

    private func finishDismissal() {
        guard !finished else { return }
        finished = true
        presentation.setFullPlayerPresented(false)
        onDismiss?()
    }

    private func showMore() {
        guard isPageRendered, presentedViewController == nil else { return }
        let occurrence = presentation.queue.current?.id
        let displayed = presentation.fence, account = presentation.accounts.snapshots
        let theme = PageTheme(colors: appearance.effectivePalette, dark: traitCollection.userInterfaceStyle == .dark)
        let rateItems = [0.5, 0.75, 1, 1.25, 1.5, 2].map { rate in
            PageMenuItem(title: "\(rate)x", isSelected: presentation.playback.transport.preferredRate == rate) { [weak self] in
                guard let self, let attempt = self.presentation.playback.transport.currentAttempt else { return }
                _ = self.presentation.playback.transport.setPreferredRate(rate, attempt: attempt)
            }
        }
        var items: [PageMenuItem] = [PageMenuItem(title: "播放倍速", submenu: PageMenu(title: "播放倍速", items: rateItems))]
        if presentation.queue.preferences.lyricsEnabled {
            items.append(PageMenuItem(title: "更换歌词") { [weak self] in
                guard let self, self.isPageRendered, self.presentedViewController == nil,
                      self.presentation.queue.current?.id == occurrence,
                      self.presentation.accounts.snapshots == account else { return }
                self.presentPageModal(MusicLyricsPickerViewController(
                    presentation: self.presentation, themeProvider: self.themeProvider))
            })
        }
        let sourceAttempt = presentation.playback.activeNativeAttemptID
        if presentation.sourceSession.canRejectCurrentSource {
            items.append(PageMenuItem(title: "错源", isDestructive: true) { [weak self] in
                self?.runPageTask(key: "rejectSource") { [weak self] in
                    guard let self, self.presentation.queue.current?.id == occurrence,
                          self.presentation.playback.activeNativeAttemptID == sourceAttempt,
                          !self.presentation.playback.isClosed else { return }
                    do { try await self.presentation.sourceSession.rejectCurrentSource() } catch {}
                }
            })
        }
        if presentation.queue.isFMActive {
            items.append(PageMenuItem(title: "私人漫游模式") { [weak self] in
                guard let self, self.presentation.fence == displayed,
                      self.presentation.accounts.snapshots == account else { return }
                self.openFMSettings()
            })
        }
        PagePopupMenu.show(PageMenu(items: items), from: playerView.moreAnchor, theme: theme)
    }

    private func loadSources() {
        guard let song = presentation.metadata.track, isPageRendered, presentedViewController == nil else { return }
        presentPageModal(MusicSourcesViewController(
            resolver: presentation.sourceSession.resolver, exclusions: presentation.sourceSession.exclusions,
            sourceSession: presentation.sourceSession, queue: presentation.queue, accounts: presentation.accounts,
            tracks: [song], appearance: appearance, themeProvider: themeProvider
        ))
    }

    private func openFMSettings() {
        guard presentation.queue.isFMActive, !presentation.playback.isClosed, isPageRendered, presentedViewController == nil else { return }
        let page = MusicFMSettingsViewController(queue: presentation.queue, accounts: presentation.accounts, themeProvider: themeProvider)
        presentPageModal(page, animated: !UIAccessibility.isReduceMotionEnabled)
    }
}
#endif
