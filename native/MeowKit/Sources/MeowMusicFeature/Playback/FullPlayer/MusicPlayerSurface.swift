#if os(iOS)
import MeowContracts
import MeowMusicPlatform
import UIKit
import Combine
import MeowUI

/// One dock element morphs between capsule and card. It never enters a page.
@MainActor
public final class MusicPlayerSurface: UIView, UIGestureRecognizerDelegate, PageDockPlayerHosting {
    public enum Form { case compact, card }
    public private(set) var form = Form.compact
    public var onPresent: ((MusicPlaybackDestination) -> Void)?
    public var onMore: (() -> Void)?
    public var onSources: (() -> Void)?
    public var onPrepareDockLayoutChange: (() -> Void)?
    public var onDockLayoutChange: (() -> Void)?
    public var dockView: UIView { self }
    public var isDockVisible: Bool { !isHidden }
    public override var isHidden: Bool {
        didSet {
            if oldValue != isHidden {
                updateVisibility()
                onDockLayoutChange?()
            }
        }
    }
    private let presentation: MusicPlayerPresentationController
    private let cover = UIButton(type: .custom)
    private let cardCover = UIButton(type: .custom)
    private let artworkHost = UIView()
    private let controls: MusicPlaybackControlsView
    private let cardBackground: MusicPlayerBackgroundView
    private var morphAnimator: UIViewPropertyAnimator?
    private var titleTransition = MusicRecordTransition()
    private var titleNavigation: Task<Void, Never>?
    private var titleSelectedRevision: Int?
    private var titleSwipeSize = CGSize.zero
    private var titleSwipeMoved = false
    private let bodyTap = UITapGestureRecognizer()
    private let titlePan = UIPanGestureRecognizer()
    private var subscriptions: [AnyCancellable] = []
    private var foreground = false
    private var outsideInteraction: MusicDockInteractionObserver?
    public var moreAnchor: UIView { controls.moreAnchor }
    public var queueFeedbackTargetView: UIView? {
        guard window != nil, foreground, !isHidden, alpha > 0.01, !presentation.isFullPlayerPresented else {
            return nil
        }
        return controls.activeQueueButton
    }
    public var queueFeedbackIconColor: UIColor {
        UIColor(presentation.controlTheme(dark: traitCollection.userInterfaceStyle == .dark).muted)
    }

    public func playQueueReceiveFeedback() {
        guard queueFeedbackTargetView != nil else { return }
        controls.playQueueReceiveFeedback()
    }

