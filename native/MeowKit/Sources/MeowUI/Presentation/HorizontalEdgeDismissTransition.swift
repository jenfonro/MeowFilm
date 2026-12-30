#if os(iOS)
import UIKit

@MainActor
public final class HorizontalEdgeDismissTransition: NSObject, UIViewControllerTransitioningDelegate, UIGestureRecognizerDelegate {
    public let edgeGesture = UIScreenEdgePanGestureRecognizer()
    public var canBeginEdgeDismissal: (() -> Bool)?
    public var onEdgeDismissalBegan: (() -> Void)?
    public var onTransitionEnded: ((Bool, Bool) -> Void)? {
        get { driver.onTransitionEnded }
        set { driver.onTransitionEnded = newValue }
    }
    public var isTransitioning: Bool { driver.isTransitioning }
    private let driver = InteractiveModalDriver()

    public override init() {
        super.init()
        edgeGesture.edges = .left
        edgeGesture.delegate = self
        edgeGesture.addTarget(self, action: #selector(edgePanned))
    }

    public func install(on controller: UIViewController) {
        driver.install(on: controller)
        controller.view.addGestureRecognizer(edgeGesture)
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard driver.canDismiss, canBeginEdgeDismissal?() == true,
              let view = driver.controller?.view else { return false }
        let velocity = edgeGesture.velocity(in: view)
        return velocity.x > abs(velocity.y)
    }

    public func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        driver.makeAnimator(presenting: false, duration: 0.32, resetToContainerBounds: true, axis: .horizontal) {
            frame, bounds in max(frame.width, bounds.maxX - frame.minX)
        }
    }

    public func interactionControllerForDismissal(using animator: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? {
        driver.interaction
    }

    public func presentationController(forPresented presented: UIViewController, presenting: UIViewController?, source: UIViewController) -> UIPresentationController? {
        VerticalPagePresentationController(presentedViewController: presented, presenting: presenting)
    }

    @objc private func edgePanned(_ pan: UIScreenEdgePanGestureRecognizer) {
        guard let view = driver.controller?.view else { return }
        let width = max(1, view.bounds.width)
        let progress = min(1, max(0, pan.translation(in: view).x / width))
        switch pan.state {
        case .began:
            onEdgeDismissalBegan?()
            _ = driver.beginDismissal(initialProgress: progress)
        case .changed:
            driver.update(progress: progress)
        case .ended:
            driver.finishOrCancel(shouldFinish: progress + 0.2 * pan.velocity(in: view).x / width > 0.5)
        case .cancelled, .failed:
            driver.cancel()
        default: break
        }
    }
}
#endif
