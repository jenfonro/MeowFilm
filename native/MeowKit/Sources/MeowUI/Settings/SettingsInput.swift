#if os(iOS)
import UIKit

public enum SettingsInputAppearance: Equatable, Sendable {
    case plain, underline, outlined, capsule
}

/// Input geometry belongs to the field, so theme and size changes keep one shell.
@MainActor
public final class SettingsTextField: UITextField, PageThemeable {
    public var inputAppearance: SettingsInputAppearance = .outlined {
        didSet { updateAppearance(); setNeedsLayout() }
    }
    public var cornerRadiusOverride: CGFloat? = nil { didSet { updateAppearance(); setNeedsLayout() } }
    private var inputTheme: SettingsTheme?
    private let underline = CALayer()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        layer.addSublayer(underline)
        installFocusActions()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        layer.addSublayer(underline)
        installFocusActions()
    }

    private func installFocusActions() {
        addAction(UIAction { [weak self] _ in self?.updateAppearance() }, for: .editingDidBegin)
        addAction(UIAction { [weak self] _ in self?.updateAppearance() }, for: .editingDidEnd)
    }

    public override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        let height: CGFloat
        switch inputAppearance {
        case .plain: height = ceil(font?.lineHeight ?? 20)
        case .outlined: height = 40
        case .underline: height = max(36, ceil((font?.lineHeight ?? 18) + 14))
        case .capsule: height = SettingsVisualMetrics.rowHeight
        }
        return CGSize(width: size.width, height: height)
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -max(0, (PageIconMetrics.hitTarget - bounds.width) / 2),
            dy: -max(0, (PageIconMetrics.hitTarget - bounds.height) / 2)).contains(point)
    }

    public override func textRect(forBounds bounds: CGRect) -> CGRect {
        super.textRect(forBounds: bounds).insetBy(dx: horizontalTextInset, dy: 0)
    }

    public override func editingRect(forBounds bounds: CGRect) -> CGRect {
        super.editingRect(forBounds: bounds).insetBy(dx: horizontalTextInset, dy: 0)
    }

    private var horizontalTextInset: CGFloat {
        switch inputAppearance {
        case .outlined: return 10
        case .capsule: return 14
        default: return 0
        }
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        guard isEnabled, isUserInteractionEnabled, !isFirstResponder,
              let touch = touches.first,
              point(inside: touch.location(in: self), with: event) else { return }
        becomeFirstResponder()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        updateAppearance()
    }

    func applyInputTheme(_ theme: SettingsTheme) {
        inputTheme = theme; updateAppearance()
    }

    public func applyTheme(_ theme: PageTheme) {
        theme.settings.apply(to: self)
    }

    private func updateAppearance() {
        applySettingsInputChrome(
            appearance: inputAppearance,
            theme: inputTheme ?? PageTheme(dark: traitCollection.userInterfaceStyle == .dark).settings,
            underline: underline,
            in: self,
            pillCorner: false
        )
        layer.cornerRadius = cornerRadiusOverride ?? (inputAppearance == .capsule ? bounds.height / 2 : (inputAppearance == .outlined ? 10 : 0))
        layer.cornerCurve = .continuous
    }
}

@MainActor
public final class SettingsTextView: UITextView, PageThemeable {
    public var inputAppearance: SettingsInputAppearance = .outlined {
        didSet { updateAppearance(); setNeedsLayout() }
    }
    public var onTextChanged: ((String) -> Void)?
    private var inputTheme: SettingsTheme?
    private let underline = CALayer()
    private var minimumRows: Int?
    private var baseMinimumHeight: CGFloat = 0
    private var minimumHeightConstraint: NSLayoutConstraint?
    private var changeObserver: NSObjectProtocol?

