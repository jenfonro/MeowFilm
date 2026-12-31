#if os(iOS)
import MeowContracts
import MeowMusicPlatform
import UIKit
import Combine
import MeowUI

/// Shared control implementation, with one instance in each presentation.
@MainActor
final class MusicPlaybackControlsView: UIView {
    enum Layout { case compact, card, full }
    private struct FullLayoutMetrics {
        let actionsHeight: CGFloat
        let actionProgressGap: CGFloat
        let timeControlsGap: CGFloat
        let transportHeight: CGFloat
        let bottomSpace: CGFloat

        var fixedHeight: CGFloat {
            actionsHeight + actionProgressGap + 44 + 6 + 16 + timeControlsGap +
                transportHeight + bottomSpace
        }
    }

    private static let queueReceiveAnimationKey = "music.queue.receive"
    var onPresent: ((MusicPlaybackDestination) -> Void)?
    var onMore: (() -> Void)?
    var onFMSettings: (() -> Void)?
    var onSources: (() -> Void)?
    var onCollapse: (() -> Void)?
    private let presentation: MusicPlayerPresentationController
    private let title = LoopingTextView()
    private let cardTitle = LoopingTextView()
    private var titleSwipeStorage: MusicMiniPlayerTitleSwipeView?
    var titleSwipe: MusicMiniPlayerTitleSwipeView {
        if let existing = titleSwipeStorage { return existing }
        let created = MusicMiniPlayerTitleSwipeView(title: title)
        titleSwipeStorage = created
        return created
    }
    private let artist = UILabel(), lyricPreview = UILabel()
    private let elapsed = UILabel(), durationLabel = UILabel()
    private let play = UIButton(type: .system), queue = UIButton(type: .system)
    private let compactPlay = UIButton(type: .system), compactQueue = UIButton(type: .system)
    private let playSpinner = UIActivityIndicatorView(style: .medium)
    private let compactPlaySpinner = UIActivityIndicatorView(style: .medium)
    private let previous = UIButton(type: .system), nextButton = UIButton(type: .system)
    private let favorite = UIButton(type: .system), mode = UIButton(type: .system)
    private let more = UIButton(type: .system), quality = UIButton(type: .system)
    private let collapse = UIButton(type: .system)
    private let progress = PlaybackScrubSlider()
    private let compactTrack = CAShapeLayer(), compactProgress = CAShapeLayer()
    private let playOutline = CAShapeLayer()
    private var subscriptions: [AnyCancellable] = []
    private var queueSongs: [String: MusicSong] = [:]
    private var scrubFence: MusicReferencePlayerFence?
    private var rendering = false
    private var layout: Layout
    private var fullViewportHeight: CGFloat?
    private var fullSafeHeight: CGFloat?
    private var compactTitleFont = UIFont.systemFont(ofSize: 14)
    private var cardTitleFont = UIFont.systemFont(ofSize: 16)
    private var titleFont = UIFont.systemFont(ofSize: 14)
    private var displayedTheme: PageTheme?
    private struct ModeMenuState: Equatable {
        let occurrence: String?
        let access: [MusicAccountPlatform: MusicAccountSnapshot]
        let settingsRevision: Int
        let similarID: UUID?
        let recommendationID: UUID?
        let fmID: UUID?
        let presentation: MusicPlaybackModePresentation
        let source: String
        let activeSource: Bool
        let heartbeat: Bool
        let canHeartbeat: Bool
        let canRecommend: Bool
        let canReturn: Bool
        let loading: Bool
        let canRetry: Bool
        let errorID: UUID?
        let available: Bool
    }
    private var displayedMode: ModeMenuState?
    private struct QualityMenuState: Equatable {
        let occurrence: String?
        let activeQuality: String?
        let enabledQualities: [String]
    }
    private var displayedQualityMenu: QualityMenuState?
    var moreAnchor: UIView { more }
    var miniLayout: MusicMiniPlayerLayout {
        .init(compactTitleLineHeight: Double(compactTitleFont.lineHeight),
              titleLineHeight: Double(cardTitleFont.lineHeight), artistLineHeight: Double(artist.font.lineHeight),
              lyricLineHeight: Double(lyricPreview.font.lineHeight + 4))
    }
    var fullHeight: CGFloat {
        fullLayoutMetrics.fixedHeight + max(0, titleFont.lineHeight - 23) +
            max(0, artist.font.lineHeight - 18)
    }

