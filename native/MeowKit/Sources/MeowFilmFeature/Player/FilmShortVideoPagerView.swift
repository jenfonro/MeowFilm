#if os(iOS)
import UIKit
import MeowUI

/// Three vertically arranged presentation slots for short-video navigation.
/// Playback ownership remains in FilmPlaybackMedia; this view only presents
/// the already-owned display surfaces, per-page read-only chrome overlays,
/// and manages the page transition.
@MainActor
final class FilmShortVideoPagerView: UIView {
    struct SlotChromeState: Equatable {
        var isVisible: Bool = false
        var controlsVisible: Bool = true
        var title: String = ""
        var timeText: String = "0:00"
        var playedRatio: CGFloat = 0
        var bufferedRatio: CGFloat = 0
        var rateTitle: String = "1.0x"
        var pipEnabled: Bool = false
        var showsLoading: Bool = false
        var loadingMessage: String = "加载片源…"
    }

    /// Read-only per-page chrome overlay visually matching `FilmPlayerViewController`'s
    /// portrait short-video top/bottom bars and centered cold-loading indicator.
    /// Pure UIKit, regular font weight only, zero touch interception, manual layout.
    @MainActor
    private final class ShortVideoSlotChromeView: UIView {
        private static let backImage = PageIcon.image(.back, size: 24)
        private static let exitImage = PageIcon.image(.shortVideoExit, size: 22)
        private static let settingsImage = PageIcon.image(.settings, size: 22)
        private static let pipImage: UIImage = {
            let symbol = PageIcon.system(.pip)
            let canvas = CGSize(width: 22, height: 22)
            let width = symbol.size.width, height = symbol.size.height
            return UIGraphicsImageRenderer(size: canvas).image { _ in
                symbol.draw(in: CGRect(x: (canvas.width - width) / 2, y: (canvas.height - height) / 2,
                                       width: width, height: height))
            }.withRenderingMode(.alwaysTemplate)
        }()
        private static let accentColor = UIColor(PageColor(rgb: PageBrandTokens.defaultAccentRGB))

        private let topGradientView = UIView()
        private let topGradientLayer = CAGradientLayer()
        private let bottomGradientView = UIView()
        private let bottomGradientLayer = CAGradientLayer()

        private let topContainer = UIView()
        private let backIcon = UIImageView(image: ShortVideoSlotChromeView.backImage)
        private let titleLabel = UILabel()
        private let exitIcon = UIImageView(image: ShortVideoSlotChromeView.exitImage)
        private let pipIcon = UIImageView(image: ShortVideoSlotChromeView.pipImage)
        private let settingsIcon = UIImageView(image: ShortVideoSlotChromeView.settingsImage)

        private let bottomContainer = UIView()
        private let timeLabel = UILabel()
        private let ratePill = UIView()
        private let rateLabel = UILabel()
        private let trackView = UIView()
        private let bufferView = UIView()
        private let fillView = UIView()
        private let thumbView = UIView()

        private let loadingContainer = UIView()
        private let spinnerView = UIView()
        private let loadingLabel = UILabel()

        private(set) var state = SlotChromeState()
        private var appliedSafeAreaInsets: UIEdgeInsets = .zero
        private var isTransitionVisible = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            accessibilityElementsHidden = true
            isHidden = true
            backgroundColor = .clear

            topGradientLayer.colors = [
                UIColor.black.withAlphaComponent(0.42).cgColor,
                UIColor.black.withAlphaComponent(0.18).cgColor,
                UIColor.clear.cgColor,
            ]
            topGradientLayer.locations = [0, 0.56, 1]
            topGradientLayer.startPoint = CGPoint(x: 0.5, y: 0)
            topGradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
            topGradientView.layer.addSublayer(topGradientLayer)

            bottomGradientLayer.colors = [
                UIColor.clear.cgColor,
                UIColor.black.withAlphaComponent(0.54).cgColor,
                UIColor.black.withAlphaComponent(0.88).cgColor,
            ]
            bottomGradientLayer.locations = [0, 0.46, 1]
            bottomGradientLayer.startPoint = CGPoint(x: 0.5, y: 0)
            bottomGradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
            bottomGradientView.layer.addSublayer(bottomGradientLayer)

