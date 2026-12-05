#if os(iOS)
import UIKit

/// Shared light/dark shimmer loading skeleton view.
/// Responds to page visibility, app foreground/background, and reduce-motion settings.
@MainActor
public final class LoadingSkeletonView: UIView, PageThemeable {
    public static let preferredHeight: CGFloat = 232

    private let fill = CAShapeLayer()
    private let shimmer = CALayer()
    private let gradient = CAGradientLayer()
    private let shape = CAShapeLayer()
    private var displayVisible = false
    private var animationWidth: CGFloat = 0
    private var configuredTheme: PageTheme?
    private var renderedSize: CGSize?
    private static let animationKey = "meowui.loading.shimmer"

    public override init(frame: CGRect = .zero) {
        super.init(frame: frame)
        isHidden = true
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityLabel = "加载中"
        accessibilityIdentifier = "meowui.loading.skeleton"
        layer.addSublayer(fill)
        layer.addSublayer(shimmer)
        shimmer.mask = shape
        shimmer.addSublayer(gradient)
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        gradient.locations = [0, 0.5, 1]
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(motionChanged),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(motionChanged),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(motionChanged),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func configure(loading: Bool, visible: Bool, theme: PageTheme) {
        applyTheme(theme)
        isHidden = !loading
        setDisplayVisible(visible)
    }

    public func applyTheme(_ theme: PageTheme) {
        guard configuredTheme != theme else { return }
        configuredTheme = theme
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.fillColor = UIColor(theme.chip).cgColor
        gradient.colors = [
            UIColor.clear.cgColor,
            UIColor(theme.ink).withAlphaComponent(0.09).cgColor,
            UIColor.clear.cgColor,
        ]
        CATransaction.commit()
    }

    public func setDisplayVisible(_ visible: Bool) {
        displayVisible = visible
        updateAnimation()
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        updateAnimation()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        guard renderedSize != bounds.size else {
            updateAnimation()
            return
        }
        renderedSize = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.frame = bounds
        shimmer.frame = bounds
        shape.frame = bounds
        gradient.frame = bounds
        let path = UIBezierPath()
        var y: CGFloat = 16
        while y + 42 <= bounds.height {
            path.append(UIBezierPath(roundedRect: CGRect(x: 16, y: y, width: 42, height: 42), cornerRadius: 6))
            let width = max(0, bounds.width - 96)
            path.append(UIBezierPath(roundedRect: CGRect(x: 74, y: y + 3, width: min(180, width), height: 14), cornerRadius: 4))
            path.append(UIBezierPath(roundedRect: CGRect(x: 74, y: y + 28, width: min(120, width), height: 10), cornerRadius: 4))
            y += 72
        }
        fill.path = path.cgPath
        shape.path = path.cgPath
        CATransaction.commit()
        updateAnimation()
    }

    @objc private func motionChanged() {
        updateAnimation()
    }

    private func updateAnimation() {
        let active = displayVisible &&
            !isHidden &&
            window != nil &&
            UIApplication.shared.applicationState != .background &&
            !UIAccessibility.isReduceMotionEnabled &&
            bounds.width > 0 &&
            bounds.height > 0
        guard active else {
            gradient.removeAnimation(forKey: Self.animationKey)
            animationWidth = 0
            return
        }
        if animationWidth == bounds.width, gradient.animation(forKey: Self.animationKey) != nil {
            return
        }
        animationWidth = bounds.width
        gradient.removeAnimation(forKey: Self.animationKey)
        let anim = CABasicAnimation(keyPath: "transform.translation.x")
        anim.fromValue = -bounds.width
        anim.toValue = bounds.width
        anim.duration = 1.2
        anim.repeatCount = .infinity
        gradient.add(anim, forKey: Self.animationKey)
    }
}
#endif
