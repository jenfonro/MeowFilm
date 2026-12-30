#if os(iOS)
import UIKit

/// Shared interactive modal dismissal state machine used by `FixedSheetTransition` and `VerticalPageTransition`.
@MainActor
final class InteractiveModalDriver {
    var onTransitionEnded: ((_ presenting: Bool, _ completed: Bool) -> Void)?
    var isTransitioning: Bool { animation != nil || interaction != nil }
    private(set) weak var controller: UIViewController?
    private var animation: SlideModalAnimator?
    private(set) var interaction: UIPercentDrivenInteractiveTransition?
    private var interactionEnding = false
    private var foregroundObserver: NSObjectProtocol?

    func install(on controller: UIViewController) {
        self.controller = controller
        guard foregroundObserver == nil else { return }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    var canDismiss: Bool {
        guard let controller, !isTransitioning, !controller.isBeingPresented, !controller.isBeingDismissed,
              controller.presentingViewController != nil, controller.presentedViewController == nil,
              controller.view.window != nil else { return false }
        return true
    }

    func beginDismissal(initialProgress: CGFloat = 0) -> Bool {
        guard canDismiss, let controller else { return false }
        let value = UIPercentDrivenInteractiveTransition()
        value.completionCurve = .easeOut
        interaction = value
        interactionEnding = false
        controller.dismiss(animated: true)
        if initialProgress > 0 {
            value.update(initialProgress)
        }
        return true
    }

    func update(progress: CGFloat) {
        if !interactionEnding {
            interaction?.update(progress)
        }
    }

    func finishOrCancel(shouldFinish: Bool) {
        guard interaction != nil, !interactionEnding, let controller else { return }
        if animation == nil && controller.transitionCoordinator == nil && !controller.isBeingDismissed {
            interaction = nil
            interactionEnding = false
            return
        }
        interactionEnding = true
        if shouldFinish {
            interaction?.finish()
        } else {
            interaction?.cancel()
        }
    }

    func cancel() {
        guard interaction != nil else { return }
        if animation == nil && controller?.transitionCoordinator == nil && controller?.isBeingDismissed != true {
            interaction = nil
            interactionEnding = false
            return
        }
        guard !interactionEnding else { return }
        interactionEnding = true
        interaction?.cancel()
    }

    func makeAnimator(
        presenting: Bool,
        duration: TimeInterval,
        resetToContainerBounds: Bool,
        axis: SlideModalAxis = .vertical,
        offscreenOffset: @escaping @MainActor (_ frame: CGRect, _ containerBounds: CGRect) -> CGFloat
    ) -> SlideModalAnimator {
        let value = SlideModalAnimator(
            presenting: presenting,
            interactive: !presenting && interaction != nil,
            duration: duration,
            resetToContainerBounds: resetToContainerBounds,
            axis: axis,
            offscreenOffset: offscreenOffset
        ) { [weak self] completed in
            self?.animation = nil
            self?.interaction = nil
            self?.interactionEnding = false
            self?.onTransitionEnded?(presenting, completed)
        }
        animation = value
        return value
    }

    deinit {
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
    }
}
#endif