            addSubview(topGradientView)
            addSubview(bottomGradientView)
            addSubview(topContainer)
            addSubview(bottomContainer)
            addSubview(loadingContainer)

            for icon in [backIcon, exitIcon, pipIcon, settingsIcon] {
                icon.contentMode = .center
                icon.tintColor = UIColor.white.withAlphaComponent(0.92)
                topContainer.addSubview(icon)
            }
            titleLabel.font = .systemFont(ofSize: 17, weight: .regular)
            titleLabel.textColor = .white
            titleLabel.numberOfLines = 1
            titleLabel.lineBreakMode = .byTruncatingTail
            topContainer.addSubview(titleLabel)

            timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            timeLabel.textColor = .white
            bottomContainer.addSubview(timeLabel)

            ratePill.backgroundColor = UIColor(white: 0.07, alpha: 1)
            ratePill.layer.cornerRadius = 12
            ratePill.layer.borderWidth = 1
            ratePill.layer.borderColor = UIColor.white.withAlphaComponent(0.12).cgColor
            rateLabel.font = .systemFont(ofSize: 12, weight: .regular)
            rateLabel.textColor = UIColor.white.withAlphaComponent(0.92)
            rateLabel.textAlignment = .center
            ratePill.addSubview(rateLabel)
            bottomContainer.addSubview(ratePill)

            trackView.backgroundColor = UIColor.white.withAlphaComponent(0.25)
            bufferView.backgroundColor = UIColor.white.withAlphaComponent(0.60)
            fillView.backgroundColor = Self.accentColor
            thumbView.backgroundColor = Self.accentColor
            thumbView.layer.cornerRadius = 6
            for part in [trackView, bufferView, fillView, thumbView] { bottomContainer.addSubview(part) }

            let gradient = CAGradientLayer()
            gradient.type = .conic
            gradient.frame = CGRect(x: 0, y: 0, width: 62, height: 62)
            gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
            gradient.endPoint = CGPoint(x: 0.5, y: 0)
            gradient.colors = [UIColor(white: 1, alpha: 0).cgColor, UIColor(white: 1.0, alpha: 0xB3 / 255.0).cgColor]
            let mask = CAShapeLayer()
            mask.frame = gradient.bounds
            mask.path = UIBezierPath(ovalIn: gradient.bounds.insetBy(dx: 1.5, dy: 1.5)).cgPath
            mask.fillColor = nil
            mask.strokeColor = UIColor.white.cgColor
            mask.lineWidth = 3
            gradient.mask = mask
            spinnerView.layer.addSublayer(gradient)

            loadingLabel.font = .systemFont(ofSize: 15, weight: .regular)
            loadingLabel.textColor = UIColor(red: 248 / 255, green: 250 / 255, blue: 252 / 255, alpha: 245 / 255)
            loadingLabel.textAlignment = .center
            loadingLabel.numberOfLines = 0
            loadingContainer.addSubview(spinnerView)
            loadingContainer.addSubview(loadingLabel)
            loadingContainer.isHidden = true
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            syncSpinnerAnimation()
        }

        func applySafeAreaInsets(_ insets: UIEdgeInsets) {
            guard insets != appliedSafeAreaInsets else { return }
            appliedSafeAreaInsets = insets
            setNeedsLayout()
        }

        func apply(_ next: SlotChromeState) {
            let changed = state != next
            state = next
            if changed {
                if titleLabel.text != next.title { titleLabel.text = next.title }
                if timeLabel.text != next.timeText { timeLabel.text = next.timeText }
                if rateLabel.text != next.rateTitle { rateLabel.text = next.rateTitle }
                if loadingLabel.text != next.loadingMessage { loadingLabel.text = next.loadingMessage }
                pipIcon.tintColor = UIColor.white.withAlphaComponent(next.pipEnabled ? 0.92 : 0.38)
                topGradientView.isHidden = !next.controlsVisible
                topContainer.isHidden = !next.controlsVisible
                bottomGradientView.isHidden = !next.controlsVisible
                bottomContainer.isHidden = !next.controlsVisible
                loadingContainer.isHidden = !next.showsLoading
                setNeedsLayout()
            }
            updateVisibility()
        }

