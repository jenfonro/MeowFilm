#if os(iOS)
import UIKit

@MainActor
public class SettingsSwitch: UIView, PageThemeable {
    private let control = UISwitch()
    fileprivate let switchScale: CGFloat
    public var changed: ((Bool) -> Void)?
    public var isOn: Bool { get { control.isOn } set { control.isOn = newValue } }
    public var isEnabled: Bool { get { control.isEnabled } set { control.isEnabled = newValue } }
    public var onTintColor: UIColor? { get { control.onTintColor } set { control.onTintColor = newValue } }

    public override convenience init(frame: CGRect) {
        self.init(frame: frame, switchScale: 0.78)
    }

    fileprivate init(frame: CGRect, switchScale: CGFloat) {
        self.switchScale = switchScale
        super.init(frame: frame)
        isAccessibilityElement = false
        control.translatesAutoresizingMaskIntoConstraints = true
        addSubview(control)
        control.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            changed?(control.isOn)
        }, for: .valueChanged)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }
    public convenience init() { self.init(frame: .zero) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override var intrinsicContentSize: CGSize {
        let natural = control.intrinsicContentSize
        return CGSize(width: ceil(natural.width * switchScale), height: ceil(natural.height * switchScale))
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let natural = control.intrinsicContentSize
        control.transform = .identity
        control.bounds = CGRect(origin: .zero, size: natural)
        control.center = CGPoint(x: bounds.midX, y: bounds.midY)
        control.transform = CGAffineTransform(scaleX: switchScale, y: switchScale)
    }

    public override var accessibilityIdentifier: String? {
        get { nil }
        set { control.accessibilityIdentifier = newValue }
    }
    public override var accessibilityLabel: String? { get { control.accessibilityLabel } set { control.accessibilityLabel = newValue } }
    public func setOn(_ on: Bool, animated: Bool) { control.setOn(on, animated: animated) }
    public func applyTheme(_ theme: PageTheme) { control.onTintColor = UIColor(theme.settings.accent) }
    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -max(0, (PageIconMetrics.hitTarget - bounds.width) / 2), dy: -max(0, (PageIconMetrics.hitTarget - bounds.height) / 2)).contains(point)
    }
    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01,
              control.isEnabled, self.point(inside: point, with: event) else { return nil }
        let local = control.convert(point, from: self)
        let clamped = CGPoint(
            x: min(max(local.x, control.bounds.minX + 2), control.bounds.maxX - 2),
            y: min(max(local.y, control.bounds.minY + 2), control.bounds.maxY - 2)
        )
        return control.hitTest(clamped, with: event) ?? control
    }
}

@MainActor
public final class CompactSettingsSwitch: SettingsSwitch {
    public init(frame: CGRect) {
        super.init(frame: frame, switchScale: 0.72)
    }

    public convenience init() { self.init(frame: .zero) }
}
#endif
