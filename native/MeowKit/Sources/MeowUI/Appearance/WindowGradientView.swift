#if os(iOS)
import UIKit
import Combine

public extension UIColor {
    convenience init(_ color: PageColor) {
        self.init(red: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255,
                  blue: CGFloat(color.blue) / 255, alpha: CGFloat(color.alpha) / 255)
    }
}

/// The opaque visible surface paints one window canvas in its own clip. A
/// header, retained child, moving player and modal therefore use the same
/// stops at the same window coordinates, not independently restarted gradients.
@MainActor
public final class WindowGradientView: UIView {
    public let themeProvider: any PageThemeProviding
    private let canvas = UIView()
    private let gradient = CAGradientLayer()
    private var observation: AnyCancellable?
    private var appliedTheme: PageTheme?
    private var themeNeedsUpdate = false
    private var hasRenderedInWindow = false

    public init(themeProvider: any PageThemeProviding) {
        self.themeProvider = themeProvider
        super.init(frame: .zero)
        isOpaque = true
        clipsToBounds = true
        canvas.isUserInteractionEnabled = false
        canvas.accessibilityElementsHidden = true
        canvas.layer.addSublayer(gradient)
        addSubview(canvas)
        observation = themeProvider.pageThemeChanges
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.applyThemeIfNeeded() }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
            (view: WindowGradientView, _: UITraitCollection) in view.applyThemeIfNeeded()
        }
        applyThemeIfNeeded(force: true)
    }

    @available(*, unavailable)
    required public init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public var theme: PageTheme {
        PageTheme(colors: themeProvider.pagePalette,
                  dark: traitCollection.userInterfaceStyle == .dark)
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        setNeedsLayout()
        if themeNeedsUpdate || appliedTheme != theme {
            applyThemeIfNeeded(force: true)
        } else {
            updateLocations()
        }
    }

    public override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        updateLocations()
        setNeedsLayout()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        // The gradient is horizontally constant. Project only its window Y
        // coordinates and fill the surface width: an offscreen native pop or
        // pager must not clip away the canvas while moving horizontally.
        // Vertical player morphs counter-move through the same UIView animator,
        // while initial layout and size changes snap without animation so the
        // canvas and CAGradientLayer never split across the header band.
        let projected = window.map { convert($0.bounds, from: $0) } ?? bounds
        let targetFrame = CGRect(x: 0, y: projected.minY, width: bounds.width, height: projected.height)
        let shouldSnap = UIView.inheritedAnimationDuration == 0 ||
            canvas.bounds.isEmpty ||
            abs(canvas.bounds.width - targetFrame.width) > 0.5 ||
            abs(canvas.bounds.height - targetFrame.height) > 0.5
        if shouldSnap {
            UIView.performWithoutAnimation {
                canvas.frame = targetFrame
            }
        } else {
            canvas.frame = targetFrame
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = canvas.bounds
        gradient.locations = gradientStops.map { NSNumber(value: $0.location) }
        CATransaction.commit()
        if window != nil, !bounds.isEmpty {
            hasRenderedInWindow = true
        }
    }

    private func applyThemeIfNeeded(force: Bool = false) {
        let current = theme
        guard force || window != nil || appliedTheme == nil else {
            if appliedTheme != current { themeNeedsUpdate = true }
            return
        }
        if !force, appliedTheme == current, !themeNeedsUpdate { return }
        themeNeedsUpdate = false
        appliedTheme = current
        applyTheme()
    }

    public func applyTheme() {
        appliedTheme = theme
        themeNeedsUpdate = false
        backgroundColor = UIColor(theme.bottom)
        updateStops(animated: hasRenderedInWindow && themeProvider.animatesPageColorway &&
                    window != nil && UIApplication.shared.applicationState == .active &&
                    !UIAccessibility.isReduceMotionEnabled)
    }

    private func updateLocations() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.locations = gradientStops.map { NSNumber(value: $0.location) }
        CATransaction.commit()
    }

    private var gradientStops: [PageGradientStop] {
        let height = window?.bounds.height ?? bounds.height
        let top = window?.safeAreaInsets.top ?? safeAreaInsets.top
        return theme.gradientStops(safeTopFraction: height > 0 ? Double(top / height) : 0)
    }

    private func updateStops(animated: Bool) {
        let stops = gradientStops
        let colors = stops.map { UIColor($0.color).cgColor }
        let locations = stops.map { NSNumber(value: $0.location) }
        let colorsChanged = gradient.colors as? [CGColor] != colors
        let previous = gradient.presentation()?.colors ?? gradient.colors
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if colorsChanged {
            gradient.removeAnimation(forKey: "page.colorway")
            gradient.colors = colors
            if animated, let previous {
                let animation = CABasicAnimation(keyPath: "colors")
                animation.fromValue = previous
                animation.toValue = colors
                animation.duration = 0.3
                animation.beginTime = gradient.convertTime(CACurrentMediaTime(), from: nil)
                gradient.add(animation, forKey: "page.colorway")
            }
        }
        gradient.locations = locations
        gradient.startPoint = CGPoint(x: 0.5, y: 0)
        gradient.endPoint = CGPoint(x: 0.5, y: 1)
        CATransaction.commit()
    }
}

public extension UIView {
    func pinEdges(to other: UIView, insets: UIEdgeInsets = .zero) {
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: other.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: other.trailingAnchor, constant: -insets.right),
            topAnchor.constraint(equalTo: other.topAnchor, constant: insets.top),
            bottomAnchor.constraint(equalTo: other.bottomAnchor, constant: -insets.bottom),
        ])
    }
}
#endif
