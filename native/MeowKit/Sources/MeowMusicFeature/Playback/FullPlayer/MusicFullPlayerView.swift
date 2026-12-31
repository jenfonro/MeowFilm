#if os(iOS)
import MeowContracts
import MeowMusicPlatform
import UIKit
import Combine
import AVKit
import MeowUI

@MainActor
final class MusicFullPlayerView: MusicPlayerBackgroundView, UIScrollViewDelegate, UITableViewDelegate,
    UIGestureRecognizerDelegate
{
    var onError: ((String) -> Void)?
    var onClose: (() -> Void)?
    var onPresent: ((MusicPlaybackDestination) -> Void)? {
        get { controls.onPresent } set { controls.onPresent = newValue }
    }
    var onMore: (() -> Void)? { get { controls.onMore } set { controls.onMore = newValue } }
    var onFMSettings: (() -> Void)? { get { controls.onFMSettings } set { controls.onFMSettings = newValue } }
    var onSources: (() -> Void)? { get { controls.onSources } set { controls.onSources = newValue } }
    var moreAnchor: UIView { controls.moreAnchor }

    let presentation: MusicPlayerPresentationController
    let controls: MusicPlaybackControlsView
    lazy var close: PageHeaderButton = {
        let button = PageHeaderButton(image: PageIcon.image(.down, size: PageIconMetrics.Size.pageHeader),
                                      accessibilityLabel: "收起播放器") { [weak self] in self?.onClose?() }
        button.accessibilityIdentifier = "music.player.close"
        return button
    }()
    private(set) var route: AVRoutePickerView?
    private let routeContainer = UIView()
    let sourceButton = UIButton(type: .system)
    let recordScroll = MusicRecordScrollView()
    let discs = (0..<3).map { _ in MusicRecordDiscView() }
    let tonearm = MusicTonearmView()
    let lyricPreview = UIButton(type: .custom)
    let lyricPreviewLabels = (0..<3).map { _ in UILabel() }
    let lyricViewport = UIView()
    let lyricTable = UITableView(frame: .zero, style: .plain)
    let lyricStatus = UILabel()
    let previewTime = UILabel()
    let previewRule = UIView()
    let previewSeek = UIButton(type: .system)
    let followLyrics = UIButton(type: .system)
    let mainToggle = SlashedToggleButton(frame: .zero)
    let romanizationToggle = SlashedToggleButton(frame: .zero)
    let translationToggle = SlashedToggleButton(frame: .zero)
    let timedPreview = MusicTimedLyricView()
    let backgroundToggle = SlashedToggleButton(frame: .zero)
    let lyricBackdrop = UIImageView()
    let backdropMask = CAGradientLayer()
    let lyricMask = CAGradientLayer()
    var blurTask: Task<Void, Never>?
    internal var lyricAutoReturnTask: Task<Void, Never>?
    var lyricScrollAnimator: UIViewPropertyAnimator?
    var blurKey: String?
    lazy var contentTap: UITapGestureRecognizer = {
        let value = UITapGestureRecognizer(target: self, action: #selector(contentTapped))
        value.cancelsTouchesInView = false
        value.delegate = self
        return value
    }()

    private var recordSongs: [String: MusicSong] = [:]
    private var recordImages: [URL: UIImage] = [:]
    private var recordReads: [URL: Task<Void, Never>] = [:]
    var records = MusicRecordTransition()
    var lyricSelection = MusicReferenceLyricSelection()
    var lyricProjection = IndexedDiffableProjection<Int, Int, MusicLyricLine>()
    var lines: [MusicLyricLine] { lyricProjection.items }
    var displayedFence: MusicReferencePlayerFence?
    var followedLine: Int?
    var centerAfterSeekSample = false
    var applyingLyrics = false
    var lyricExpanded = false
    var rendering = false
    var recordWidth: CGFloat = 0
    var hasTranslation = false
    var hasRomanization = false
    var lyricColors: MusicLyricColors
    var lyricViewportSize = CGSize.zero
    var lyricHeights: [Int: CGFloat] = [:]
    var lyricsPositioned = false
    var previewWidth: CGFloat = 0
    var previewIdentity: [Int?] = []
    var markerDragging = false
    var contentFrame = CGRect.zero
    var subscriptions: [AnyCancellable] = []
    lazy var lyricDataSource = UITableViewDiffableDataSource<Int, Int>(tableView: lyricTable) {
        [weak self] table, index, id in
        let cell = table.dequeueReusableCell(withIdentifier: MusicLyricCell.reuseIdentifier,
                                             for: index) as! MusicLyricCell
        if let self, let line = self.lyricProjection[id] { self.configure(cell, line: line) }
        return cell
    }

    init(presentation: MusicPlayerPresentationController) {
        self.presentation = presentation
        lyricColors = MusicPlayerBackgroundView.lyricColors(palette: presentation.appearance.effectivePalette, dark: UITraitCollection.current.userInterfaceStyle == .dark,
            artwork: presentation.appearance.preferences.lyricBackground)
        controls = MusicPlaybackControlsView(presentation: presentation, layout: .full)
        super.init(style: .full, palette: presentation.appearance.effectivePalette, dark: UITraitCollection.current.userInterfaceStyle == .dark)
        for disc in discs { disc.textures = presentation.recordTextures }
        accessibilityIdentifier = "music.player.page"
        for item in [lyricBackdrop, recordScroll, tonearm, lyricPreview, lyricViewport, controls,
                     translationToggle, romanizationToggle, mainToggle, backgroundToggle, close, routeContainer, sourceButton,
                     previewRule, previewTime, previewSeek, followLyrics] {
            addSubview(item)
        }

        routeContainer.backgroundColor = .clear
        var sourceStyle = UIButton.Configuration.plain()
        sourceStyle.contentInsets = .zero
        sourceStyle.imagePlacement = .trailing
        sourceStyle.imagePadding = 5
        sourceStyle.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var result = attributes
            result.font = .systemFont(ofSize: 14)
            return result
        }
        sourceButton.configuration = sourceStyle
        sourceButton.titleLabel?.lineBreakMode = .byTruncatingTail
        sourceButton.accessibilityIdentifier = "music.player.fmSource"
        sourceButton.addAction(UIAction { [weak self] _ in
            guard let self, self.rendering, !self.presentation.playback.isClosed, self.presentation.queue.isFMActive else { return }
            self.onFMSettings?()
        }, for: .touchUpInside)

        recordScroll.isPagingEnabled = true
        recordScroll.clipsToBounds = false
        recordScroll.showsHorizontalScrollIndicator = false
        recordScroll.showsVerticalScrollIndicator = false
        recordScroll.delegate = self
        for disc in discs { recordScroll.addSubview(disc) }

        for label in lyricPreviewLabels {
            label.textAlignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.numberOfLines = 1
            lyricPreview.addSubview(label)
        }
        timedPreview.isUserInteractionEnabled = false
        lyricPreview.addSubview(timedPreview)
        lyricPreview.accessibilityLabel = "展开完整歌词"
        lyricPreview.accessibilityIdentifier = "music.player.lyricToggle"
        lyricPreview.addAction(UIAction { [weak self] _ in self?.toggleLyrics() }, for: .touchUpInside)

        lyricTable.backgroundColor = .clear
        lyricTable.separatorStyle = .none
        // Exact, state-independent heights keep distant seeks and font emphasis
        // from correcting the scroll offset after movement has already begun.
        lyricTable.estimatedRowHeight = 0
        lyricTable.delegate = self
        lyricTable.allowsSelection = false
        lyricTable.bounces = false
        lyricTable.isDirectionalLockEnabled = true
        lyricTable.decelerationRate = .fast
        lyricTable.showsVerticalScrollIndicator = false
        lyricTable.contentInsetAdjustmentBehavior = .never
        lyricTable.register(MusicLyricCell.self, forCellReuseIdentifier: MusicLyricCell.reuseIdentifier)
        lyricTable.accessibilityIdentifier = "music.player.lyrics"
        lyricViewport.addSubview(lyricTable)
        lyricViewport.layer.mask = lyricMask
        lyricViewport.clipsToBounds = true
        lyricStatus.textAlignment = .center
        lyricStatus.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 18))
        lyricStatus.isAccessibilityElement = true

        lyricBackdrop.contentMode = .scaleAspectFill
        lyricBackdrop.clipsToBounds = true
        lyricBackdrop.alpha = CGFloat(MusicLyricColors.artworkOpacity)
        lyricBackdrop.isUserInteractionEnabled = false
        lyricBackdrop.accessibilityElementsHidden = true
        backdropMask.colors = [UIColor.clear.cgColor, UIColor.black.cgColor,
                               UIColor.black.cgColor, UIColor.clear.cgColor]
        backdropMask.locations = [0, 0.16, 0.82, 1]
        lyricBackdrop.layer.mask = backdropMask
        lyricMask.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.35).cgColor,
                            UIColor.black.cgColor, UIColor.black.cgColor,
                            UIColor.black.withAlphaComponent(0.35).cgColor, UIColor.clear.cgColor]
        lyricMask.locations = [0, 0.12, 0.34, 0.66, 0.88, 1]

        previewTime.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        previewTime.textAlignment = .center
        previewTime.accessibilityElementsHidden = true
        previewRule.isUserInteractionEnabled = false
        previewRule.accessibilityElementsHidden = true
        previewSeek.setImage(PageIcon.image(.play, size: PageIconMetrics.Size.pageHeader), for: .normal)
        previewSeek.accessibilityIdentifier = "music.player.lyricSeek"
        previewSeek.addAction(UIAction { [weak self] _ in self?.confirmLyric() }, for: .touchUpInside)
        followLyrics.setImage(PageIcon.system(.scope, pointSize: 18), for: .normal)
        followLyrics.accessibilityLabel = "跟随播放"
        followLyrics.accessibilityIdentifier = "music.player.lyricFollow"
        followLyrics.addAction(UIAction { [weak self] _ in self?.resumeLyricFollowing() }, for: .touchUpInside)
        for (button, title, identifier) in [(translationToggle, "译", "showTranslation"),
                                            (romanizationToggle, "音", "showRomanization"),
                                            (mainToggle, "主", "showMainLyric")] {
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 18)
            button.accessibilityIdentifier = "music.player." + identifier
            button.addAction(UIAction { [weak self, weak button] _ in
                guard let self, let button else { return }
                let queue = self.presentation.queue
                var change = MusicSettingsChange(ifRevision: queue.preferences.revision)
                if button === self.mainToggle { change.showMainLyric = !button.isOn }
                if button === self.translationToggle { change.showTranslation = !button.isOn }
                if button === self.romanizationToggle { change.showRomanization = !button.isOn }
                Task {
                    do { try await queue.setLyricTracks(change) }
                    catch { self.onError?(error.localizedDescription) }
                }
            }, for: .touchUpInside)
        }
        backgroundToggle.setImage(PageIcon.image(.image, size: PageIconMetrics.Size.pageHeader), for: .normal)
        backgroundToggle.accessibilityIdentifier = "music.player.lyricBackground"
        backgroundToggle.addAction(UIAction { [weak presentation] _ in
            guard let presentation else { return }
            Task { await presentation.appearance.set(\.lyricBackground, !presentation.appearance.preferences.lyricBackground) }
        }, for: .touchUpInside)

        addGestureRecognizer(contentTap)
        updateAccessibilityAction()
        subscriptions = [
            presentation.playback.$phase.receive(on: RunLoop.main).sink { [weak self] _ in self?.reconcilePlayback() },
            presentation.playback.$activeAttemptID.receive(on: RunLoop.main).sink { [weak self] _ in self?.reconcilePlayback() },
            presentation.accounts.$snapshots.receive(on: RunLoop.main).sink { [weak self] _ in self?.reconcilePlayback() },
            presentation.playback.$isNavigating.receive(on: RunLoop.main).sink { [weak self] _ in self?.synchronizeRecords() },
            presentation.sourceSession.$isResolving.receive(on: RunLoop.main).sink { [weak self] _ in self?.synchronizeRecords() },
            presentation.queue.$preferences.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in
                self?.reconcilePlayback()
                self?.updateLyricTools()
                self?.refreshVisibleLyrics()
            },
            presentation.queue.$tracksByID.receive(on: RunLoop.main).sink { [weak self] _ in
                self?.readRecordSongs()
                self?.synchronizeRecords()
            },
            presentation.queue.$fmPlayback.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateSource() },
            presentation.queue.$similarMode.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateSource() },
            presentation.library.$collections.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateSource() },
            presentation.queue.$queueState.receive(on: RunLoop.main).sink { [weak self] _ in self?.readRecordSongs(); self?.synchronizeRecords(); self?.updateSource() },
            presentation.metadata.$currentLyrics.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateLyrics() },
            presentation.metadata.$lyricState.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateLyrics() },
            presentation.metadata.$artwork.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateArtwork() },
            presentation.playback.seekEvents.sink { [weak self] _ in
                guard let self else { return }
                self.centerAfterSeekSample = false
                self.cancelLyricAutoReturn()
                self.lyricSelection.cancel()
                self.followedLine = nil
                self.updateLyricClock(forceCalibrate: true)
                self.updatePreviewControls()
            },
            presentation.playback.clock.$position.receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self, self.rendering else { return }
                if self.lyricExpanded {
                    self.updateLyricClock(forceCalibrate: false)
                } else {
                    self.updateLyricPreview()
                }
            },
            presentation.appearance.$preferences.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateAppearance() },
            presentation.appearance.$effectivePalette.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateAppearance() },
            presentation.playback.clock.$duration.receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self, self.rendering else { return }
                if self.lyricExpanded { self.updateLyricClock(forceCalibrate: false) } else { self.updateLyricPreview() }
                self.updateRotation()
            }
        ]
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: MusicFullPlayerView, _: UITraitCollection) in view.updateAppearance() }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (view: MusicFullPlayerView, _: UITraitCollection) in
            view.controls.updateFonts(compatibleWith: view.traitCollection)
            view.refreshVisibleLyrics()
            view.updateLyricPreview(force: true)
            view.setNeedsLayout()
        }
        reconcilePlayback()
        updateLyrics()
        updateArtwork()
        updateAppearance()
        updateVisibility()
    }

    /// Defer `AVRoutePickerView` instantiation until after presentation completes so
    /// AirPlay / Bluetooth output route discovery IPC never collides with opening frames.
    func installRoutePickerIfNeeded() {
        guard route == nil else { return }
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.accessibilityLabel = "音频输出"
        picker.accessibilityIdentifier = "music.player.audioOutput"
        let theme = PageTheme(colors: presentation.appearance.effectivePalette, dark: traitCollection.userInterfaceStyle == .dark)
        picker.tintColor = UIColor(theme.ink)
        picker.activeTintColor = UIColor(theme.accent)
        picker.frame = routeContainer.bounds
        picker.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        routeContainer.addSubview(picker)
        route = picker
    }

    func prioritizeEdgeGesture(_ edge: UIScreenEdgePanGestureRecognizer) {
        recordScroll.panGestureRecognizer.require(toFail: edge)
        lyricTable.panGestureRecognizer.require(toFail: edge)
        contentTap.require(toFail: edge)
    }

    func setRendering(_ rendering: Bool) {
        guard self.rendering != rendering else { return }
        self.rendering = rendering
        if !rendering {
            cancelLyricAutoReturn()
            lyricScrollAnimator?.stopAnimation(true)
            lyricScrollAnimator = nil
        }
        controls.setRendering(rendering)
        if rendering { readRecordSongs(); synchronizeRecords() }
        updateLyricBackdrop()
        updateLyricClock(forceCalibrate: rendering)
        updateLyricPreview(force: true)
        updateRotation()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            controls.updateFonts(compatibleWith: traitCollection)
            setNeedsLayout()
        } else {
            lyricScrollAnimator?.stopAnimation(true)
            lyricScrollAnimator = nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        let top = safeAreaInsets.top
        let safeBottom = safeAreaInsets.bottom
        let bottom = bounds.height - safeBottom
        let safeHeight = max(0, bottom - top)
        let shortHeight = bounds.height <= 650
        let veryShortHeight = bounds.height <= 480
        let headerHeight = veryShortHeight ? 52 :
            shortHeight ? 56 : min(72, max(56, safeHeight * 0.0768))
        let headerButton = min(50, max(44, width * 0.1125))
        let headerInset = width * 0.05
        let headerLeading = max(headerInset, safeAreaInsets.left + 8)
        let headerTrailing = max(headerInset, safeAreaInsets.right + 8)
        if previewWidth != width {
            previewWidth = width
            updateLyricPreview(force: true)
        }
        let headerY = top + (headerHeight - headerButton) / 2
        close.frame = CGRect(x: headerLeading, y: headerY, width: headerButton, height: headerButton)
        routeContainer.frame = CGRect(x: width - headerTrailing - headerButton, y: headerY,
                                      width: headerButton, height: headerButton)
        route?.frame = routeContainer.bounds
        sourceButton.frame = CGRect(x: close.frame.maxX + 12, y: top,
                                   width: max(0, routeContainer.frame.minX - close.frame.maxX - 24),
                                   height: headerHeight)

        controls.setFullViewport(viewportHeight: bounds.height, safeHeight: safeHeight)
        let controlsHeight = controls.fullHeight
        controls.frame = CGRect(x: 0, y: bottom - controlsHeight,
                                width: width, height: controlsHeight)
        contentFrame = CGRect(x: 0, y: top + headerHeight, width: width,
                              height: max(0, controls.frame.minY - top - headerHeight))

        let referenceLineHeight = min(34, max(28, safeHeight * 0.036))
        let scaledLineHeight = lyricPreviewLabels.map { $0.font.lineHeight }.max() ?? 0
        let lineHeight = max(referenceLineHeight, scaledLineHeight + 4)
        let previewHeight = lineHeight * 3
        let theoreticalSize = shortHeight
            ? min(width * 0.76, safeHeight * 0.37)
            : min(width * 0.808, safeHeight * 0.42, 400)
        let recordGap = safeHeight * (shortHeight ? 0.03 : 0.0665)
        let recordTop = contentFrame.minY + recordGap
        let recordRoom = max(0, contentFrame.maxY - recordTop - previewHeight - 8)
        let recordSize = veryShortHeight ? 0 : min(theoreticalSize, recordRoom)
        recordScroll.frame = CGRect(x: 0, y: recordTop, width: width, height: recordSize)
        recordScroll.contentSize = CGSize(width: width * 3, height: recordSize)
        for index in discs.indices {
            let page = index == records.center ? 1 : index == records.neighbor(.previous) ? 0 : 2
            discs[index].frame = CGRect(x: CGFloat(page) * width + (width - recordSize) / 2,
                                       y: 0, width: recordSize, height: recordSize)
        }
        let arm = CGRect(x: width / 2 + recordSize * 0.3655,
                         y: recordTop + recordSize * 0.01,
                         width: recordSize * 0.21, height: recordSize * 0.84)
        tonearm.bounds = CGRect(origin: .zero, size: arm.size)
        tonearm.center = CGPoint(x: arm.minX + arm.width * tonearm.layer.anchorPoint.x,
                                y: arm.minY + arm.height * tonearm.layer.anchorPoint.y)
        tonearm.isHidden = lyricExpanded || recordSize <= 0
        if recordWidth != width {
            recordWidth = width
            records.cancel()
            synchronizeRecords()
            recordScroll.setContentOffset(CGPoint(x: width, y: 0), animated: false)
        }

        let previewRoom = max(0, contentFrame.maxY - recordScroll.frame.maxY)
        let previewY = veryShortHeight
            ? contentFrame.midY - previewHeight / 2
            : min(contentFrame.maxY - previewHeight,
                  recordScroll.frame.maxY + max(4, (previewRoom - previewHeight) / 2))
        lyricPreview.frame = CGRect(x: 0, y: max(contentFrame.minY, previewY),
                                    width: width, height: previewHeight)
        for (index, label) in lyricPreviewLabels.enumerated() {
            label.frame = CGRect(x: 26, y: CGFloat(index) * lineHeight,
                                 width: max(0, width - 52), height: lineHeight)
        }

        timedPreview.frame = lyricPreviewLabels[1].frame
        let lyricsBottomGap = veryShortHeight ? 0 : max(0, safeHeight * 0.036)
        lyricViewport.frame = CGRect(x: 0, y: contentFrame.minY + 10, width: width,
                                     height: max(0, contentFrame.height - 10 - lyricsBottomGap))
        lyricTable.frame = lyricViewport.bounds
        lyricBackdrop.frame = lyricViewport.frame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropMask.frame = lyricBackdrop.bounds
        lyricMask.frame = lyricViewport.bounds
        CATransaction.commit()
        if lyricViewportSize != lyricTable.bounds.size {
            let widthChanged = lyricViewportSize.width != lyricTable.bounds.width
            lyricViewportSize = lyricTable.bounds.size
            if widthChanged { lyricHeights.removeAll() }
            updateLyricGeometry()
        }

        let markerTop = lyricViewport.frame.midY + (lyricSelection.isDragging ? 0 : -22)
        previewTime.frame = CGRect(x: 12, y: markerTop, width: 44, height: 44)
        previewSeek.frame = CGRect(x: width - 56, y: markerTop, width: 44, height: 44)
        previewRule.frame = CGRect(x: 56, y: markerTop + 21.5,
                                   width: max(0, width - 112), height: 1)
        followLyrics.frame = CGRect(x: 12, y: lyricViewport.frame.maxY - 48, width: 44, height: 44)
        let moreAnchor = controls.moreAnchor
        let moreFrame = moreAnchor.convert(moreAnchor.bounds, to: self)
        var y = controls.frame.minY - 52
        for button in [backgroundToggle, translationToggle, romanizationToggle, mainToggle] where !button.isHidden {
            button.frame = CGRect(x: moreFrame.minX, y: y, width: 44, height: 44)
            y -= 50
        }
        updateRotation()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === contentTap, contentFrame.contains(touch.location(in: self)) else { return false }
        var view = touch.view
        while let current = view, current !== self {
            if current is UIControl { return false }
            view = current.superview
        }
        return true
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if scrollView === lyricTable {
            cancelLyricAutoReturn()
            lyricScrollAnimator?.stopAnimation(true)
            lyricScrollAnimator = nil
            lyricTable.setContentOffset(lyricTable.contentOffset, animated: false)
            centerAfterSeekSample = false
            lyricSelection.begin(presentation.fence, selected: centeredLyric() ?? activeLine, dragging: true,
                                 playbackLine: presentation.metadata.currentLyricIndex)
            followedLine = nil
            updateLyricClock()
        } else if scrollView === recordScroll {
            _ = records.begin(presentation.fence)
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if scrollView === recordScroll {
            updateTonearm()
            return
        }
        guard scrollView === lyricTable, lyricSelection.isDragging, let id = centeredLyric() else { return }
        lyricSelection.preview(id)
        updateLyricClock()
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard scrollView === lyricTable, let index = nearestLyricIndex(to: lyricTable.contentOffset.y) else { return }
        targetContentOffset.pointee.y = centeredOffset(for: index)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finishScroll(scrollView) }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { finishScroll(scrollView) }
    }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        if scrollView === recordScroll, records.phase == .returning, let token = records.token {
            _ = records.finish(token, currentID: presentation.queue.current?.id)
            synchronizeRecords()
        }
    }

    func updateVisibility() {
        recordScroll.isHidden = lyricExpanded
        lyricPreview.isHidden = lyricExpanded
        tonearm.isHidden = lyricExpanded || tonearm.bounds.isEmpty
        lyricViewport.isHidden = !lyricExpanded
        lyricBackdrop.isHidden = !presentation.appearance.preferences.showsLyricBackground(expanded: lyricExpanded)
        updateLyricBackdrop()
        updateLyricTools()
        updateAccessibilityAction()
        updatePreviewControls()
    }

    func reconcilePlayback() {
        if displayedFence != presentation.fence {
            if displayedFence?.occurrence != presentation.fence.occurrence { lyricsPositioned = false }
            centerAfterSeekSample = false
            displayedFence = presentation.fence
            cancelLyricAutoReturn()
            lyricSelection.cancel()
            followedLine = nil
            updateLyricClock()
        }
        if !records.accepts(presentation.fence) {
            records.cancel()
            recordScroll.setContentOffset(CGPoint(x: recordScroll.bounds.width, y: 0), animated: false)
        }
        readRecordSongs()
        synchronizeRecords()
        updateSource()
        updateLyricPreview(force: true)
        updateRotation()
    }

    func synchronizeRecords() {
        let old = records.slots[records.center].entry?.id
        if records.phase == .idle, old != nil, old != presentation.queue.current?.id {
            // Button/system navigation replaces the center in place. Retire the
            // old element before supplying the incoming artwork, never on image updates.
            discs[records.center].resetAfterDeparture()
        }
        records.synchronize(current: presentation.queue.current, previous: presentation.queue.recordPreview(.previous),
                            next: presentation.queue.recordPreview(.next))
        let theme = PageTheme(colors: presentation.appearance.effectivePalette, dark: traitCollection.userInterfaceStyle == .dark)
        tonearm.configure(theme: theme)
        for slot in records.slots {
            discs[slot.id].configure(theme: theme, image: artwork(for: slot.entry))
        }
        recordScroll.isScrollEnabled = presentation.playback.canNavigate && !records.busy
        updateRotation()
    }

    func finishScroll(_ scrollView: UIScrollView) {
        if scrollView === lyricTable {
            if let id = centeredLyric() {
                lyricSelection.end(id)
                updateLyricInsets()
                centerLyric(id, animated: !UIAccessibility.isReduceMotionEnabled)
            }
            updateLyricClock()
            scheduleLyricAutoReturn()
            return
        }
        guard scrollView === recordScroll, recordScroll.bounds.width > 0, records.accepts(presentation.fence),
              !records.busy else { scrollView.setContentOffset(.init(x: max(0, (scrollView.contentSize.width - scrollView.bounds.width) / 2), y: scrollView.contentOffset.y), animated: false); return }
        let page = Int((recordScroll.contentOffset.x / recordScroll.bounds.width).rounded())
        if page == 1 {
            records.cancel()
            synchronizeRecords()
            return
        }
        let direction: MusicDirection = page < 1 ? .previous : .next
        guard let token = records.request(direction, fence: presentation.fence) else { return }
        recordScroll.isScrollEnabled = false
        let accepted = presentation.playback.requestNavigation(direction, onSelection: { [weak self] entry in
            guard let self else { return }
            if self.records.selected(entry, token: token, current: self.presentation.fence) {
                self.synchronizeRecords()
            }
        }, onCompletion: { [weak self] in
            guard let self, self.records.token == token else { return }
            let outgoing = self.records.center
            if self.records.finish(token, currentID: self.presentation.queue.current?.id) {
                if outgoing != self.records.center { self.discs[outgoing].resetAfterDeparture() }
                self.synchronizeRecords()
                self.setNeedsLayout()
                self.recordScroll.setContentOffset(CGPoint(x: self.recordScroll.bounds.width, y: 0),
                                                   animated: false)
            } else if !self.records.accepts(self.presentation.fence) {
                self.records.cancel()
                self.synchronizeRecords()
                self.recordScroll.setContentOffset(CGPoint(x: self.recordScroll.bounds.width, y: 0),
                                                   animated: false)
            } else {
                self.returnRecordToCenter()
            }
        })
        if !accepted { returnRecordToCenter() }
    }

    func returnRecordToCenter() {
        guard let token = records.returnToOrigin() else { return }
        let point = CGPoint(x: recordScroll.bounds.width, y: 0)
        let animated = rendering && !UIAccessibility.isReduceMotionEnabled && recordScroll.contentOffset != point
        recordScroll.setContentOffset(point, animated: animated)
        if !animated {
            _ = records.finish(token, currentID: presentation.queue.current?.id)
            synchronizeRecords()
        }
    }

    func updateArtwork() {
        updateLyricBackdrop()
        synchronizeRecords()
    }

    func updateLyricBackdrop() {
        let image = presentation.metadata.artwork
        let currentKey = image.map {
            presentation.metadata.track?.coverURL?.absoluteString ?? String(ObjectIdentifier($0).hashValue)
        }
        if blurKey != currentKey {
            blurTask?.cancel()
            blurTask = nil
            blurKey = nil
            lyricBackdrop.image = nil
        }
        guard rendering, presentation.appearance.preferences.showsLyricBackground(expanded: lyricExpanded),
              let image, let key = currentKey else {
            blurTask?.cancel()
            blurTask = nil
            return
        }
        if blurKey == key && lyricBackdrop.image != nil { return }
        if blurKey == key && blurTask != nil { return }
        blurTask?.cancel()
        blurTask = nil
        blurKey = key
        if let cached = presentation.metadata.artworkImages.effects.cachedBlur(forKey: key) {
            lyricBackdrop.image = cached
        } else {
            let effects = presentation.metadata.artworkImages.effects
            blurTask = Task { [weak self] in
                let blurred = await effects.blurredImage(for: image, key: key, radius: 3)
                guard let self, !Task.isCancelled, self.blurKey == key else { return }
                self.blurTask = nil
                self.lyricBackdrop.image = blurred ?? image
            }
        }
    }

    func updateAppearance() {
        apply(palette: presentation.appearance.effectivePalette, dark: traitCollection.userInterfaceStyle == .dark,
              animated: rendering && window != nil && presentation.appearance.animatesPaletteChanges)
        let theme = PageTheme(colors: presentation.appearance.effectivePalette, dark: traitCollection.userInterfaceStyle == .dark)
        close.tintColor = UIColor(theme.ink)
        previewSeek.tintColor = UIColor(theme.accent)
        followLyrics.tintColor = UIColor(theme.muted)
        sourceButton.configuration?.baseForegroundColor = UIColor(theme.ink)
        let colors = MusicPlayerBackgroundView.lyricColors(palette: presentation.appearance.effectivePalette, dark: traitCollection.userInterfaceStyle == .dark,
            artwork: presentation.appearance.preferences.lyricBackground)
        lyricStatus.textColor = UIColor(colors.highlight)
        previewTime.textColor = UIColor(colors.normal)
        previewRule.backgroundColor = UIColor(colors.highlight).withAlphaComponent(0.28)
        route?.tintColor = UIColor(theme.ink)
        route?.activeTintColor = UIColor(theme.accent)
        for button in [mainToggle, romanizationToggle, translationToggle, backgroundToggle] {
            button.tintColor = UIColor(theme.ink)
            button.setTitleColor(button.tintColor, for: .normal)
            button.backgroundColor = UIColor(theme.buttonSurface)
            button.layer.cornerRadius = 22
        }
        updateVisibility()
        synchronizeRecords()
        let changed = lyricColors != colors
        lyricColors = colors
        updateLyricPreview(force: true)
        if changed { refreshVisibleLyrics() }
    }

    func updateLyricTools() {
        let prefs = presentation.queue.preferences
        for (button, available, enabled, name) in [
            (backgroundToggle, true, presentation.appearance.preferences.lyricBackground, "歌词背景"),
            (translationToggle, hasTranslation, prefs.showTranslation, "翻译歌词"),
            (romanizationToggle, hasRomanization, prefs.showRomanization, "音译歌词"),
            (mainToggle, hasTranslation && hasRomanization, prefs.showMainLyric, "主歌词")
        ] {
            button.isHidden = !lyricExpanded || !available
            button.isOn = enabled
            button.accessibilityLabel = name
        }
        setNeedsLayout()
    }

    func updateSource() {
        let queue = presentation.queue
        let title = MusicReferencePlayerLabels.source(
            fm: queue.isFMActive ? MusicReferencePlayerLabels.fmSource(queue.activeHomeFM) : nil,
            context: queue.playbackSourceTitle,
            collection: presentation.library.collections.first { $0.id == queue.queueState.source?.collectionId }?.title,
            track: presentation.metadata.track?.title ?? "")
        sourceButton.configuration?.title = title
        sourceButton.configuration?.image = queue.isFMActive ? PageIcon.image(.down, size: 10) : nil
        sourceButton.isUserInteractionEnabled = queue.isFMActive && !presentation.playback.isClosed
        sourceButton.accessibilityTraits = queue.isFMActive ? .button : .staticText
        sourceButton.accessibilityLabel = queue.isFMActive
            ? "切换 FM：" + MusicFMModeChoice.title(for: queue.activeHomeFM) : title
    }

    private func readRecordSongs() {
        guard rendering else { return }
        let queue = presentation.queue
        let entries = [queue.current, queue.recordPreview(.previous), queue.recordPreview(.next)].compactMap { $0 }
        recordSongs = Dictionary(entries.map { ($0.id, queue.song(for: $0)) }, uniquingKeysWith: { first, _ in first })
        let urls = Set(recordSongs.values.compactMap(\.coverURL))
        recordImages = recordImages.filter { urls.contains($0.key) }
        for url in urls where recordImages[url] == nil && recordReads[url] == nil {
            if let image = presentation.metadata.artworkImages.cached(url) {
                recordImages[url] = image
                continue
            }
            recordReads[url] = Task { @MainActor [weak self, images = presentation.metadata.artworkImages] in
                defer { self?.recordReads[url] = nil }
                do {
                    let (image, _, _) = try await images.read(url)
                    guard let self else { return }
                    if self.recordSongs.values.contains(where: { $0.coverURL == url }) {
                        self.recordImages[url] = image
                        if self.rendering { self.synchronizeRecords() }
                    }
                } catch {
                    if MusicServiceError.sanitized(error) != .cancelled { self?.onError?(MusicServiceError.sanitized(error).localizedDescription) }
                }
            }
        }
    }

    private func artwork(for entry: MusicQueueEntry?) -> UIImage? {
        guard let entry else { return nil }
        if entry.id == presentation.queue.current?.id { return presentation.metadata.artwork }
        return recordSongs[entry.id]?.coverURL.flatMap { recordImages[$0] }
    }

    func updateRotation() {
        let current = records.phase == .settling
            ? records.direction.map { records.neighbor($0) } ?? records.center : records.center
        for index in discs.indices {
            discs[index].setRotating(index == current && rendering && recordScroll.bounds.height > 0 &&
                                     !lyricExpanded &&
                                     (presentation.playback.phase == .playing || (presentation.playback.phase == .buffering && presentation.playback.wantsPlayback)) && !UIAccessibility.isReduceMotionEnabled)
        }
        updateTonearm()
    }

    func updateTonearm() {
        let playback = presentation.playback
        let engaged = playback.phase == .playing || playback.phase == .buffering ||
            playback.phase == .preparing || (playback.navigationTask != nil && playback.wantsPlayback)
        if records.phase != .idle, recordScroll.bounds.width > 0 {
            let page = recordScroll.contentOffset.x / recordScroll.bounds.width
            let nearest = min(2, max(0, page.rounded()))
            tonearm.setContactProgress(engaged ? max(0, 1 - abs(page - nearest) * 2) : 0)
        } else {
            tonearm.setPlaying(engaged)
        }
    }

    deinit {
        blurTask?.cancel()
        lyricAutoReturnTask?.cancel()
    }

    func cancelLyricAutoReturn() { lyricAutoReturnTask?.cancel(); lyricAutoReturnTask = nil }
    func scheduleLyricAutoReturn() {
        cancelLyricAutoReturn()
        guard rendering, lyricExpanded, lyricSelection.isManual else { return }
        let expectedFence = lyricSelection.fence
        lyricAutoReturnTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled, self.rendering, self.lyricExpanded, self.lyricSelection.isManual,
                  !self.lyricTable.isDragging, !self.lyricTable.isDecelerating, self.lyricSelection.fence == expectedFence else { return }
            self.resumeLyricFollowing()
        }
    }
}
#endif
