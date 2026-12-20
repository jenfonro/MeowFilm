#if os(iOS)
import UIKit

/// Native `UISwitch` aligned to the ordinary text line with a 44pt touch target.
@MainActor
public final class SettingsSwitch: UISwitch, PageThemeable {
    public var changed: ((Bool) -> Void)?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.changed?(self.isOn)
        }, for: .valueChanged)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override var alignmentRectInsets: UIEdgeInsets {
        UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
    }

    public func applyTheme(_ theme: PageTheme) {
        onTintColor = UIColor(theme.settings.accent)
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(
            dx: -max(0, (44 - bounds.width) / 2),
            dy: -max(0, (44 - bounds.height) / 2)
        ).contains(point)
    }
}

/// Compact host for a scaled native `SettingsSwitch`. Reports an accurate
/// compact intrinsic size while keeping the 44×44 centered touch target.
@MainActor
public final class CompactSettingsSwitch: UIView, PageThemeable {
    private static let scale: CGFloat = 0.74
    private let control = SettingsSwitch()

    public var changed: ((Bool) -> Void)? {
        get { control.changed }
        set { control.changed = newValue }
    }

    public var isOn: Bool {
        get { control.isOn }
        set { control.isOn = newValue }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        control.translatesAutoresizingMaskIntoConstraints = false
        control.transform = CGAffineTransform(scaleX: Self.scale, y: Self.scale)
        addSubview(control)
        NSLayoutConstraint.activate([
            control.centerXAnchor.constraint(equalTo: centerXAnchor),
            control.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        isAccessibilityElement = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override var intrinsicContentSize: CGSize {
        let size = control.intrinsicContentSize
        return CGSize(width: ceil(size.width * Self.scale), height: ceil(size.height * Self.scale))
    }

    public override var accessibilityIdentifier: String? {
        get { control.accessibilityIdentifier }
        set { control.accessibilityIdentifier = newValue }
    }

    public override var accessibilityLabel: String? {
        get { control.accessibilityLabel }
        set { control.accessibilityLabel = newValue }
    }

    public func setOn(_ on: Bool, animated: Bool) {
        control.setOn(on, animated: animated)
    }

    public func applyTheme(_ theme: PageTheme) {
        control.applyTheme(theme)
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(
            dx: -max(0, (44 - bounds.width) / 2),
            dy: -max(0, (44 - bounds.height) / 2)
        ).contains(point)
    }

    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01,
              self.point(inside: point, with: event) else { return nil }
        return control
    }
}
#endif