    init(presentation: MusicPlayerPresentationController, layout: Layout) {
        self.presentation = presentation
        self.layout = layout
        super.init(frame: .zero)
        for item in [artist, lyricPreview, elapsed, durationLabel, progress,
                     play, queue, compactPlay, compactQueue, previous, nextButton, favorite, mode,
                     more, quality, collapse] {
            addSubview(item)
        }
        for (button, spinner) in [(play, playSpinner), (compactPlay, compactPlaySpinner)] {
            spinner.isUserInteractionEnabled = false
            spinner.hidesWhenStopped = true
            spinner.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: button.centerYAnchor)
            ])
        }
        if layout == .full { addSubview(title) }
        else { addSubview(titleSwipe); addSubview(cardTitle) }
        for ring in [compactTrack, compactProgress, playOutline] {
            ring.fillColor = UIColor.clear.cgColor
            ring.lineCap = .round
        }
        for ring in [compactTrack, compactProgress] { compactPlay.layer.insertSublayer(ring, at: 0) }
        play.layer.insertSublayer(playOutline, at: 0)
        compactTrack.name = "play.progress.track"
        compactProgress.name = "play.progress.played"
        compactProgress.strokeEnd = 0
        playOutline.name = "play.outline"
        title.isUserInteractionEnabled = false
        cardTitle.isUserInteractionEnabled = false
        elapsed.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        durationLabel.font = elapsed.font
        durationLabel.textAlignment = .right
        quality.titleLabel?.font = .systemFont(ofSize: 12)
        quality.accessibilityIdentifier = "music.player.source"
        quality.accessibilityLabel = "切换音源与音质"
        progress.accessibilityLabel = "播放进度"
        for (button, kind, label) in [
            (play, PageIcon.Kind.play, "播放或暂停"), (queue, .queue, "播放队列"),
            (compactPlay, .play, "播放或暂停"), (compactQueue, .queue, "播放队列"),
            (previous, .previous, "上一首"), (nextButton, .next, "下一首"),
            (favorite, .heart, "收藏"), (more, .more, "更多")
        ] {
            button.setImage(PageIcon.image(kind, size: PageIconMetrics.Size.list), for: .normal)
            button.accessibilityLabel = label
        }
        compactQueue.setImage(PageIcon.image(.queue, size: 24), for: .normal)
        mode.accessibilityLabel = "播放模式"
        let prefix = layout == .full ? "music.player" : "music.miniPlayer"
        play.accessibilityIdentifier = layout == .full ? "\(prefix).play" : "\(prefix).card.play"
        queue.accessibilityIdentifier = layout == .full ? "\(prefix).queue" : "\(prefix).card.queue"
        compactPlay.accessibilityIdentifier = "music.miniPlayer.play"
        compactQueue.accessibilityIdentifier = "music.miniPlayer.queue"
        previous.accessibilityIdentifier = "\(prefix).previous"
        nextButton.accessibilityIdentifier = "\(prefix).next"
        favorite.accessibilityIdentifier = "\(prefix).favorite"
        progress.accessibilityIdentifier = "\(prefix).progress"
        if layout == .full {
            mode.accessibilityIdentifier = "music.player.mode"
            more.accessibilityIdentifier = "music.player.more"
            quality.accessibilityIdentifier = "music.player.quality"
        }
        collapse.setImage(PageIcon.image(.down, size: PageIconMetrics.Size.pageHeader), for: .normal)
        collapse.accessibilityLabel = "收起播放器"
        collapse.accessibilityIdentifier = "music.miniPlayer.collapse"
        collapse.addAction(UIAction { [weak self] _ in self?.onCollapse?() }, for: .touchUpInside)
        for button in [play, compactPlay] {
            button.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                let playback = self.presentation.playback
                guard !playback.isClosed, !playback.isClosing else { return }
                self.presentation.holdDock()
                Task {
                    do { try await playback.togglePlayback() }
                    catch { playback.report(error) }
                }
            }, for: .touchUpInside)
        }
        previous.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.presentation.holdDock()
            self.presentation.playback.requestPrevious()
        }, for: .touchUpInside)
        nextButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.presentation.holdDock()
            self.presentation.playback.requestNext()
        }, for: .touchUpInside)
        favorite.addAction(UIAction { [weak self] _ in
            self?.perform { presentation in
                guard let song = presentation.metadata.track else { return }
                try await presentation.library.toggleFavorite(song)
            }
        }, for: .touchUpInside)
        for button in [queue, compactQueue] {
            button.addAction(UIAction { [weak self] _ in self?.onPresent?(.queue) }, for: .touchUpInside)
        }
        more.addAction(UIAction { [weak self] _ in self?.onMore?() }, for: .touchUpInside)
        progress.onBegin = { [weak self] in
            guard let self else { return }
            self.presentation.holdDock(); self.scrubFence = self.presentation.fence
        }
        progress.onMove = { [weak self] value, _ in
            guard let self, self.scrubFence?.admits(self.presentation.fence, permitted: self.rendering) == true else { return }
            self.elapsed.text = MusicMiniPlayerText.time(value)
        }
        progress.onFinish = { [weak self] result in
            guard let self else { return }
            if result == nil { self.cancelSeek() } else { self.finishSeek() }
        }
        subscriptions = [
            presentation.playback.$wantsPlay.receive(on: RunLoop.main).sink { [weak self] _ in self?.updatePlayback() },
            presentation.queue.$isChangingQueue.receive(on: RunLoop.main).sink { [weak self] _ in self?.updatePlayback() },
            presentation.playback.$phase.receive(on: RunLoop.main).sink { [weak self] _ in self?.updatePlayback() },
            presentation.queue.$queueState.receive(on: RunLoop.main).sink { [weak self] _ in
                self?.readQueueSongs()
                self?.updatePlayback()
            },
            presentation.queue.$preferences.receive(on: RunLoop.main).sink { [weak self] _ in self?.updatePlayback() },
            presentation.queue.$similarMode.receive(on: RunLoop.main).sink { [weak self] _ in self?.updatePlayback() },
            presentation.queue.$queueRecommendations.receive(on: RunLoop.main).sink { [weak self] _ in self?.updatePlayback() },
            presentation.queue.$fmPlayback.receive(on: RunLoop.main).sink { [weak self] _ in self?.updatePlayback() },
            presentation.playback.$isNavigating.receive(on: RunLoop.main).sink { [weak self] _ in self?.updatePlayback() },
            presentation.sourceSession.$isResolving.receive(on: RunLoop.main).sink { [weak self] _ in self?.updatePlayback() },
            presentation.playback.$activeAttemptID.receive(on: RunLoop.main).sink { [weak self] _ in self?.updatePlayback() },
            presentation.playback.$activeAudioDelivery.receive(on: RunLoop.main).sink { [weak self] _ in self?.updatePlayback() },
            presentation.playback.$restoredAudioDelivery.receive(on: RunLoop.main).sink { [weak self] _ in self?.updatePlayback() },
            presentation.metadata.$track.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateMetadata() },
            presentation.metadata.$currentLyrics.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateClock() },
            presentation.metadata.$chorus.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateClock() },
            presentation.library.$favoriteSongIDs.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateFavorite() },
            presentation.appearance.$effectivePalette.receive(on: RunLoop.main).sink { [weak self] _ in self?.applyTheme() },
            presentation.playback.clock.$buffers.receive(on: RunLoop.main).sink { [weak self] _ in
                if self?.rendering == true { self?.updateClock() }
            },
            presentation.playback.clock.$duration.receive(on: RunLoop.main).sink { [weak self] _ in
                if self?.rendering == true { self?.updateClock() }
            },
            presentation.playback.clock.$position.receive(on: RunLoop.main).sink { [weak self] _ in
                if self?.rendering == true { self?.updateClock() }
            }
        ]
        setLayout(layout, compatibleWith: traitCollection)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: MusicPlaybackControlsView, _: UITraitCollection) in
            view.applyTheme()
        }
        applyTheme()
    }

    private var currentTheme: PageTheme {
        presentation.controlTheme(dark: traitCollection.userInterfaceStyle == .dark)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var compactChromeViews: [UIView] {
        (titleSwipeStorage.map { [$0] } ?? []) + [compactPlay, compactQueue]
    }
    private var cardChromeViews: [UIView] {
        [cardTitle, artist, lyricPreview, collapse, progress, elapsed, durationLabel,
         favorite, previous, play, nextButton, queue]
    }

    func setMiniChromeAlpha(compact: CGFloat? = nil, card: CGFloat? = nil) {
        if let compact { for item in compactChromeViews { item.alpha = compact } }
        if let card { for item in cardChromeViews { item.alpha = card } }
    }

    func setLayout(_ layout: Layout, compatibleWith traits: UITraitCollection, updateAlpha: Bool = true) {
        if layout == .full {
            if let swipe = titleSwipeStorage {
                swipe.cancel()
                swipe.removeFromSuperview()
            }
            cardTitle.removeFromSuperview()
            if title.superview !== self { addSubview(title) }
            setVisible(title, true, updateAlpha: true)
        } else {
            titleSwipe.attachTitle()
            if titleSwipe.superview !== self { addSubview(titleSwipe) }
            if cardTitle.superview !== self { addSubview(cardTitle) }
        }
        self.layout = layout
        updateFonts(compatibleWith: traits)
        if layout == .compact { scrubFence = nil }
        for item in [artist, progress, elapsed, durationLabel, play, queue, previous, nextButton, favorite] {
            setVisible(item, layout != .compact, updateAlpha: updateAlpha || layout == .full)
        }
        for item in compactChromeViews {
            setVisible(item, layout == .compact, updateAlpha: updateAlpha || layout == .full)
        }
        for item in [cardTitle, lyricPreview, collapse] {
            setVisible(item, layout == .card, updateAlpha: updateAlpha || layout == .full)
        }
        for item in [mode, more, quality] { setVisible(item, layout == .full) }
        for (button, kind, size) in [
            (previous, PageIcon.Kind.previous, layout == .full ? CGFloat(25) : 26),
            (nextButton, PageIcon.Kind.next, layout == .full ? CGFloat(25) : 26),
            (queue, PageIcon.Kind.queue, layout == .full ? CGFloat(24) : 26),
            (compactQueue, PageIcon.Kind.queue, CGFloat(24))
        ] {
            button.setImage(PageIcon.image(kind, size: size), for: .normal)
        }
        applyControlStyle()
        updatePlayback()
        updateMetadata()
        setNeedsLayout()
    }

    var activeQueueButton: UIButton? {
        guard rendering, layout != .full else { return nil }
        let button = layout == .compact ? compactQueue : queue
        guard button.window != nil, !button.isHidden, button.alpha > 0.01,
              button.bounds.width > 0, button.bounds.height > 0 else { return nil }
        return button
    }

    func playQueueReceiveFeedback() {
        guard let button = activeQueueButton else { return }
        button.layer.removeAnimation(forKey: Self.queueReceiveAnimationKey)
        if UIAccessibility.isReduceMotionEnabled {
            let pulse = CAKeyframeAnimation(keyPath: "opacity")
            pulse.values = [1.0, 0.45, 1.0]
            pulse.keyTimes = [0.0, 0.5, 1.0]
            pulse.duration = 0.22
            pulse.isRemovedOnCompletion = true
            pulse.fillMode = .removed
            button.layer.add(pulse, forKey: Self.queueReceiveAnimationKey)
            return
        }
        let keyTimes: [NSNumber] = [0.0, 0.22, 0.48, 0.72, 0.88, 1.0]
        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [1.0, 1.24, 0.90, 1.07, 0.98, 1.0]
        scale.keyTimes = keyTimes
        let rotation = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        rotation.values = [0.0, -0.14, 0.11, -0.05, 0.02, 0.0]
        rotation.keyTimes = keyTimes
        let group = CAAnimationGroup()
        group.animations = [scale, rotation]
        group.duration = 0.34
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = true
        group.fillMode = .removed
        button.layer.add(group, forKey: Self.queueReceiveAnimationKey)
    }

    func setRendering(_ rendering: Bool) {
        guard self.rendering != rendering else { return }
        self.rendering = rendering
        if rendering { readQueueSongs() }
        if !rendering {
            cancelSeek()
            PagePopupMenu.dismissActive(animated: false)
            compactQueue.layer.removeAnimation(forKey: Self.queueReceiveAnimationKey)
            queue.layer.removeAnimation(forKey: Self.queueReceiveAnimationKey)
        }
        configureTitle()
        updateClock()
        updatePlayback()
    }

    func beginTitleSwipe(previous: MusicQueueEntry?, next: MusicQueueEntry?) {
        configureTitle(suspending: true)
        titleSwipe.begin(current: swipeText(presentation.metadata.track),
                         previous: previous.map { swipeText(song(for: $0)) },
                         next: next.map { swipeText(song(for: $0)) } ??
                            (presentation.playback.canNext ? swipeText(nil, fallback: "下一首") : nil))
    }

    func updateIncomingTitle(_ entry: MusicQueueEntry, direction: MusicDirection) {
        readQueueSongs()
        titleSwipe.updateIncoming(swipeText(song(for: entry)), direction: direction)
    }

    func endTitleSwipe() {
        titleSwipe.cancel()
        configureTitle()
    }

    func setFullViewport(viewportHeight: CGFloat, safeHeight: CGFloat) {
        guard layout == .full else { return }
        let viewportHeight = max(0, viewportHeight)
        let safeHeight = max(0, safeHeight)
        guard fullViewportHeight != viewportHeight || fullSafeHeight != safeHeight else { return }
        fullViewportHeight = viewportHeight
        fullSafeHeight = safeHeight
        setNeedsLayout()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return layout != .full && hit === self ? nil : hit
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width, height = bounds.height
        if layout == .full {
            let metrics = fullLayoutMetrics
            let inset = width * 0.068
            let actionHeight = metrics.actionsHeight + max(0, titleFont.lineHeight - 23) +
                max(0, artist.font.lineHeight - 18)
            more.frame = CGRect(x: width - inset - 44, y: 0, width: 44, height: metrics.actionsHeight)
            favorite.frame = CGRect(x: more.frame.minX - 44, y: 0,
                                    width: 44, height: metrics.actionsHeight)
            let copyWidth = max(0, favorite.frame.minX - inset - 6)
            title.frame = CGRect(x: inset + 4, y: 0, width: max(0, copyWidth - 4),
                                 height: max(23, titleFont.lineHeight))
            let copyGap: CGFloat = metrics.actionsHeight == 44 ? 3 : 4
            artist.frame = CGRect(x: title.frame.minX, y: title.frame.maxY + copyGap,
                                  width: title.frame.width, height: max(18, artist.font.lineHeight))
            progress.frame = CGRect(x: inset, y: actionHeight + metrics.actionProgressGap,
                                    width: max(0, width - inset * 2), height: 44)
            let timeY = progress.frame.maxY + 6
            elapsed.frame = CGRect(x: inset + 4, y: timeY, width: 80, height: 16)
            durationLabel.frame = CGRect(x: width - inset - 84, y: timeY, width: 80, height: 16)
            quality.frame = CGRect(x: width / 2 - 70, y: timeY - 6, width: 140, height: 28)
            let transportY = timeY + 16 + metrics.timeControlsGap
            let cellWidth = width / 5
            for (index, button) in [mode, previous, play, nextButton, queue].enumerated() {
                button.frame = CGRect(x: CGFloat(index) * cellWidth, y: transportY,
                                      width: cellWidth, height: metrics.transportHeight)
            }
            layoutPlayRing()
            return
        }
        let metrics = miniLayout
        let compactHeight = CGFloat(metrics.compactHeight)
        let compactTop = height - compactHeight
        let compactCopyWidth = max(0, width - 62 - 96)
        titleSwipe.frame = CGRect(
            x: 62,
            y: compactTop + (compactHeight - compactTitleFont.lineHeight) / 2,
            width: compactCopyWidth,
            height: compactTitleFont.lineHeight
        )
        let cardCopyWidth = max(0, width - 112 - 16)
        cardTitle.frame = CGRect(x: 112, y: 16, width: max(0, cardCopyWidth - 40), height: cardTitleFont.lineHeight)
        artist.frame = CGRect(x: 112, y: cardTitle.frame.maxY + 6,
                              width: cardTitle.frame.width, height: artist.font.lineHeight)
        lyricPreview.frame = CGRect(x: 112, y: artist.frame.maxY + 8,
                                    width: cardCopyWidth, height: lyricPreview.font.lineHeight + 4)
        collapse.frame = CGRect(x: width - 56, y: 6, width: 44, height: 44)
        let seekTop = CGFloat(metrics.seekTop)
        progress.frame = CGRect(x: 16, y: seekTop, width: max(0, width - 32), height: 28)
        elapsed.frame = CGRect(x: 16, y: seekTop + 28, width: 80, height: 18)
        durationLabel.frame = CGRect(x: width - 96, y: seekTop + 28, width: 80, height: 18)
        let frame = metrics.compactControlFrame(width: Double(width))
            .offsetBy(dx: 0, dy: compactTop)
        compactPlay.frame = CGRect(x: frame.minX, y: frame.minY, width: 44, height: 44)
        compactQueue.frame = CGRect(x: frame.minX + 44, y: frame.minY, width: 44, height: 44)
        // Transport follows the same moving top edge as metadata and progress.
        let controlsTop = CGFloat(metrics.controlsTop)
        let cellWidth = max(0, width - 32) / 5
        for (index, button) in [favorite, previous, play, nextButton, queue].enumerated() {
            button.frame = CGRect(x: 16 + CGFloat(index) * cellWidth, y: controlsTop,
                                  width: cellWidth, height: 56)
        }
        layoutPlayRing()
    }

    private var fullLayoutMetrics: FullLayoutMetrics {
        guard let fullViewportHeight, let fullSafeHeight else {
            return FullLayoutMetrics(actionsHeight: 48, actionProgressGap: 8,
                                     timeControlsGap: 20, transportHeight: 56, bottomSpace: 18)
        }
        if fullViewportHeight <= 480 {
            return FullLayoutMetrics(actionsHeight: 44, actionProgressGap: 0,
                                     timeControlsGap: 5, transportHeight: 48, bottomSpace: 8)
        }
        if fullViewportHeight <= 650 {
            return FullLayoutMetrics(actionsHeight: 48, actionProgressGap: 8,
                                     timeControlsGap: 10, transportHeight: 52, bottomSpace: 14)
        }
        return FullLayoutMetrics(actionsHeight: 48, actionProgressGap: fullSafeHeight * 0.0225,
                                 timeControlsGap: fullSafeHeight * 0.027,
                                 transportHeight: 56, bottomSpace: fullSafeHeight * 0.027)
    }

    private func setVisible(_ view: UIView, _ visible: Bool, updateAlpha: Bool = true) {
        if updateAlpha { view.alpha = visible ? 1 : 0 }
        view.isUserInteractionEnabled = visible
        view.accessibilityElementsHidden = !visible
    }

    private var isPlaybackLoading: Bool {
        let playback = presentation.playback
        if presentation.sourceSession.isResolving { return true }
        guard playback.wantsPlayback else { return false }
        return playback.phase == .preparing
            || playback.phase == .buffering
            || playback.isNavigating
            || (playback.phase == .idle && presentation.queue.isChangingQueue)
    }

    private func updatePlayback() {
        let open = !presentation.playback.isClosed
        if scrubFence?.admits(presentation.fence, permitted: open) == false { cancelSeek() }
        let playing = presentation.playback.phase == .playing || (presentation.playback.phase == .buffering && presentation.playback.wantsPlayback)
        let playKind: PageIcon.Kind = layout == .full
            ? (playing ? .pause : .play) : (playing ? .pause : .play)
        let loading = isPlaybackLoading && rendering
        play.setImage(loading ? nil : PageIcon.image(playKind, size: layout == .full ? 34 : PageIconMetrics.Size.hero), for: .normal)
        compactPlay.setImage(loading ? nil : PageIcon.image(playing ? .pause : .play, size: PageIconMetrics.Size.list), for: .normal)
        if loading && layout == .compact {
            compactPlaySpinner.startAnimating()
        } else {
            compactPlaySpinner.stopAnimating()
        }
        if loading && layout != .compact {
            playSpinner.startAnimating()
        } else {
            playSpinner.stopAnimating()
        }
        play.isEnabled = open
        compactPlay.isEnabled = open
        previous.isEnabled = presentation.playback.canPrevious
        nextButton.isEnabled = presentation.playback.canNext
        queue.isEnabled = open
        compactQueue.isEnabled = open
        progress.isEnabled = open && presentation.playback.activeNativeAttemptID != nil
        let playback = presentation.playback
        let sourceSession = presentation.sourceSession
        let currentTrack = presentation.queue.current != nil
        quality.isEnabled = open && currentTrack && !sourceSession.isResolving
        updateMode()
        let qualityName: String
        if sourceSession.isResolving {
            qualityName = "匹配中"
        } else {
            let delivery = playback.activeAudioDelivery ?? playback.restoredAudioDelivery
            qualityName = delivery.map { MusicQualityPolicy.group($0.quality) == "spatial" ? "空间" : MusicQualityLabel.name($0.quality) } ?? "暂无音源"
        }
        let showQuality = layout == .full && currentTrack
        quality.setTitle(qualityName, for: .normal)
        quality.alpha = showQuality ? 1 : 0
        quality.accessibilityElementsHidden = !showQuality
        quality.isUserInteractionEnabled = showQuality
        let occurrence = presentation.queue.current?.id
        let enabled = MusicQualityPolicy.ordered(presentation.queue.preferences, automatic: false)
        let qualityState = QualityMenuState(occurrence: occurrence,
            activeQuality: (playback.activeAudioDelivery ?? playback.restoredAudioDelivery)?.quality, enabledQualities: enabled)
        if layout == .full, displayedQualityMenu != qualityState {
            displayedQualityMenu = qualityState
            func qualityItem(_ value: String) -> PageMenuItem {
                PageMenuItem(
                    title: MusicQualityLabel.name(value),
                    id: "quality.\(value)",
                    isSelected: (playback.activeAudioDelivery ?? playback.restoredAudioDelivery)?.quality == value
                ) { [weak self] in
                    self?.perform { presentation in
                        guard presentation.queue.current?.id == occurrence else { return }
                        do { try await presentation.sourceSession.switchQuality(value) } catch {}
                    }
                }
            }
            let spatial = enabled.filter { MusicQualityPolicy.group($0) == "spatial" }
            let regular = enabled.filter { MusicQualityPolicy.group($0) != "spatial" }.map(qualityItem)
            var sections: [PageMenuSection] = [
                PageMenuSection(items: [
                    PageMenuItem(title: "查看更多", icon: PageIcon.image(.list, size: PageIconMetrics.Size.menu), id: "quality.more") { [weak self] in self?.onSources?() }
                ]),
                PageMenuSection(items: regular)
            ]
            if !spatial.isEmpty {
                sections.append(PageMenuSection(items: [
                    PageMenuItem(title: "空间", id: "quality.spatial", submenu: PageMenu(title: "空间", items: spatial.map(qualityItem)))
                ]))
            }
            quality.setPageMenu(PageMenu(sections: sections))
        }
        quality.accessibilityValue = playback.candidate.map { $0.isCachedAudio ? "本机缓存" : "网络音源" } ?? "未选择音源"
        updateFavorite()
        updateClock()
    }

    private var modeMenuState: ModeMenuState {
        let queue = self.presentation.queue, similar = self.presentation.queue.similarMode, recommendations = self.presentation.queue.queueRecommendations
        let radio = queue.fmPlayback
        let fence = presentation.fence
        return ModeMenuState(occurrence: fence.occurrence, access: fence.access, settingsRevision: fence.settingsRevision,
            similarID: similar?.id, recommendationID: recommendations?.id, fmID: radio?.id,
            presentation: .init(mode: queue.preferences.mode, similar: similar, recommendations: recommendations, fm: radio),
            source: queue.playbackSourceTitle,
            activeSource: queue.isFMActive || radio != nil || similar?.active == true || recommendations?.active == true,
            heartbeat: similar?.active == true && similar?.provider == .heartbeat,
            canHeartbeat: queue.canEnterSimilarMode, canRecommend: queue.canEnterSongRecommendations,
            canReturn: similar?.canRestoreQueue == true,
            loading: radio?.loading == true || similar?.status == .loading || recommendations?.status == .loading,
            canRetry: similar?.canRetry == true || recommendations?.canRetry == true,
            errorID: similar?.errorID ?? recommendations?.errorID ?? radio?.errorID,
            available: !self.presentation.playback.isClosed && queue.current != nil && !queue.isChangingSimilarMode && !queue.isChangingQueueRecommendations)
    }

    private func updateMode() {
        guard layout == .full else { return }
        let state = modeMenuState
        guard displayedMode != state else { return }
        displayedMode = state
        PagePopupMenu.dismissActive(animated: false)
        let presentation = state.presentation
        let ordinaryIcon: MusicPlaybackModeIcon.Kind
        switch presentation.mode { case .loop: ordinaryIcon = .loop; case .single: ordinaryIcon = .single; case .shuffle: ordinaryIcon = .shuffle }
        func specialImage(_ special: MusicPlaybackModePresentation.Special) -> UIImage {
            switch special {
            case .heartbeat: return MusicPlaybackModeIcon.image(.heartbeat)
            case .roaming: return MusicPlaybackModeIcon.image(.fm)
            case .recommendations: return MusicPlaybackModeIcon.image(.recommendations)
            }
        }
        let image: UIImage
        if presentation.continuing, let special = presentation.special { image = specialImage(special) }
        else { image = MusicPlaybackModeIcon.image(ordinaryIcon) }
        mode.setImage(image, for: .normal)
        mode.accessibilityValue = presentation.title
        mode.isEnabled = state.available
        let queue = self.presentation.queue, similar = self.presentation.queue.similarMode, recommendations = self.presentation.queue.queueRecommendations
        let radio = queue.fmPlayback
        var items: [PageMenuItem] = []
        if state.canReturn {
            items.append(PageMenuItem(
                title: state.heartbeat ? "退出心动模式" : "退出推荐模式",
                icon: PageIcon.system(.arrowUturnBackward, pointSize: 16),
                id: "mode.exit"
            ) { [weak self] in
                self?.performModeAction(state: state) { try await $0.queue.exitSimilarMode() }
            })
        }
        if let special = presentation.special {
            items.append(PageMenuItem(
                title: special.title,
                icon: specialImage(special),
                id: "mode.special",
                isSelected: presentation.continuing
            ) { [weak self] in
                self?.performModeAction(state: state) { presentation in
                    if let radio { try await presentation.queue.setContinue(true, sessionID: radio.id) }
                    else if let similar, similar.active {
                        try await presentation.queue.setContinue(true, sessionID: similar.id)
                    } else if let recommendations {
                        try await presentation.queue.setContinue(true, sessionID: recommendations.id)
                    }
                }
            })
        } else if !state.activeSource && !state.canRetry && !state.loading {
            if state.canRecommend {
                items.append(PageMenuItem(title: "推荐模式", icon: specialImage(.recommendations), id: "mode.recommend") { [weak self] in
                    self?.performModeAction(state: state) { presentation in
                        guard let occurrence = state.occurrence, presentation.queue.current?.id == occurrence else { return }
                        try await presentation.queue.startSongRecommendations(occurrenceID: occurrence, expectedRevision: presentation.queue.queueState.revision)
                    }
                })
            }
            if state.canHeartbeat {
                items.append(PageMenuItem(title: "心动模式", icon: specialImage(.heartbeat), id: "mode.heartbeat") { [weak self] in
                    self?.performModeAction(state: state) { presentation in
                        guard let occurrence = state.occurrence, presentation.queue.current?.id == occurrence else { return }
                        try await presentation.queue.startCurrentHeartbeat(occurrenceID: occurrence, expectedRevision: presentation.queue.queueState.revision)
                    }
                })
            }
        }
        let modes: [(MusicPlaybackMode, MusicPlaybackModeIcon.Kind)] = [(.loop, .loop), (.single, .single), (.shuffle, .shuffle)]
        items += modes.map { choice, icon in
            PageMenuItem(
                title: choice.title,
                icon: MusicPlaybackModeIcon.image(icon),
                id: "mode.\(choice.rawValue)",
                isSelected: !presentation.continuing && presentation.mode == choice
            ) { [weak self] in
                self?.performModeAction(state: state) { try await $0.queue.setMode(choice) }
            }
        }
        mode.setPageMenu(PageMenu(items: items))
    }

    private func admitsModeAction(_ state: ModeMenuState) -> Bool {
        let fence = presentation.fence
        return !presentation.playback.isClosed && !presentation.playback.isClosing
            && fence.occurrence == state.occurrence
            && fence.access == state.access
            && fence.settingsRevision == state.settingsRevision
    }

    private func performModeAction(state: ModeMenuState, _ operation: @escaping @MainActor (MusicPlayerPresentationController) async throws -> Void) {
        guard admitsModeAction(state) else { return }
        presentation.holdDock()
        Task { [weak self] in
            guard let self, self.admitsModeAction(state) else { return }
            do { try await operation(self.presentation) }
            catch { self.presentation.playback.report(error) }
        }
    }

    private func updateFavorite() {
        let liked = presentation.metadata.track.map(presentation.library.isFavorite) ?? false
        favorite.setImage(PageIcon.image(.heart, filled: liked, size: layout == .full ? 23 : 26), for: .normal)
        if layout == .full {
            favorite.tintColor = liked
                ? UIColor(red: 0.90, green: 0.36, blue: 0.41, alpha: 1)
                : UIColor(currentTheme.muted)
        }
        favorite.accessibilityValue = liked ? "已收藏" : "未收藏"
        favorite.isEnabled = !presentation.playback.isClosed && presentation.queue.current != nil &&
            !presentation.library.isLoading && !presentation.library.isChangingLibrary
    }

    private func updateMetadata() {
        configureTitle()
        artist.text = presentation.metadata.track?.artistText ?? ""
        updateClock()
    }

    private func configureTitle(suspending: Bool = false) {
        let track = presentation.metadata.track
        let theme = currentTheme
        let allowsMotion = !UIAccessibility.isReduceMotionEnabled
        if layout == .full {
            title.configure(text: track?.title ?? "暂无播放",
                            font: titleFont, color: UIColor(theme.ink),
                            colorRanges: [], allowsMotion: allowsMotion,
                            running: rendering && !suspending,
                            gap: 40, pointsPerSecond: 24, minimumDuration: 0)
            return
        }
        cardTitle.configure(text: track?.title ?? "暂无播放",
                            font: cardTitleFont, color: UIColor(theme.ink),
                            colorRanges: [], allowsMotion: allowsMotion,
                            running: rendering && layout == .card && !suspending,
                            gap: 28, pointsPerSecond: 24, minimumDuration: 0)
        guard titleSwipeStorage?.isSwiping != true else { return }
        let compactText = MusicMiniPlayerText.compactTitle(track)
        title.configure(text: compactText,
                        font: compactTitleFont, color: UIColor(theme.ink),
                        colorRanges: compactTitleColors(track, text: compactText),
                        allowsMotion: allowsMotion,
                        running: rendering && layout == .compact && !suspending,
                        gap: 28, pointsPerSecond: 24, minimumDuration: 0)
    }

    private func compactTitleColors(_ track: MusicSong?, text: String) -> [(NSRange, UIColor)] {
        if let track {
            let artist = track.artistText.trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = " - " + artist
            if !artist.isEmpty, artist != "未知", artist != "未知歌手", text.hasSuffix(suffix) {
                let length = (suffix as NSString).length
                return [(NSRange(location: (text as NSString).length - length, length: length),
                         UIColor(currentTheme.muted))]
            }
        }
        return []
    }

    private func swipeText(_ track: MusicSong?, fallback: String = "暂无播放") -> NSAttributedString {
        let text = track.map { MusicMiniPlayerText.compactTitle($0) } ?? fallback
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: compactTitleFont, .foregroundColor: UIColor(currentTheme.ink)
        ])
        for (range, color) in compactTitleColors(track, text: text) {
            result.addAttribute(.foregroundColor, value: color, range: range)
        }
        return result
    }

    func updateFonts(compatibleWith traits: UITraitCollection) {
        let metrics = UIFontMetrics(forTextStyle: .subheadline)
        compactTitleFont = metrics.scaledFont(
            for: .systemFont(ofSize: 14), compatibleWith: traits)
        cardTitleFont = metrics.scaledFont(
            for: .systemFont(ofSize: 16), compatibleWith: traits)
        titleFont = layout == .compact ? compactTitleFont : cardTitleFont
        artist.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(
            for: .systemFont(ofSize: layout == .full ? 13 : 12), compatibleWith: traits)
        lyricPreview.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(
            for: .systemFont(ofSize: 13), compatibleWith: traits)
        configureTitle()
        setNeedsLayout()
    }

    private func applyTheme() {
        let theme = currentTheme
        guard displayedTheme != theme else { return }
        displayedTheme = theme
        configureTitle()
        for label in [artist, lyricPreview, elapsed, durationLabel] { label.textColor = UIColor(theme.muted) }
        if layout == .full {
            for button in [play, previous, nextButton] { button.tintColor = UIColor(theme.ink) }
            for button in [queue, favorite, mode, more] {
                button.tintColor = UIColor(theme.muted)
            }
        } else {
            for button in [play, queue, compactPlay, compactQueue, previous, nextButton, favorite, mode, more, collapse] {
                button.tintColor = UIColor(theme.ink)
            }
        }
        quality.tintColor = UIColor(theme.muted)
        applyControlStyle()
        if layout == .full { updateFavorite() }
    }

    private func applyControlStyle() {
        let theme = currentTheme
        let ink = UIColor(theme.ink)
        playSpinner.color = ink
        compactPlaySpinner.color = ink
        let muted = UIColor(theme.muted)
        progress.accentColor = layout == .full
            ? UIColor(presentation.appearance.effectivePalette.lightAccent)
            : ink
        progress.trackColor = muted.withAlphaComponent(layout == .full ? 0.18 : 0.22)
        progress.bufferColor = muted.withAlphaComponent(0.60)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        compactTrack.strokeColor = ink.withAlphaComponent(0.18).cgColor
        compactProgress.strokeColor = ink.cgColor
        compactTrack.lineWidth = 2
        compactProgress.lineWidth = 2
        playOutline.strokeColor = ink.withAlphaComponent(0.85).cgColor
        playOutline.lineWidth = 1.5
        playOutline.opacity = layout == .full ? 0 : 1
        CATransaction.commit()
    }

    private func layoutPlayRing() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (button, diameter, rings) in [
            (compactPlay, CGFloat(32), [compactTrack, compactProgress]),
            (play, CGFloat(52), [playOutline])
        ] {
            let radius = min(diameter, min(button.bounds.width, button.bounds.height)) / 2 - 1
            let path = UIBezierPath(arcCenter: CGPoint(x: button.bounds.midX, y: button.bounds.midY),
                                    radius: max(0, radius), startAngle: -.pi / 2, endAngle: .pi * 1.5,
                                    clockwise: true).cgPath
            for ring in rings { ring.frame = button.bounds; ring.path = path }
        }
        CATransaction.commit()
    }

    private func updateClock() {
        let clock = presentation.playback.clock
        if layout == .compact {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            compactProgress.strokeEnd = CGFloat(MusicMiniPlayerText.progress(position: clock.position, duration: clock.duration))
            CATransaction.commit()
            return
        }
        if scrubFence == nil && !presentation.playback.transport.isSeeking {
            let maxDuration = max(1, clock.duration ?? 0)
            if progress.duration != maxDuration { progress.duration = maxDuration }
            let nextValue = max(0, min(clock.duration ?? 0, clock.position))
            if progress.value != nextValue { progress.value = nextValue }
            let time = MusicMiniPlayerText.time(clock.position)
            if elapsed.text != time { elapsed.text = time }
        }
        let duration = MusicMiniPlayerText.time(clock.duration)
        if durationLabel.text != duration { durationLabel.text = duration }
        if progress.buffers != clock.buffers { progress.buffers = clock.buffers }
        let chorus: Double?
        if layout == .full,
           let value = presentation.metadata.chorus,
           let duration = clock.duration, duration.isFinite, duration > 0,
           value.start.isFinite, value.start >= 0, value.start <= duration {
            chorus = min(1, max(0, value.start / duration))
        } else {
            chorus = nil
        }
        if progress.chorus != chorus { progress.chorus = chorus }
        if layout == .card {
            let text = presentation.metadata.currentLyricIndex.flatMap {
                presentation.metadata.lyricLines.indices.contains($0) ? presentation.metadata.lyricLines[$0].text : nil
            } ?? presentation.metadata.lyricLines.first?.text ?? ""
            if lyricPreview.text != text { lyricPreview.text = text }
        }
    }

    private func perform(_ operation: @escaping @MainActor (MusicPlayerPresentationController) async throws -> Void) {
        let expected = presentation.fence
        presentation.holdDock()
        Task { [weak self] in
            guard let self, expected.admits(self.presentation.fence, permitted: self.rendering) else { return }
            do { try await operation(self.presentation) }
            catch { self.presentation.playback.report(error) }
        }
    }

    private func readQueueSongs() {
        let queue = presentation.queue
        let entries = [queue.current, queue.recordPreview(.previous), queue.recordPreview(.next)].compactMap { $0 }
        queueSongs = Dictionary(entries.map { ($0.id, queue.song(for: $0)) },
                                uniquingKeysWith: { first, _ in first })
    }

    private func song(for entry: MusicQueueEntry) -> MusicSong? { queueSongs[entry.id] }

    private func cancelSeek() { scrubFence = nil; updateClock() }
    private func finishSeek() {
        if let scrubFence, scrubFence.admits(presentation.fence, permitted: rendering) {
            _ = presentation.playback.seek(to: Double(progress.value))
        }
        cancelSeek()
    }
}
#endif