        func setTransitionVisible(_ visible: Bool) {
            guard isTransitionVisible != visible else { return }
            isTransitionVisible = visible
            updateVisibility()
        }

        private func updateVisibility() {
            let shouldShow = isTransitionVisible && state.isVisible
            if isHidden != !shouldShow { isHidden = !shouldShow }
            syncSpinnerAnimation()
        }

        private func syncSpinnerAnimation() {
            let shouldSpin = !isHidden && state.showsLoading && window != nil
            let animating = spinnerView.layer.animation(forKey: "spin") != nil
            if shouldSpin && !animating {
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                if #available(iOS 15, *) {
                    spin.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                }
                spin.toValue = 2 * Double.pi
                spin.duration = 0.9
                spin.repeatCount = .infinity
                spinnerView.layer.add(spin, forKey: "spin")
            } else if !shouldSpin && animating {
                spinnerView.layer.removeAnimation(forKey: "spin")
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let width = bounds.width
            let height = bounds.height
            guard width > 0, height > 0 else { return }
            let safeTop = appliedSafeAreaInsets.top
            let safeBottom = appliedSafeAreaInsets.bottom

            let topFrame = CGRect(x: 8, y: safeTop + 6, width: max(0, width - 16), height: 44)
            topContainer.frame = topFrame
            topGradientView.frame = CGRect(x: 0, y: 0, width: width, height: topFrame.maxY + 16)

            let topWidth = topFrame.width
            backIcon.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
            settingsIcon.frame = CGRect(x: max(0, topWidth - 44), y: 0, width: 44, height: 44)
            pipIcon.frame = CGRect(x: max(0, settingsIcon.frame.minX - 8 - 44), y: 0, width: 44, height: 44)
            exitIcon.frame = CGRect(x: max(0, pipIcon.frame.minX - 8 - 44), y: 0, width: 44, height: 44)
            let titleX: CGFloat = 44 + 8
            let titleWidth = max(0, exitIcon.frame.minX - 8 - titleX)
            titleLabel.frame = CGRect(x: titleX, y: 0, width: titleWidth, height: 44)

            let bottomHeight: CGFloat = 70
            let bottomFrame = CGRect(x: 16, y: max(0, height - safeBottom - bottomHeight),
                                     width: max(0, width - 32), height: bottomHeight)
            bottomContainer.frame = bottomFrame
            let bottomGradientY = max(0, bottomFrame.minY - 72)
            bottomGradientView.frame = CGRect(x: 0, y: bottomGradientY, width: width, height: max(0, height - bottomGradientY))

            let contentX: CGFloat = 10
            let contentWidth = max(0, bottomFrame.width - 20)
            let rateTextSize = rateLabel.sizeThatFits(CGSize(width: 120, height: 24))
            let rateWidth = max(44, ceil(rateTextSize.width) + 20)
            ratePill.frame = CGRect(x: contentX + max(0, contentWidth - rateWidth), y: 7, width: rateWidth, height: 24)
            rateLabel.frame = ratePill.bounds

            let timeSize = timeLabel.sizeThatFits(CGSize(width: max(0, contentWidth - rateWidth - 8), height: 34))
            let timeWidth = min(max(0, contentWidth - rateWidth - 8), ceil(timeSize.width))
            timeLabel.frame = CGRect(x: contentX, y: 2, width: timeWidth, height: 34)

            let barTop: CGFloat = 40
            let barMidY = barTop + 14
            let trackY = barMidY - 2
            let played = min(1, max(0, state.playedRatio))
            let buffered = min(1, max(0, state.bufferedRatio))
            trackView.frame = CGRect(x: contentX, y: trackY, width: contentWidth, height: 4)
            bufferView.frame = CGRect(x: contentX, y: trackY, width: contentWidth * buffered, height: 4)
            let playedWidth = contentWidth * played
            fillView.frame = CGRect(x: contentX, y: trackY, width: playedWidth, height: 4)
            thumbView.frame = CGRect(x: contentX + playedWidth - 6, y: barMidY - 6, width: 12, height: 12)

            let maxLabelWidth = max(0, (width - appliedSafeAreaInsets.left - appliedSafeAreaInsets.right) * 0.7)
            let labelSize = loadingLabel.sizeThatFits(CGSize(width: maxLabelWidth, height: 120))
            let hasMessage = !state.loadingMessage.isEmpty
            let loadingWidth = max(62, ceil(labelSize.width))
            let loadingHeight: CGFloat = hasMessage ? 62 + 10 + ceil(labelSize.height) : 62
            loadingContainer.frame = CGRect(
                x: (width - loadingWidth) / 2,
                y: (height - loadingHeight) / 2,
                width: loadingWidth,
                height: loadingHeight
            )
            spinnerView.frame = CGRect(x: (loadingWidth - 62) / 2, y: 0, width: 62, height: 62)
            loadingLabel.frame = CGRect(x: 0, y: 72, width: loadingWidth, height: hasMessage ? ceil(labelSize.height) : 0)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            topGradientLayer.frame = topGradientView.bounds
            bottomGradientLayer.frame = bottomGradientView.bounds
            CATransaction.commit()
        }
    }

    private final class Slot: UIView {
        let mediaHost = UIView()
        let chromeView = ShortVideoSlotChromeView()
        private(set) var transitionCoverView: UIView?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            mediaHost.backgroundColor = .black
            mediaHost.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            chromeView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(mediaHost)
            addSubview(chromeView)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            mediaHost.frame = bounds
            transitionCoverView?.frame = bounds
            chromeView.frame = bounds
        }

        func setTransitionCover(_ cover: UIView?) {
            transitionCoverView?.removeFromSuperview()
            transitionCoverView = cover
            if let cover {
                cover.isUserInteractionEnabled = false
                cover.frame = bounds
                cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                insertSubview(cover, belowSubview: chromeView)
            }
        }
    }

    private enum TransitionState {
        case idle
        case dragging(offset: CGFloat)
        case settling(direction: Int?, animator: UIViewPropertyAnimator, onSettled: () -> Void)
        case holdingTarget(direction: Int)
    }

    struct DebugState {
        let state: String
        let heldDirection: Int?
        let mountedDirections: [Int]
        let hasTransitionCover: Bool
        let offsetY: CGFloat
        let currentSlotTitle: String
        let previousSlotTitle: String
        let nextSlotTitle: String
        let currentSlotChromeVisible: Bool
        let previousSlotChromeVisible: Bool
        let nextSlotChromeVisible: Bool
        let currentSlotLoading: Bool
        let previousSlotLoading: Bool
        let nextSlotLoading: Bool
    }

    private let previousSlot = Slot(frame: .zero)
    private let currentSlot = Slot(frame: .zero)
    private let nextSlot = Slot(frame: .zero)
    private var transitionState: TransitionState = .idle
    private(set) var canPrevious = false
    private(set) var canNext = false
    var onTransitionActiveChanged: (() -> Void)?

    var isSettling: Bool {
        switch transitionState {
        case .idle, .dragging: return false
        case .settling, .holdingTarget: return true
        }
    }

    var isTransitionActive: Bool {
        switch transitionState {
        case .idle: return false
        case .dragging, .settling, .holdingTarget: return true
        }
    }

    var isHoldingTarget: Bool {
        if case .holdingTarget = transitionState { return true }
        return false
    }

    var currentDragOffset: CGFloat {
        if case .dragging(let offset) = transitionState { return offset }
        return transform.ty
    }

    var debugState: DebugState {
        let state: String
        let heldDirection: Int?
        switch transitionState {
        case .idle: state = "idle"; heldDirection = nil
        case .dragging: state = "dragging"; heldDirection = nil
        case .settling: state = "settling"; heldDirection = nil
        case .holdingTarget(let direction): state = "holdingTarget"; heldDirection = direction
        }
        return DebugState(
            state: state,
            heldDirection: heldDirection,
            mountedDirections: [-1, 1].filter { !targetSlot(for: $0).mediaHost.subviews.isEmpty },
            hasTransitionCover: currentSlot.transitionCoverView != nil,
            offsetY: transform.ty,
            currentSlotTitle: currentSlot.chromeView.state.title,
            previousSlotTitle: previousSlot.chromeView.state.title,
            nextSlotTitle: nextSlot.chromeView.state.title,
            currentSlotChromeVisible: !currentSlot.chromeView.isHidden,
            previousSlotChromeVisible: !previousSlot.chromeView.isHidden,
            nextSlotChromeVisible: !nextSlot.chromeView.isHidden,
            currentSlotLoading: !currentSlot.chromeView.isHidden && currentSlot.chromeView.state.showsLoading,
            previousSlotLoading: !previousSlot.chromeView.isHidden && previousSlot.chromeView.state.showsLoading,
            nextSlotLoading: !nextSlot.chromeView.isHidden && nextSlot.chromeView.state.showsLoading
        )
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        for slot in [previousSlot, currentSlot, nextSlot] { addSubview(slot) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func install(_ view: UIView) {
        let host = currentSlot.mediaHost
        guard view.superview !== host else { return }
        host.addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            view.topAnchor.constraint(equalTo: host.topAnchor),
            view.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }

    func setNeighbors(previous: Bool, next: Bool) {
        canPrevious = previous; canNext = next
    }

    func configureSlotChrome(direction: Int, state: SlotChromeState) {
        slot(for: direction).chromeView.apply(state)
    }

    func mount(_ view: UIView, direction: Int) {
        let host = targetSlot(for: direction).mediaHost
        for mounted in host.subviews where mounted !== view { mounted.removeFromSuperview() }
        guard view.superview !== host else { return }
        view.translatesAutoresizingMaskIntoConstraints = true
        view.frame = host.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(view)
        view.layoutIfNeeded()
    }

    func clearMountedView(direction: Int) {
        for view in targetSlot(for: direction).mediaHost.subviews { view.removeFromSuperview() }
    }

    func syncMountedViews(previous: UIView?, next: UIView?) {
        let heldDirection: Int?
        if case .holdingTarget(let direction) = transitionState { heldDirection = direction }
        else { heldDirection = nil }
        let heldHost = heldDirection.map { targetSlot(for: $0).mediaHost }
        for (direction, view) in [(-1, previous), (1, next)] where direction != heldDirection {
            // Reconciled neighbor offsets can change before the held page commits.
            if let view, heldHost == nil || view.superview !== heldHost {
                mount(view, direction: direction)
            } else {
                clearMountedView(direction: direction)
            }
        }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        applySafeAreaInsetsToSlots()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = bounds.height
        previousSlot.frame = bounds.offsetBy(dx: 0, dy: -height)
        currentSlot.frame = bounds
        nextSlot.frame = bounds.offsetBy(dx: 0, dy: height)
        applySafeAreaInsetsToSlots()
        if case .holdingTarget(let direction) = transitionState {
            transform = CGAffineTransform(translationX: 0, y: targetOffset(for: direction))
        }
    }

    /// Observes a forced settlement after its original completion, then lets the
    /// caller detach the old current output synchronously before taking a cover.
    /// Returns `true` when interrupting a held target so the caller keeps the
    /// promoted slot's chrome snapshot intact on `currentSlot`.
    @discardableResult
    func beginInteractiveDrag(onInterruptCommit: () -> Void, prepareHoldingTargetCover: () -> Void) -> Bool {
        let wasActive = isTransitionActive
        if case .settling(let direction, let animator, let onSettled) = transitionState {
            animator.stopAnimation(true)
            finishSettlement(direction: direction, onSettled: onSettled)
            onInterruptCommit()
        }
        var adoptedHeldTarget = false
        if case .holdingTarget(let direction) = transitionState {
            prepareHoldingTargetCover()
            let sourceSlot = targetSlot(for: direction)
            let host = sourceSlot.mediaHost
            let snapshot = host.subviews.isEmpty ? nil : host.snapshotView(afterScreenUpdates: false)
            let cover = snapshot ?? UIView()
            cover.backgroundColor = .black
            currentSlot.setTransitionCover(cover)
            currentSlot.chromeView.apply(sourceSlot.chromeView.state)
            clearMountedView(direction: direction)
            adoptedHeldTarget = true
        }
        transitionState = .dragging(offset: 0)
        transform = .identity
        syncSlotChromeVisibility()
        if !wasActive { onTransitionActiveChanged?() }
        return adoptedHeldTarget
    }

    func follow(_ dy: CGFloat, canPrevious: Bool, canNext: Bool) {
        guard case .dragging = transitionState else { return }
        let height = bounds.height
        let available = dy > 0 ? canPrevious : canNext
        let limit = available ? height : height * 0.22
        let offset = min(max(available ? dy : dy * 0.25, -limit), limit)
        transitionState = .dragging(offset: offset)
        transform = CGAffineTransform(translationX: 0, y: offset)
    }

    func settle(direction: Int?, initialVelocityY: CGFloat, onSettled: @escaping () -> Void) {
        let wasActive = isTransitionActive
        let target = targetOffset(for: direction)
        let offset: CGFloat
        if case .dragging(let draggedOffset) = transitionState { offset = draggedOffset }
        else if case .idle = transitionState { offset = 0 }
        else { return }
        if UIAccessibility.isReduceMotionEnabled || target == offset {
            finishSettlement(direction: direction, onSettled: onSettled)
            return
        }

        let velocity = CGVector(dx: 0, dy: initialVelocityY / (target - offset))
        let spring = UISpringTimingParameters(dampingRatio: 0.92, initialVelocity: velocity)
        let animator = UIViewPropertyAnimator(duration: 0.24, timingParameters: spring)
        animator.addAnimations { [weak self] in
            self?.transform = CGAffineTransform(translationX: 0, y: target)
        }
        animator.addCompletion { [weak self, weak animator] _ in
            guard let self, let animator,
                  case .settling(let direction, let activeAnimator, let onSettled) = transitionState,
                  activeAnimator === animator else { return }
            finishSettlement(direction: direction, onSettled: onSettled)
        }
        transitionState = .settling(direction: direction, animator: animator, onSettled: onSettled)
        syncSlotChromeVisibility()
        if !wasActive { onTransitionActiveChanged?() }
        animator.startAnimation()
    }

    func completeTargetCommit() {
        currentSlot.setTransitionCover(nil)
        // An earlier held episode can finish while a subsequent gesture is
        // active. Its new display replaces the cover, not the new gesture.
        guard case .holdingTarget = transitionState else { return }
        transitionState = .idle
        transform = .identity
        syncSlotChromeVisibility()
        onTransitionActiveChanged?()
    }

    func resetToIdle() {
        let wasActive = isTransitionActive
        if case .settling(_, let animator, _) = transitionState { animator.stopAnimation(true) }
        currentSlot.setTransitionCover(nil)
        transitionState = .idle
        transform = .identity
        syncSlotChromeVisibility()
        if wasActive { onTransitionActiveChanged?() }
    }

    private func slot(for direction: Int) -> Slot {
        if direction > 0 { return nextSlot }
        if direction < 0 { return previousSlot }
        return currentSlot
    }

    private func targetSlot(for direction: Int) -> Slot {
        direction > 0 ? nextSlot : previousSlot
    }

    private func targetOffset(for direction: Int?) -> CGFloat {
        guard let direction else { return 0 }
        return direction > 0 ? -bounds.height : bounds.height
    }

    private func applySafeAreaInsetsToSlots() {
        let insets = safeAreaInsets
        for slot in [previousSlot, currentSlot, nextSlot] {
            slot.chromeView.applySafeAreaInsets(insets)
        }
    }

    private func syncSlotChromeVisibility() {
        let active = isTransitionActive
        for slot in [previousSlot, currentSlot, nextSlot] {
            slot.chromeView.setTransitionVisible(active)
        }
    }

    private func finishSettlement(direction: Int?, onSettled: () -> Void) {
        let wasActive = isTransitionActive
        if let direction { transitionState = .holdingTarget(direction: direction) }
        else { transitionState = .idle }
        transform = CGAffineTransform(translationX: 0, y: targetOffset(for: direction))
        syncSlotChromeVisibility()
        if wasActive != isTransitionActive { onTransitionActiveChanged?() }
        onSettled()
    }
}
#endif
