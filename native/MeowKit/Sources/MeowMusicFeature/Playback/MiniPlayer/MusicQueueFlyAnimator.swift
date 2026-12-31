#if os(iOS)
import MeowUI
import UIKit

@MainActor
public final class MusicQueueFlyAnimator {
    private static let flightAnimationKey = "music.queue.fly"
    private var activeFlights: Set<UIImageView> = []

    public init() {}

    public func animate(from sourceView: UIView, in container: UIView, surface: MusicPlayerSurface) {
        guard sourceView.window === container,
              !sourceView.isHidden,
              sourceView.bounds.width > 0,
              sourceView.bounds.height > 0 else {
            return
        }
        guard let targetView = surface.queueFeedbackTargetView,
              targetView.window === container,
              !targetView.isHidden,
              targetView.bounds.width > 0,
              targetView.bounds.height > 0 else {
            return
        }
        let start = sourceView.convert(
            CGPoint(x: sourceView.bounds.midX, y: sourceView.bounds.midY),
            to: container
        )
        let end = targetView.convert(
            CGPoint(x: targetView.bounds.midX, y: targetView.bounds.midY),
            to: container
        )
        guard start.x.isFinite, start.y.isFinite, end.x.isFinite, end.y.isFinite else {
            return
        }
        guard container.bounds.insetBy(dx: -44, dy: -44).contains(start),
              container.bounds.contains(end) else {
            return
        }
        if UIAccessibility.isReduceMotionEnabled {
            surface.playQueueReceiveFeedback()
            return
        }

        let iconView = UIImageView(image: PageIcon.image(.append, size: 20))
        iconView.tintColor = surface.queueFeedbackIconColor
        iconView.contentMode = .center
        iconView.isUserInteractionEnabled = false
        iconView.isAccessibilityElement = false
        iconView.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
        iconView.center = start
        container.addSubview(iconView)
        activeFlights.insert(iconView)

        let dx = end.x - start.x
        let dy = end.y - start.y
        let lift = min(110, max(44, hypot(dx, dy) * 0.22))
        let control = CGPoint(x: start.x + dx * 0.35, y: min(start.y, end.y) - lift)
        let path = UIBezierPath()
        path.move(to: start)
        path.addQuadCurve(to: end, controlPoint: control)

        let position = CAKeyframeAnimation(keyPath: "position")
        position.path = path.cgPath
        position.calculationMode = .paced
        position.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.0, 0.25, 1.0)

        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [1.0, 1.18, 0.76]
        scale.keyTimes = [0.0, 0.25, 1.0]

        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [1.0, 1.0, 0.85, 0.0]
        opacity.keyTimes = [0.0, 0.72, 0.92, 1.0]

        let group = CAAnimationGroup()
        group.animations = [position, scale, opacity]
        group.duration = 0.42
        group.isRemovedOnCompletion = true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self, weak iconView, weak surface] in
            MainActor.assumeIsolated {
                guard let self, let iconView, self.activeFlights.remove(iconView) != nil else { return }
                iconView.removeFromSuperview()
                surface?.playQueueReceiveFeedback()
            }
        }
        iconView.layer.position = end
        iconView.layer.opacity = 0
        iconView.layer.add(group, forKey: Self.flightAnimationKey)
        CATransaction.commit()
    }

    public func cancelAll() {
        let flights = activeFlights
        activeFlights.removeAll()
        for iconView in flights {
            iconView.layer.removeAllAnimations()
            iconView.removeFromSuperview()
        }
    }
}
#endif
