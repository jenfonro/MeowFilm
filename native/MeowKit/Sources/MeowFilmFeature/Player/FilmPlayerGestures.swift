import Foundation
#if os(iOS)
import UIKit

@MainActor
extension FilmPlayerViewController {
    func configureVideoGestures() {
        singleTap = UITapGestureRecognizer(target: self, action: #selector(tapVideo(_:)))
        doubleTap = UITapGestureRecognizer(target: self, action: #selector(tapVideo(_:)))
        doubleTap.numberOfTapsRequired = 2
        videoPinch = UIPinchGestureRecognizer(target: self, action: #selector(pinchVideo(_:)))
        videoPinch.delegate = self
        video.addGestureRecognizer(videoPinch)
        videoPan = UIPanGestureRecognizer(target: self, action: #selector(panVideo(_:)))
        videoPan.maximumNumberOfTouches = 1
        hold = UILongPressGestureRecognizer(target: self, action: #selector(holdVideo(_:)))
        hold.minimumPressDuration = 0.4
        singleTap.require(toFail: doubleTap)
        for tap in [singleTap!, doubleTap!] {
            tap.require(toFail: videoPan)
            tap.require(toFail: hold)
        }
        for gesture in [singleTap!, doubleTap!, videoPan!, hold!] as [UIGestureRecognizer] {
            gesture.require(toFail: edgeDismissTransition.edgeGesture)
            gesture.delegate = self
            if gesture === videoPan { view.addGestureRecognizer(gesture) }
            else if gesture === singleTap { view.addGestureRecognizer(gesture) }
            else { video.addGestureRecognizer(gesture) }
        }
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard canUseVideoGestures else { return false }
        if interaction.panel == .settings {
            guard gestureRecognizer === singleTap else { return false }
            let location = touch.location(in: view)
            if !settingsDrawerContainer.isHidden, settingsDrawerContainer.frame.contains(location) {
                return false
            }
            if !infoPanel.isHidden, infoPanel.frame.contains(location) { return false }
            let centerFrame = centerPlayButton.convert(centerPlayButton.bounds, to: view)
            if !centerPlayButton.isHidden, centerFrame.contains(location) { return false }
            if let hit = view.hitTest(location, with: nil), hit is UIControl { return false }
            return true
        }
        let point = touch.location(in: isShortVideo ? view : video)
        let bounds = isShortVideo ? view.bounds : video.bounds
        let safeInsets = isShortVideo ? view.safeAreaInsets : video.safeAreaInsets
        let leftEdgeInset = max(20, safeInsets.left)
        let rightEdgeInset = isShortVideo ? 0 : max(20, safeInsets.right)
        guard point.x > leftEdgeInset, point.x < bounds.width - rightEdgeInset,
              point.y > 20, point.y < bounds.height - 20 else { return false }
        if let hit = view.hitTest(touch.location(in: view), with: nil) {
            if gestureRecognizer === singleTap && interaction.panel == .settings { return true }
            guard hit === video || hit.isDescendant(of: video) || (gestureRecognizer === videoPan && (hit === shortVideoPager || hit.isDescendant(of: shortVideoPager))) else { return false }
            var ancestor: UIView? = hit
            while let current = ancestor, current !== video {
                if current is UIControl { return false }
                ancestor = current.superview
            }
        }
        return true
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard canUseVideoGestures else { return false }
        if isShortVideo && gestureRecognizer === doubleTap { return false }
        if isInteractionLocked {
            return gestureRecognizer === singleTap
        }
        if hasOpenOverlayPanel { return gestureRecognizer === singleTap }
        if gestureRecognizer === hold || gestureRecognizer === videoPan {
            guard isShortVideo || model.controlIdentity != nil else { return false }
        }
        if gestureRecognizer === videoPinch {
            return !isShortVideo && !isInteractionLocked && isLandscapeMode && model.controlIdentity != nil
        }
        if gestureRecognizer === videoPan {
            let preferences = model.playerPreferences
            return (isShortVideo && preferences.swipeEpisodes) || (model.controlIdentity != nil && (preferences.swipeSeek || (!isShortVideo && (preferences.swipeBrightness || preferences.swipeVolume))))
        }
        return true
    }

    var canUseVideoGestures: Bool {
        isPageRendered && !dismissing &&
            openMenus.isEmpty && presentedViewController == nil
    }

    var hasOpenOverlayPanel: Bool { interaction.panel == .settings || interaction.showsInfo }

    @objc private func pinchVideo(_ gesture: UIPinchGestureRecognizer) {
        guard gesture.state == .ended, !isInteractionLocked, isLandscapeMode else { return }
        if gesture.scale > 1.15 { model.setVideoScale(.fill) }
        else if gesture.scale < 0.85 { model.setVideoScale(.fit) }
    }

    @objc private func tapVideo(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, canUseVideoGestures else { return }
        if interaction.panel == .settings { dispatch(.closePanel); showControls(); return }
        if isInteractionLocked { toggleLockButtonVisibility(); return }
        if interaction.showsInfo { dispatch(.setInfo(false)); showControls(); return }
        let region = FilmPlayerScreenRegion(x: Double(gesture.location(in: video).x), width: Double(video.bounds.width))
        if isShortVideo { dispatch(.playPause); return }
        let kind: TapKind = gesture === doubleTap ? .double : .single
        dispatch(.tapVideo(region: region, tap: kind))
    }

    @objc private func holdVideo(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: video)
        let choices = model.availableRates.filter { $0 >= 1.5 && $0 <= 3 }
        switch gesture.state {
        case .began:
            guard canUseVideoGestures, !hasOpenOverlayPanel else { return }
            holdOrigin = point
            holdAnchorX = point.x
            if !holdLocked { holdSelection = 2; dispatch(.beginHold(rate: 2)) }
            holdOriginRate = holdSelection
        case .changed, .ended: break
        case .cancelled, .failed:
            if holdLocked { holdBadge.show(choices, selected: holdSelection, text: "") }
            else { dispatch(.endHold) }
            holdLockHint.isHidden = true
            return
        default: return
        }
        guard let token = holdToken, !choices.isEmpty else { return }
        let dy = point.y - holdOrigin.y
        while point.x - holdAnchorX >= 44 {
            holdAnchorX += 44
            if let index = choices.firstIndex(of: holdSelection), index + 1 < choices.count {
                holdSelection = choices[index + 1]
                model.updateTemporaryRate(token, rate: holdSelection)
                if model.playerPreferences.hapticHold { feedback.selectionChanged() }
            }
        }
        while holdAnchorX - point.x >= 44 {
            holdAnchorX -= 44
            if let index = choices.firstIndex(of: holdSelection), index > 0 {
                holdSelection = choices[index - 1]
                model.updateTemporaryRate(token, rate: holdSelection)
                if model.playerPreferences.hapticHold { feedback.selectionChanged() }
            }
        }
        if (holdSelection == choices.last && point.x > holdAnchorX) ||
            (holdSelection == choices.first && point.x < holdAnchorX) { holdAnchorX = point.x }
        let exit = holdLocked && dy >= 92
        let lock = !holdLocked && dy <= -92
        if gesture.state == .ended {
            if exit || (!holdLocked && !lock) {
                holdLockHint.isHidden = true
                dispatch(.endHold)
                if exit {
                    let rate = model.media.preferredRate.formatted(.number.precision(.fractionLength(0...2)))
                    holdBadge.show([], selected: 0, text: "已恢复 \(rate) 倍速播放")
                    holdLockHint.isHidden = true
                }
                return
            }
            holdLocked = true
        }
        if gesture.state == .ended { holdLockHint.isHidden = true }
        else { holdLockHint.show(locked: holdLocked, willToggle: lock || exit) }
        holdBadge.show(choices, selected: holdSelection, text: "")
    }

    @objc private func panVideo(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view)
        switch gesture.state {
        case .began:
            guard canUseVideoGestures, !hasOpenOverlayPanel, isShortVideo || model.controlIdentity != nil,
                  let identity = model.controlIdentity ?? (isShortVideo ? model.shortVideoControlIdentity : nil),
                  let screen = view.window?.screen else { return }
            let state = model.mediaState
            let point = gesture.location(in: view)
            hasExitedCancelZone = !isInsidePreview(CGPoint(x: point.x - translation.x, y: point.y - translation.y))
            shortVideoDrag = nil
            panInteraction = FilmPlayerPanInteraction(identity: identity, preferences: model.playerPreferences,
                region: .init(x: Double(gesture.location(in: isShortVideo ? view : video).x - translation.x),
                              width: Double(isShortVideo ? view.bounds.width : video.bounds.width)),
                shortVideo: isShortVideo,
                initialPosition: state.position, duration: state.duration,
                initialVolume: state.volume, initialBrightness: Double(screen.brightness))
            if translation.x != 0 || translation.y != 0 {
                handlePanChanged(translation: translation)
            }
        case .changed:
            guard canUseVideoGestures, !hasOpenOverlayPanel,
                  isShortVideo || panInteraction?.identity == model.controlIdentity else {
                cancelVideoGestures(); return
            }
            handlePanChanged(translation: translation)
        case .ended:
            if shortVideoDrag == true {
                let velocity = gesture.velocity(in: view).y
                let height = Double(isShortVideo ? view.bounds.height : video.bounds.height)
                let moved = Double(translation.y)
                let forward = moved < 0
                let shouldSwitch = forward
                    ? (moved <= -min(110, height * 0.16) && velocity <= 180) || (velocity <= -460 && moved <= -24)
                    : (moved >= min(110, height * 0.16) && velocity >= -180) || (velocity >= 460 && moved >= 24)
                shortVideoDrag = nil
                panInteraction = nil
                let canSwitch = forward ? shortVideoPager.canNext : shortVideoPager.canPrevious
                if shouldSwitch && canSwitch { model.pauseAudioForShortVideoSlide() }
                settleShortVideo(forward: shouldSwitch && canSwitch ? forward : nil, velocityY: velocity)
                if shouldSwitch && !canSwitch { dispatch(.episodeStep(forward: forward)) }
                return
            }
            shortVideoDrag = nil
            updatePan(translation: translation)
            guard var interaction = panInteraction else { return }
            finishAdjustmentGesture()
            panInteraction = nil
            let cancelled = !canUseVideoGestures || hasOpenOverlayPanel
            switch interaction.finish(cancelled: cancelled, current: model.controlIdentity) {
            case .seek: break
            case .episode(let next):
                if isShortVideo, model.playerPreferences.swipeEpisodes { dispatch(.episodeStep(forward: next)) }
            case nil: break
            }
            if cancelled { self.dispatch(.cancelGesture) }
            else { panStartBrightness = nil; self.dispatch(.endSeek) }
            continuePendingShortVideoAutoAdvance()
        case .cancelled, .failed:
            let wasShortVideoDrag = shortVideoDrag == true
            shortVideoDrag = nil
            finishAdjustmentGesture()
            panInteraction = nil
            if wasShortVideoDrag { settleShortVideo(forward: nil) }
            else { continuePendingShortVideoAutoAdvance() }
            self.dispatch(.cancelGesture)
        default: break
        }
    }

    private func handlePanChanged(translation: CGPoint) {
        if shortVideoDrag == nil, translation.x != 0 || translation.y != 0 {
            if isShortVideo, abs(translation.y) > abs(translation.x) {
                shortVideoDrag = model.playerPreferences.swipeEpisodes
                if shortVideoDrag == true {
                    beginShortVideoInteractiveDrag()
                }
            } else {
                shortVideoDrag = false
            }
        }
        if shortVideoDrag == true {
            shortVideoPager.follow(translation.y, canPrevious: shortVideoPager.canPrevious, canNext: shortVideoPager.canNext)
        } else if shortVideoDrag == false {
            updatePan(translation: translation)
        }
    }

    private func updatePan(translation: CGPoint) {
        if shortVideoDrag == true { return }
        guard var interaction = panInteraction, interaction.identity == model.controlIdentity else { return }
        let previousMode = interaction.mode
        let change = interaction.update(x: Double(translation.x), y: Double(translation.y),
                                        width: Double(isShortVideo ? view.bounds.width : video.bounds.width),
                                        height: Double(isShortVideo ? view.bounds.height : video.bounds.height))
        panInteraction = interaction
        if shortVideoDrag == true { return }
        if previousMode == nil {
            let preferences = interaction.preferences
            let haptic: Bool
            switch interaction.mode {
            case .seek: haptic = preferences.hapticSeek
            case .volume: haptic = preferences.hapticVolume
            case .brightness: haptic = preferences.hapticBrightness
            default: haptic = false
            }
            switch interaction.mode {
            case .seek: self.dispatch(.beginSeek(target: interaction.initialPosition, haptic: true))
            case .volume, .brightness: self.dispatch(.panFeedbackStarted(haptic: haptic))
            default: break
            }
            if interaction.mode == .brightness { panStartBrightness = view.window?.screen.brightness }
        }
        switch change {
        case .seek(let target):
            let point = videoPan.location(in: view)
            if !isInsidePreview(point) { hasExitedCancelZone = true }
            let cancelling = hasExitedCancelZone && isInsidePreview(point)
            if case .idle = self.interaction.seek { self.dispatch(.beginSeek(target: target, haptic: true)) }
            self.dispatch(.moveSeek(target: target, cancelling: cancelling))
        case .volume(let volume):
            dispatch(.volumeChanged(value: volume))
        case .brightness(let brightness):
            dispatch(.brightnessChanged(value: brightness))
        case nil: break
        }
    }

    var isLandscapeMode: Bool {
        guard interaction.orientationPreference == .landscape, !isShortVideo else { return false }
        return view.window?.windowScene?.interfaceOrientation.isLandscape == true
    }

    func cancelVideoGestures() {
        guard !cancellingVideoGestures else { return }
        cancellingVideoGestures = true
        defer { cancellingVideoGestures = false }
        dispatch(.cancelGesture)
        for gesture in [singleTap, doubleTap, videoPan, hold] as [UIGestureRecognizer?] {
            guard let gesture else { continue }
            gesture.isEnabled = false
            gesture.isEnabled = true
        }
    }

    func restoreBrightness() {
        if let brightnessScreen, let originalBrightness { brightnessScreen.brightness = originalBrightness }
        brightnessScreen = nil; originalBrightness = nil
    }
}
#endif

struct FilmPlayerControlIdentity: Equatable, Sendable {
    let sessionID: UUID
    let occurrenceID: String
}

enum FilmPlayerScreenRegion: Equatable, Sendable {
    case left, center, right

    init(x: Double, width: Double) {
        if x < width / 3 { self = .left }
        else if x < width * 2 / 3 { self = .center }
        else { self = .right }
    }
}

/// One gesture locks one operation, including a disabled operation. It cannot
/// become a seek or an episode switch after initially changing volume/brightness.
struct FilmPlayerPanInteraction {
    enum Mode: Equatable {
        case none, seek, brightness, volume, episodes
    }
    enum Change: Equatable {
        case seek(Double), brightness(Double), volume(Double)
    }
    enum Completion: Equatable {
        case seek(Double), episode(next: Bool)
    }

    let identity: FilmPlayerControlIdentity
    let preferences: FilmPlayerPreferences
    let region: FilmPlayerScreenRegion
    let shortVideo: Bool
    let initialPosition: Double
    let duration: Double
    let initialVolume: Double
    let initialBrightness: Double
    private(set) var mode: Mode?
    private(set) var previewPosition: Double?
    private var verticalTranslation: Double = 0
    private var height: Double = 0

    init(identity: FilmPlayerControlIdentity, preferences: FilmPlayerPreferences,
         region: FilmPlayerScreenRegion, shortVideo: Bool,
         initialPosition: Double, duration: Double, initialVolume: Double, initialBrightness: Double) {
        self.identity = identity; self.preferences = preferences; self.region = region
        self.shortVideo = shortVideo; self.initialPosition = initialPosition; self.duration = duration
        self.initialVolume = initialVolume; self.initialBrightness = initialBrightness
    }

    mutating func update(x: Double, y: Double, width: Double, height: Double) -> Change? {
        guard width > 0, height > 0, x.isFinite, y.isFinite else { return nil }
        if mode == nil {
            guard x != 0 || y != 0 else { return nil }
            if abs(x) >= abs(y) {
                mode = preferences.swipeSeek && duration > 0 ? .seek : Mode.none
            } else if shortVideo {
                mode = preferences.swipeEpisodes ? .episodes : Mode.none
            } else {
                switch region {
                case .left: mode = preferences.swipeBrightness ? .brightness : Mode.none
                case .right: mode = preferences.swipeVolume ? .volume : Mode.none
                case .center: mode = Mode.none
                }
            }
        }
        verticalTranslation = y; self.height = height
        switch mode {
        case .seek:
            let position = min(duration, max(0, initialPosition + x / width * min(180.0, duration)))
            previewPosition = position
            return .seek(position)
        case .brightness, .volume:
            let travel = max(180.0, height * 0.65)
            if mode == .brightness { return .brightness(min(1, max(0, initialBrightness - y / travel))) }
            return .volume(min(1, max(0, initialVolume - y / travel)))
        default: return nil
        }
    }

    mutating func finish(cancelled: Bool, current: FilmPlayerControlIdentity?) -> Completion? {
        defer { mode = Mode.none; previewPosition = nil }
        guard !cancelled, identity == current else { return nil }
        if mode == .seek, let previewPosition { return .seek(previewPosition) }
        if mode == .episodes, abs(verticalTranslation) >= max(44, height * 0.2) {
            return .episode(next: verticalTranslation < 0)
        }
        return nil
    }
}