    public init(presentation: MusicPlayerPresentationController) {
        self.presentation = presentation
        controls = MusicPlaybackControlsView(presentation: presentation, layout: .compact)
        cardBackground = MusicPlayerBackgroundView(
            style: .card,
            palette: presentation.appearance.effectivePalette,
            dark: UITraitCollection.current.userInterfaceStyle == .dark
        )
        super.init(frame: .zero)
        foreground = UIApplication.shared.applicationState == .active
        isOpaque = true
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.12
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: 3)
        accessibilityIdentifier = "music.miniPlayer.surface"
        cardBackground.alpha = 0
        cardBackground.isUserInteractionEnabled = false
        cardBackground.accessibilityElementsHidden = true
        addSubview(cardBackground)
        artworkHost.clipsToBounds = true
        addSubview(artworkHost)
        for (button, name) in [(cover, "open"), (cardCover, "card.open")] {
            button.imageView?.contentMode = .scaleAspectFill
            button.imageView?.layer.minificationFilter = .trilinear
            button.contentHorizontalAlignment = .fill
            button.contentVerticalAlignment = .fill
            button.clipsToBounds = true
            button.accessibilityLabel = "打开播放器"
            button.accessibilityIdentifier = "music.miniPlayer." + name
            button.addAction(UIAction { [weak self] _ in self?.presentPlayer() }, for: .touchUpInside)
            artworkHost.addSubview(button)
        }
        cardCover.alpha = 0
        cardCover.isUserInteractionEnabled = false
        cardCover.accessibilityElementsHidden = true
        controls.clipsToBounds = true
        addSubview(controls)
        controls.onPresent = { [weak self] in self?.onPresent?($0) }
        controls.onMore = { [weak self] in self?.onMore?() }
        controls.onSources = { [weak self] in self?.onSources?() }
        controls.onCollapse = { [weak self] in self?.collapse() }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (view: MusicPlayerSurface, _: UITraitCollection) in view.updateFontLayout()
        }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
            (view: MusicPlayerSurface, _: UITraitCollection) in view.updateBackground()
        }
        bodyTap.addTarget(self, action: #selector(presentPlayer))
        bodyTap.delegate = self
        addGestureRecognizer(bodyTap)
        titlePan.addTarget(self, action: #selector(panTitle(_:)))
        titlePan.maximumNumberOfTouches = 1
        titlePan.delegate = self
        addGestureRecognizer(titlePan)
        bodyTap.require(toFail: titlePan)
        subscriptions = [
            presentation.$dockState.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateForm(); self?.updateVisibility() },
            presentation.$isFullPlayerPresented.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateVisibility() },
            presentation.metadata.$artwork.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateArtwork() },
            presentation.appearance.$effectivePalette.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateBackground() },
            presentation.playback.$phase.receive(on: RunLoop.main).sink { [weak self] _ in self?.reconcileTitleSwipe() },
            presentation.queue.$queueState.receive(on: RunLoop.main).sink { [weak self] _ in self?.reconcileTitleSwipe() }
        ]
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.willResignActiveNotification] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: RunLoop.main)
                .sink { [weak self] notification in
                    self?.foreground = notification.name == UIApplication.didBecomeActiveNotification
                    self?.updateVisibility()
                }
                .store(in: &subscriptions)
        }
        updateArtwork()
        updateBackground()
        updateForm()
    }

    @available(*, unavailable)
    required public init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public var dockHeight: CGFloat {
        CGFloat(form == .card ? controls.miniLayout.expandedHeight : controls.miniLayout.compactHeight)
    }
    public var compactDockHeight: CGFloat { CGFloat(controls.miniLayout.compactHeight) }

    public func collapseDockIfExpanded() { collapse() }

    public func collapse() { presentation.collapseDock() }

    public func observeOutsideInteractions(in host: UIView) {
        let observer = outsideInteraction ?? MusicDockInteractionObserver(surface: self)
        outsideInteraction = observer
        host.addGestureRecognizer(observer)
    }

    func interactOutside() { presentation.interactOutsideDock() }

    @objc func presentPlayer() {
        cancelTitleSwipe()
        collapse()
        onPresent?(.player)
    }

    @objc func panTitle(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            guard canBeginTitleSwipe else { return }
            cancelTitleSwipe()
            titleTransition.synchronize(current: presentation.queue.current,
                previous: presentation.queue.recordPreview(.previous), next: presentation.queue.recordPreview(.next))
            guard titleTransition.begin(presentation.fence) else { return }
            titleSwipeSize = bounds.size
            let initialX = gesture.translation(in: self).x
            titleSwipeMoved = initialX != 0
            controls.beginTitleSwipe(previous: titleTransition.slots[titleTransition.neighbor(.previous)].entry,
                                     next: titleTransition.slots[titleTransition.neighbor(.next)].entry)
            controls.titleSwipe.move(to: initialX)
        case .changed:
            reconcileTitleSwipe()
            guard titleTransition.phase == .dragging else { return }
            let translationX = gesture.translation(in: self).x
            if translationX != 0 { titleSwipeMoved = true }
            controls.titleSwipe.move(to: translationX)
        case .ended:
            reconcileTitleSwipe()
            guard titleTransition.phase == .dragging else { return }
            let translationX = gesture.translation(in: self).x
            if translationX != 0 { titleSwipeMoved = true }
            controls.titleSwipe.move(to: translationX)
            let offset = controls.titleSwipe.offset
            let direction: MusicDirection
            if offset != 0 {
                direction = offset < 0 ? .next : .previous
            } else if !titleSwipeMoved {
                let velocity = gesture.velocity(in: self)
                guard abs(velocity.x) > 0.5, abs(velocity.x) > abs(velocity.y) * 1.15 else {
                    returnTitleSwipe()
                    return
                }
                direction = velocity.x < 0 ? .next : .previous
            } else {
                returnTitleSwipe()
                return
            }
            guard direction == .next ? presentation.playback.canNext : presentation.playback.canPrevious else {
                returnTitleSwipe()
                return
            }
            guard let token = titleTransition.request(direction, fence: presentation.fence) else { return }
            controls.titleSwipe.showOutgoing()
            let accepted = presentation.playback.requestNavigation(direction, onSelection: { [weak self] entry in
                guard let self else { return }
                self.reconcileTitleSwipe()
                guard self.titleTransition.selected(entry, token: token, current: self.presentation.fence) else { return }
                self.titleSelectedRevision = self.presentation.queue.queueState.revision
                self.controls.updateIncomingTitle(entry, direction: direction)
                self.finishTitleSwipe(token)
            }, onCompletion: { [weak self] in
                guard let self, self.titleTransition.token == token else { return }
                self.reconcileTitleSwipe()
                if self.titleTransition.phase == .awaiting { self.returnTitleSwipe() }
            })
            if accepted {
                titleNavigation = presentation.playback.navigationTask
                controls.titleSwipe.settle(toward: direction, animated: animatesTitleSwipe) { [weak self] in
                    self?.finishTitleSwipe(token)
                }
            } else { returnTitleSwipe() }
        case .cancelled, .failed:
            cancelTitleSwipe()
        default: break
        }
    }

    private var canBeginTitleSwipe: Bool {
        form == .compact && morphAnimator == nil && window != nil && foreground && !isHidden &&
            !presentation.isFullPlayerPresented && presentation.playback.canNavigate &&
            titleTransition.phase != .dragging && titleTransition.phase != .awaiting
    }

    private func isHorizontalSwipe(_ pan: UIPanGestureRecognizer) -> Bool {
        let velocity = pan.velocity(in: self)
        if abs(velocity.x) > 0.5 || abs(velocity.y) > 0.5 {
            return abs(velocity.x) > abs(velocity.y) * 1.15
        }
        let translation = pan.translation(in: self)
        return abs(translation.x) > abs(translation.y) * 1.15
    }

    public override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === titlePan else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        return canBeginTitleSwipe && isHorizontalSwipe(titlePan)
    }

    private var animatesTitleSwipe: Bool {
        window != nil && foreground && UIView.areAnimationsEnabled && !UIAccessibility.isReduceMotionEnabled
    }

    private func reconcileTitleSwipe() {
        guard titleTransition.phase != .idle else { return }
        if presentation.playback.isClosed || !titleTransition.accepts(presentation.fence) ||
            (titleTransition.phase == .dragging && !presentation.playback.canNavigate) ||
            (titleTransition.phase == .awaiting && titleNavigation != nil && titleNavigation != presentation.playback.navigationTask) ||
            (titleTransition.selectedID != nil && titleTransition.selectedID != presentation.queue.current?.id) {
            cancelTitleSwipe()
        }
    }

    private func finishTitleSwipe(_ token: MusicRecordTransition.Command) {
        reconcileTitleSwipe()
        guard !controls.titleSwipe.isAnimating,
              titleTransition.finish(token, currentID: presentation.queue.current?.id) else { return }
        titleNavigation = nil
        titleSelectedRevision = nil
        titleSwipeMoved = false
        controls.endTitleSwipe()
    }

    private func returnTitleSwipe() {
        guard let token = titleTransition.returnToOrigin() else { return }
        controls.titleSwipe.settle(toward: nil, animated: animatesTitleSwipe) { [weak self] in
            self?.finishTitleSwipe(token)
        }
    }

    private func cancelTitleSwipe() {
        guard titleTransition.phase != .idle else { return }
        titleTransition.cancel()
        titleNavigation = nil
        titleSelectedRevision = nil
        titleSwipeMoved = false
        controls.endTitleSwipe()
    }

    func isPlayerBody(_ touchedView: UIView?) -> Bool {
        var view = touchedView
        while let current = view {
            if current is UIControl { return false }
            if current === self { return true }
            view = current.superview
        }
        return false
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        isPlayerBody(touch.view)
    }

    public func interruptDockMorph() {
        guard let animator = morphAnimator else { return }
        morphAnimator = nil
        animator.stopAnimation(false)
        animator.finishAnimation(at: .current)
        layer.removeAnimation(forKey: "dock.shadow")
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            foreground = UIApplication.shared.applicationState == .active
            updateFontLayout()
        }
        if window == nil, let animator = morphAnimator {
            morphAnimator = nil
            animator.stopAnimation(false)
            animator.finishAnimation(at: .end)
            layer.removeAnimation(forKey: "dock.shadow")
        }
        updateVisibility()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        cardBackground.frame = bounds
        artworkHost.frame = bounds
        controls.frame = bounds
        controls.layoutIfNeeded()
        layer.cornerRadius = form == .compact ? bounds.height / 2 : 24
        cardBackground.layer.cornerRadius = layer.cornerRadius
        artworkHost.layer.cornerRadius = layer.cornerRadius
        controls.layer.cornerRadius = layer.cornerRadius
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: layer.cornerRadius).cgPath
        let metrics = controls.miniLayout
        // The capsule cover stays at the bottom while card presentation follows the top.
        cover.frame = CGRect(x: 8, y: bounds.height - CGFloat(metrics.compactHeight - metrics.compactArtworkTop),
                             width: 42, height: 42)
        cover.layer.cornerRadius = 21
        cardCover.frame = CGRect(x: 16, y: 16,
                                 width: 84, height: 84)
        cardCover.layer.cornerRadius = 10
        if titleTransition.phase != .idle, bounds.size != titleSwipeSize { cancelTitleSwipe() }
    }

    private func updateForm() {
        let target: Form = presentation.dockExpanded ? .card : .compact
        guard form != target else { return }
        cancelTitleSwipe()
        let interrupted = morphAnimator != nil
        if !interrupted {
            onPrepareDockLayoutChange?()
        }
        let shadow = layer.presentation()?.shadowPath ?? layer.shadowPath
        interruptDockMorph()
        let curve = MusicMiniPlayerMorph(expanded: target == .card)
        let duration = window == nil || UIAccessibility.isReduceMotionEnabled ? 0 : curve.duration
        let animator = UIViewPropertyAnimator(
            duration: duration,
            controlPoint1: CGPoint(x: curve.x1, y: curve.y1), controlPoint2: CGPoint(x: curve.x2, y: curve.y2))
        morphAnimator = animator
        let expanding = target == .card
        UIView.performWithoutAnimation {
            self.controls.setLayout(expanding ? .card : .compact, compatibleWith: self.traitCollection, updateAlpha: duration == 0)
            for (button, visible) in [(self.cover, !expanding), (self.cardCover, expanding)] {
                button.isUserInteractionEnabled = visible
                button.accessibilityElementsHidden = !visible
                if duration == 0 { button.alpha = visible ? 1 : 0 }
            }
        }
        animator.addAnimations { [weak self] in
            guard let self else { return }
            self.form = target
            self.cardBackground.alpha = expanding ? 1 : 0
            self.onDockLayoutChange?()
            self.setNeedsLayout()
            self.layoutIfNeeded()
            if duration > 0 {
                UIView.animateKeyframes(withDuration: 0, delay: 0, options: [], animations: {
                    if expanding {
                        UIView.addKeyframe(withRelativeStartTime: 0.0, relativeDuration: 0.30) {
                            self.cover.alpha = 0
                            self.controls.setMiniChromeAlpha(compact: 0)
                        }
                        UIView.addKeyframe(withRelativeStartTime: 0.42, relativeDuration: 0.55) {
                            self.cardCover.alpha = 1
                            self.controls.setMiniChromeAlpha(card: 1)
                        }
                    } else {
                        UIView.addKeyframe(withRelativeStartTime: 0.0, relativeDuration: 0.28) {
                            self.cardCover.alpha = 0
                            self.controls.setMiniChromeAlpha(card: 0)
                        }
                        UIView.addKeyframe(withRelativeStartTime: 0.58, relativeDuration: 0.42) {
                            self.cover.alpha = 1
                            self.controls.setMiniChromeAlpha(compact: 1)
                        }
                    }
                })
                if let shadow {
                    let animation = CABasicAnimation(keyPath: "shadowPath")
                    animation.fromValue = shadow
                    animation.toValue = self.layer.shadowPath
                    animation.duration = duration
                    animation.timingFunction = CAMediaTimingFunction(
                        controlPoints: Float(curve.x1), Float(curve.y1), Float(curve.x2), Float(curve.y2))
                    self.layer.add(animation, forKey: "dock.shadow")
                }
            }
        }
        animator.addCompletion { [weak self, weak animator] _ in
            if self?.morphAnimator === animator { self?.morphAnimator = nil }
        }
        animator.startAnimation()
    }


    public func updateVisibility() {
        let visible = window != nil && foreground && !isHidden && !presentation.isFullPlayerPresented
        if !visible { cancelTitleSwipe() }
        controls.setRendering(visible)
    }

    private func updateArtwork() {
        UIView.performWithoutAnimation {
            for button in [cover, cardCover] {
                if button.image(for: .normal) !== presentation.metadata.artwork { button.setImage(presentation.metadata.artwork, for: .normal) }
            }
        }
    }

    private func updateFontLayout() {
        cancelTitleSwipe()
        controls.updateFonts(compatibleWith: traitCollection)
        onDockLayoutChange?()
        setNeedsLayout()
    }

    private func updateBackground() {
        let isDark = traitCollection.userInterfaceStyle == .dark
        let palette = presentation.appearance.effectivePalette
        let theme = PageTheme(colors: palette, dark: isDark)
        backgroundColor = UIColor(theme.surface)
        let placeholder = UIColor(theme.ink).withAlphaComponent(isDark ? 0.12 : 0.06)
        cover.backgroundColor = placeholder
        cardCover.backgroundColor = placeholder
        cardBackground.apply(
            palette: palette,
            dark: isDark,
            animated: foreground && window != nil && !isHidden && presentation.appearance.animatesPaletteChanges
        )
    }
}

/// Observe touch-down, including scroll starts, without recognizing or delaying
/// any gesture. The root container chooses the observation scope.
@MainActor
final class MusicDockInteractionObserver: UIGestureRecognizer {
    private weak var surface: MusicPlayerSurface?

    init(surface: MusicPlayerSurface) {
        self.surface = surface
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    func observeTouch(in view: UIView?) {
        guard let surface, let view, !view.isDescendant(of: surface) else { return }
        surface.interactOutside()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { observeTouch(in: touch.view) }
        state = .failed
    }
}
#endif
