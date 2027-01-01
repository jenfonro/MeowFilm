#if os(iOS)
import UIKit

/// The navigation controller is only a page-stack owner. Its bar is hidden and
/// empty; every page paints its own header. Push and pop use app-owned
/// animations so the outgoing page, including its header, moves as one surface.
@MainActor
public final class PageNavigationController: UINavigationController,
    UINavigationControllerDelegate, UIGestureRecognizerDelegate
{
    public var willShowPage: ((UIViewController, Bool) -> Void)?
    public var didShowPage: ((UIViewController) -> Void)?
    public let interactiveBackGesture = UIPanGestureRecognizer()
    public weak var noticeHost: (any PageNoticeHost)? {
        didSet { viewControllers.compactMap { $0 as? PageViewController }.forEach { $0.noticeHost = noticeHost } }
    }

    private enum BackTransitionPhase { case idle, interactive(UIPercentDrivenInteractiveTransition), confirming }
    private static let leadingEdgeBackWidth: CGFloat = 28
    private var backTransition: BackTransitionPhase = .idle

    private func startsNearLeadingEdge(_ gesture: UIGestureRecognizer) -> Bool {
        guard let host = gesture.view else { return false }
        return gesture.location(in: host).x <= Self.leadingEdgeBackWidth
    }

    /// Each page observes the theme provider itself; the stack keeps no theme state.
    public init() {
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func viewDidLoad() {
        super.viewDidLoad()
        delegate = self
        view.backgroundColor = .clear
        setNavigationBarHidden(true, animated: false)
        interactiveBackGesture.addTarget(self, action: #selector(backPanned))
        interactiveBackGesture.delegate = self
        interactiveBackGesture.maximumNumberOfTouches = 1
        view.addGestureRecognizer(interactiveBackGesture)
        disableSystemPopGestures()
    }

    /// The bar stays hidden, so the visible page decides the status bar style.
    public override var childForStatusBarStyle: UIViewController? { topViewController }
    public override var childForStatusBarHidden: UIViewController? { topViewController }

    public override func pushViewController(_ viewController: UIViewController, animated: Bool) {
        guard transitionCoordinator == nil else { return }
        PagePopupMenu.dismissActive(animated: false)
        (viewController as? PageViewController)?.noticeHost = noticeHost
        super.pushViewController(viewController, animated: animated)
        disableSystemPopGestures()
    }

    public override func popViewController(animated: Bool) -> UIViewController? {
        guard transitionCoordinator == nil else { return nil }
        PagePopupMenu.dismissActive(animated: false)
        return super.popViewController(animated: animated)
    }

    public override func setViewControllers(_ viewControllers: [UIViewController], animated: Bool) {
        viewControllers.compactMap { $0 as? PageViewController }.forEach { $0.noticeHost = noticeHost }
        super.setViewControllers(viewControllers, animated: animated)
    }

    public func navigationController(
        _ navigationController: UINavigationController,
        willShow viewController: UIViewController, animated: Bool
    ) {
        if let page = viewController as? PageViewController {
            page.updateHeaderNavigationState(
                canReturn: navigationController.viewControllers.first !== viewController
            )
        }
        willShowPage?(viewController, animated)
    }

    public func navigationController(
        _ navigationController: UINavigationController,
        didShow viewController: UIViewController, animated: Bool
    ) {
        let transition = navigationController.transitionCoordinator
        backTransition = .idle
        disableSystemPopGestures()
        setNeedsStatusBarAppearanceUpdate()
        if let page = viewController as? PageViewController {
            page.updateHeaderNavigationState(
                canReturn: navigationController.viewControllers.first !== viewController
            )
        }
        didShowPage?(viewController)
        PageViewController.finishAppearance(in: viewController, transition: transition)
        PageViewController.postLifecycleEvent(.navigationDidShow)
    }

    public func navigationController(
        _ navigationController: UINavigationController,
        animationControllerFor operation: UINavigationController.Operation,
        from fromVC: UIViewController, to toVC: UIViewController
    ) -> UIViewControllerAnimatedTransitioning? {
        guard operation == .push || operation == .pop else { return nil }
        return PageStackAnimator(operation: operation) { [weak self] in
            self?.backTransition = .idle
        }
    }

    public func navigationController(
        _ navigationController: UINavigationController,
        interactionControllerFor animationController: UIViewControllerAnimatedTransitioning
    ) -> UIViewControllerInteractiveTransitioning? {
        guard case .interactive(let interaction) = backTransition, (animationController as? PageStackAnimator)?.operation == .pop else { return nil }
        return interaction
    }

    /// Tapped header return and the interactive gesture share one admission path.
    public func requestBack() {
        guard viewControllers.count > 1, transitionCoordinator == nil else { return }
        if let page = topViewController as? PageViewController,
           page.requestsBackConfirmationForNavigationPop() {
            page.requestBackConfirmationForNavigationPop()
            return
        }
        popViewController(animated: !UIAccessibility.isReduceMotionEnabled)
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === interactiveBackGesture else { return true }
        return canBeginBackGesture(gestureRecognizer)
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === interactiveBackGesture else { return false }
        guard let scroll = otherGestureRecognizer.view as? UIScrollView,
              otherGestureRecognizer === scroll.panGestureRecognizer else { return false }
        if startsNearLeadingEdge(gestureRecognizer) { return true }
        if scroll.contentSize.width > scroll.bounds.width + 1,
           scroll.contentOffset.x > -scroll.adjustedContentInset.left + 1 {
            return false
        }
        return true
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === interactiveBackGesture else { return false }
        if otherGestureRecognizer.view is UIControl || otherGestureRecognizer.view is any UITextInput { return true }
        if startsNearLeadingEdge(gestureRecognizer) { return false }
        if let scroll = otherGestureRecognizer.view as? UIScrollView,
           otherGestureRecognizer === scroll.panGestureRecognizer,
           scroll.contentSize.width > scroll.bounds.width + 1 {
            return scroll.contentOffset.x > -scroll.adjustedContentInset.left + 1
        }
        return false
    }

    private func canBeginBackGesture(_ gesture: UIGestureRecognizer) -> Bool {
        guard viewControllers.count > 1, transitionCoordinator == nil,
              presentedViewController == nil,
              let pan = gesture as? UIPanGestureRecognizer, let pageView = pan.view else { return false }
        let velocity = pan.velocity(in: pageView)
        guard velocity.x > abs(velocity.y), velocity.x > 0 else { return false }
        let point = pan.location(in: pageView)
        if let page = topViewController as? PageViewController,
           !page.shouldBeginInteractiveBack(at: point, in: pageView) { return false }
        return true
    }

    @objc private func backPanned(_ pan: UIPanGestureRecognizer) {
        guard let host = pan.view else { return }
        let width = max(1, host.bounds.width)
        let translation = pan.translation(in: host).x
        switch pan.state {
        case .began:
            PagePopupMenu.dismissActive(animated: false)
            backTransition = .idle
            if let page = topViewController as? PageViewController,
               page.requestsBackConfirmationForNavigationPop() {
                backTransition = .confirming
                return
            }
            guard !UIAccessibility.isReduceMotionEnabled else { return }
            let value = UIPercentDrivenInteractiveTransition()
            value.completionCurve = .easeOut
            backTransition = .interactive(value)
            popViewController(animated: true)
        case .changed:
            guard case .interactive(let interaction) = backTransition else { return }
            interaction.update(min(1, max(0, translation / width)))
        case .ended:
            let velocity = pan.velocity(in: host).x
            let commit = BackNavigationSwipePolicy.commits(
                distance: Double(translation), velocity: Double(velocity), width: Double(width)
            )
            if case .confirming = backTransition {
                backTransition = .idle
                if commit, let page = topViewController as? PageViewController {
                    page.requestBackConfirmationForNavigationPop()
                }
                return
            }
            if UIAccessibility.isReduceMotionEnabled {
                if commit { requestBack() }
                return
            }
            guard case .interactive(let interaction) = backTransition else { return }
            if commit { interaction.finish() } else { interaction.cancel() }
        case .cancelled, .failed:
            if case .interactive(let interaction) = backTransition { interaction.cancel() }
            backTransition = .idle
        default:
            break
        }
    }

    private func disableSystemPopGestures() {
        interactivePopGestureRecognizer?.isEnabled = false
        if #available(iOS 26.0, *) {
            interactiveContentPopGestureRecognizer?.isEnabled = false
        }
    }

    // UIKit releases navigation owners on MainActor.
    nonisolated deinit {
        MainActor.assumeIsolated {
            interactiveBackGesture.delegate = nil
        }
    }
}

@MainActor
private final class PageStackAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let operation: UINavigationController.Operation
    private let onComplete: (() -> Void)?
    private var animator: UIViewPropertyAnimator?

    init(operation: UINavigationController.Operation, onComplete: (() -> Void)? = nil) {
        self.operation = operation
        self.onComplete = onComplete
        super.init()
    }

    func transitionDuration(using context: UIViewControllerContextTransitioning?) -> TimeInterval {
        UIAccessibility.isReduceMotionEnabled ? 0 : 0.34
    }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        interruptibleAnimator(using: context).startAnimation()
    }

    func interruptibleAnimator(using context: UIViewControllerContextTransitioning)
        -> UIViewImplicitlyAnimating {
        if let animator { return animator }
        let container = context.containerView
        guard let from = context.view(forKey: .from), let to = context.view(forKey: .to),
              let toController = context.viewController(forKey: .to) else {
            let value = UIViewPropertyAnimator(duration: 0, curve: .linear)
            value.addCompletion { [weak self] _ in
                let finish = self?.onComplete
                self?.animator = nil
                context.completeTransition(false)
                finish?()
            }
            animator = value
            return value
        }
        let width = container.bounds.width
        let finalFrame = context.finalFrame(for: toController)
        UIView.performWithoutAnimation {
            to.transform = .identity
            to.frame = finalFrame
            if operation == .push {
                container.addSubview(to)
                to.setNeedsLayout()
                to.layoutIfNeeded()
                to.transform = CGAffineTransform(translationX: width, y: 0)
            } else {
                if to.superview == nil { container.insertSubview(to, belowSubview: from) }
                to.setNeedsLayout()
                to.layoutIfNeeded()
                from.transform = .identity
            }
            // The previous page is stationary: no parallax, dimming or shadow.
            to.alpha = 1
        }
        let value = UIViewPropertyAnimator(
            duration: transitionDuration(using: context), curve: .easeOut
        ) {
            if self.operation == .push {
                to.transform = .identity
            } else {
                from.transform = CGAffineTransform(translationX: width, y: 0)
            }
        }
        value.addCompletion { [weak self] _ in
            let completed = !context.transitionWasCancelled
            let finish = self?.onComplete
            from.transform = .identity
            to.transform = .identity
            if self?.operation == .push, !completed { to.removeFromSuperview() }
            self?.animator = nil
            context.completeTransition(completed)
            finish?()
        }
        animator = value
        return value
    }

    nonisolated deinit {
        MainActor.assumeIsolated {
            if let animator, animator.state != .inactive {
                animator.stopAnimation(true)
            }
            animator = nil
        }
    }
}
#endif