    public override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        installTextObserver()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (text: SettingsTextView, _: UITraitCollection) in
            text.updateMinimumHeight()
        }
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        installTextObserver()
    }

    private func installTextObserver() {
        layer.addSublayer(underline)
        changeObserver = NotificationCenter.default.addObserver(
            forName: UITextView.textDidChangeNotification, object: self, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.onTextChanged?(self.text)
            }
        }
    }

    deinit {
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
    }

    public func configureMinimumRows(_ rows: Int, minimumHeight: CGFloat) {
        minimumRows = rows
        baseMinimumHeight = minimumHeight
        if minimumHeightConstraint == nil {
            let constraint = heightAnchor.constraint(equalToConstant: minimumHeight)
            constraint.isActive = true
            minimumHeightConstraint = constraint
        }
        updateMinimumHeight()
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        updateTextInsets()
        updateMinimumHeight()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        updateAppearance()
    }

    private func updateTextInsets() {
        let vertical = max(10, (font?.lineHeight ?? 20) / 2)
        let horizontal: CGFloat = inputAppearance == .outlined ? 10 : 0
        let inset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        if textContainerInset != inset { textContainerInset = inset }
        textContainer.lineFragmentPadding = 0
    }

    private func updateMinimumHeight() {
        guard let minimumRows, let minimumHeightConstraint else { return }
        let height = max(
            UIFontMetrics.default.scaledValue(for: baseMinimumHeight, compatibleWith: traitCollection),
            ceil((font?.lineHeight ?? 20) * CGFloat(minimumRows) + textContainerInset.top + textContainerInset.bottom)
        )
        if minimumHeightConstraint.constant != height {
            minimumHeightConstraint.constant = height
        }
    }

    func applyInputTheme(_ theme: SettingsTheme) {
        inputTheme = theme; updateAppearance()
    }

    public func applyTheme(_ theme: PageTheme) {
        theme.settings.apply(to: self)
    }

    private func updateAppearance() {
        applySettingsInputChrome(
            appearance: inputAppearance,
            theme: inputTheme ?? PageTheme(dark: traitCollection.userInterfaceStyle == .dark).settings,
            underline: underline,
            in: self,
            pillCorner: false
        )
        layer.cornerRadius = inputAppearance == .outlined ? 10 : (inputAppearance == .capsule ? bounds.height / 2 : 0)
        layer.cornerCurve = .continuous
        clipsToBounds = inputAppearance == .outlined || inputAppearance == .capsule
    }
}

@MainActor
private func applySettingsInputChrome(
    appearance: SettingsInputAppearance,
    theme: SettingsTheme,
    underline: CALayer,
    in view: UIView,
    pillCorner: Bool
) {
    let bounds = view.bounds
    let isCapsule = appearance == .capsule
    view.backgroundColor = appearance == .outlined ? UIColor(theme.input) : (isCapsule ? UIColor(theme.surface) : .clear)
    view.layer.cornerRadius = pillCorner && appearance == .outlined ? min(bounds.width, bounds.height) / 2 : (isCapsule ? bounds.height / 2 : 0)
    view.layer.borderWidth = appearance == .outlined ? 1 : (isCapsule ? SettingsVisualMetrics.cardBorderWidth : 0)
    let focused = (view as? UITextField)?.isFirstResponder == true
    view.layer.borderColor = UIColor(isCapsule && focused ? theme.accent : theme.border).cgColor
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    underline.isHidden = appearance != .underline
    underline.backgroundColor = UIColor(theme.separator).cgColor
    underline.frame = CGRect(
        x: bounds.minX,
        y: bounds.maxY - SettingsVisualMetrics.separatorHeight,
        width: bounds.width,
        height: SettingsVisualMetrics.separatorHeight
    )
    CATransaction.commit()
}

/// A field's title and input share the same content edge inside forms and dialogs.
@MainActor
public final class SettingsInputSection: UIStackView, PageThemeable {
    public let titleLabel = UILabel()
    public let input: UIView
    private let isRequiredTitle: Bool

    public init(title: String, input: UIView, isRequiredTitle: Bool = false) {
        self.isRequiredTitle = isRequiredTitle
        self.input = input
        super.init(frame: .zero)
        axis = .vertical; spacing = 5
        titleLabel.text = title; titleLabel.numberOfLines = 0
        titleLabel.font = .preferredFont(forTextStyle: .subheadline)
        titleLabel.adjustsFontForContentSizeCategory = true
        let initialTheme = PageTheme(dark: traitCollection.userInterfaceStyle == .dark)
        titleLabel.textColor = UIColor(isRequiredTitle ? initialTheme.settings.danger : initialTheme.settings.muted)
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        input.setContentCompressionResistancePriority(.required, for: .vertical)
        addArrangedSubview(titleLabel); addArrangedSubview(input)
    }

    @available(*, unavailable)
    public required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) ||
            input.point(inside: input.convert(point, from: self), with: event)
    }

    public func applyTheme(_ theme: PageTheme) {
        titleLabel.textColor = UIColor(isRequiredTitle ? theme.settings.danger : theme.settings.muted)
        if let field = input as? UITextField { theme.settings.apply(to: field) }
        if let field = input as? UITextView { theme.settings.apply(to: field) }
    }
}
#endif
