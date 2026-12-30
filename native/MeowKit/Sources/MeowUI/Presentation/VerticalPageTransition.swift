#if os(iOS)
import UIKit

/// An independent opaque page enters from, and returns to, its chosen edge.
/// A horizontal edge gesture only supplies progress; it does not change axis.
@MainActor
public final class VerticalPageTransition: NSObject, UIViewControllerTransitioningDelegate,
    UIGestureRecognizerDelegate
{
    public enum Edge { case top, bottom }
    public let edgeGesture = UIScreenEdgePanGestureRecognizer()
    public var onTransitionEnded: ((_ presenting: Bool, _ completed: Bool) -> Void)? {
        get { driver.onTransitionEnded }
        set { driver.onTransitionEnded = newValue }
    }
    public var isTransitioning: Bool { driver.isTransitioning }
    private let edge: Edge
    private let driver = InteractiveModalDriver()

    public init(edge: Edge) {
        self.edge = edge
        super.init()
    }

    public func installEdgeDismissal(on controller: UIViewController) {
        driver.install(on: controller)
        edgeGesture.edges = .left
        edgeGesture.delegate = self
        edgeGesture.removeTarget(self, action: #selector(edgePanned))
        edgeGesture.addTarget(self, action: #selector(edgePanned))
        if edgeGesture.view !== controller.view {
            controller.view.addGestureRecognizer(edgeGesture)
        }
    }

    public func cancelInteractiveDismissal() {
        driver.cancel()
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard driver.canDismiss, let controller = driver.controller else { return false }
        let velocity = edgeGesture.velocity(in: controller.view.window)
        return velocity.x > abs(velocity.y)
    }

    public func animationController(forPresented presented: UIViewController,
                                    presenting: UIViewController, source: UIViewController)
        -> UIViewControllerAnimatedTransitioning? {
        makeAnimator(presenting: true)
    }

    public func animationController(forDismissed dismissed: UIViewController)
        -> UIViewControllerAnimatedTransitioning? {
        makeAnimator(presenting: false)
    }

    public func interactionControllerForDismissal(using animator: UIViewControllerAnimatedTransitioning)
        -> UIViewControllerInteractiveTransitioning? { driver.interaction }

    public func presentationController(forPresented presented: UIViewController,
                                       presenting: UIViewController?, source: UIViewController)
        -> UIPresentationController? {
        VerticalPagePresentationController(presentedViewController: presented, presenting: presenting)
    }

    private func makeAnimator(presenting: Bool) -> SlideModalAnimator {
        let edgeIsTop = edge == .top
        return driver.makeAnimator(
            presenting: presenting,
            duration: 0.38,
            resetToContainerBounds: true
        ) { _, containerBounds in
            containerBounds.height * (edgeIsTop ? -1 : 1)
        }
    }

    @objc private func edgePanned(_ pan: UIScreenEdgePanGestureRecognizer) {
        guard let controller = driver.controller else { return }
        let width = max(1, controller.view.bounds.width)
        let fraction = min(1, max(0, pan.translation(in: controller.view.window).x / width))
        switch pan.state {
        case .began:
            _ = driver.beginDismissal()
        case .changed:
            driver.update(progress: fraction)
        case .ended:
            let velocity = pan.velocity(in: controller.view.window).x
            driver.finishOrCancel(shouldFinish: fraction + velocity / width * 0.2 > 0.5)
        case .cancelled, .failed:
            cancelInteractiveDismissal()
        default:
            break
        }
    }
}

enum SlideModalAxis { case vertical, horizontal }

@MainActor
final class SlideModalAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let axis: SlideModalAxis
    private let presenting: Bool
    private let interactive: Bool
    private let duration: TimeInterval
    private let resetToContainerBounds: Bool
    private let offscreenOffset: (CGRect, CGRect) -> CGFloat
    private let completion: (Bool) -> Void
    private var animator: UIViewPropertyAnimator?

    init(
        presenting: Bool,
        interactive: Bool,
        duration: TimeInterval,
        resetToContainerBounds: Bool,
        axis: SlideModalAxis,
        offscreenOffset: @escaping (CGRect, CGRect) -> CGFloat,
        completion: @escaping (Bool) -> Void
    ) {
        self.axis = axis
        self.presenting = presenting
        self.interactive = interactive
        self.duration = duration
        self.resetToContainerBounds = resetToContainerBounds
        self.offscreenOffset = offscreenOffset
        self.completion = completion
        super.init()
    }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
        UIAccessibility.isReduceMotionEnabled && !interactive ? 0 : duration
    }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        interruptibleAnimator(using: context).startAnimation()
    }

    func interruptibleAnimator(using context: UIViewControllerContextTransitioning) -> UIViewImplicitlyAnimating {
        if let animator { return animator }
        guard let controller = context.viewController(forKey: presenting ? .to : .from),
              let root = context.view(forKey: presenting ? .to : .from) else {
            let failed = UIViewPropertyAnimator(duration: 0, curve: .linear)
            failed.addCompletion { [weak self, completion] _ in
                self?.animator = nil
                context.completeTransition(false)
                completion(false)
            }
            animator = failed
            return failed
        }
        let container = context.containerView
        let frame = presenting ? context.finalFrame(for: controller) : context.initialFrame(for: controller)
        let offset = offscreenOffset(frame, container.bounds)
        let offscreen = axis == .horizontal ? CGAffineTransform(translationX: offset, y: 0) : CGAffineTransform(translationX: 0, y: offset)
        root.transform = .identity
        root.frame = frame
        if presenting {
            container.addSubview(root)
            root.layoutIfNeeded()
            root.transform = offscreen
        }
        let value = UIViewPropertyAnimator(duration: transitionDuration(using: context),
                                           curve: interactive ? .linear : .easeInOut)
        value.addAnimations { [presenting] in
            root.transform = presenting ? .identity : offscreen
        }
        value.addCompletion { [weak self, presenting, resetToContainerBounds, completion] _ in
            let completed = !context.transitionWasCancelled
            root.transform = .identity
            root.frame = resetToContainerBounds ? container.bounds : frame
            if presenting && !completed || !presenting && completed { root.removeFromSuperview() }
            self?.animator = nil
            context.completeTransition(completed)
            completion(completed)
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

@MainActor
final class VerticalPagePresentationController: UIPresentationController {
    override var shouldPresentInFullscreen: Bool { true }
    override var shouldRemovePresentersView: Bool { false }
    override var frameOfPresentedViewInContainerView: CGRect { containerView?.bounds ?? .zero }

    override func presentationTransitionDidEnd(_ completed: Bool) {
        PageViewController.reconcileWindowModalCoverage(from: presentingViewController)
    }

    override func dismissalTransitionWillBegin() {
        PageViewController.reconcileWindowModalCoverage(from: presentingViewController)
    }

    override func dismissalTransitionDidEnd(_ completed: Bool) {
        PageViewController.reconcileWindowModalCoverage(from: presentingViewController)
    }

    override func containerViewWillLayoutSubviews() {
        super.containerViewWillLayoutSubviews()
        let frame = frameOfPresentedViewInContainerView
        presentedView?.bounds = CGRect(origin: .zero, size: frame.size)
        presentedView?.center = CGPoint(x: frame.midX, y: frame.midY)
    }
}
#endif
