#if os(iOS)
import UIKit

/// Optional capability adopted by primary content controllers that customize
/// their own app-owned header slots without leaking concrete types to the shell.
@MainActor
public protocol PrimaryPageHeaderConfiguring: AnyObject {
    func configurePrimaryHeader(
        _ header: PageHeaderView,
        title: String,
        host: PageViewController,
        openSearch: @escaping @MainActor () -> Void
    ) -> ((PageTheme) -> Void)?
}

/// The visible page header is app-owned. The system navigation bar stays
/// hidden and empty, so appearance and transitions are not constrained by it.
@MainActor
public final class PageHeaderButton: UIButton {
    private let busySpinner = UIActivityIndicatorView(style: .medium)
    public var isBusy: Bool = false {
        didSet {
            guard oldValue != isBusy else { return }
            updateBusyAppearance()
        }
    }

    public override var intrinsicContentSize: CGSize { CGSize(width: 44, height: 44) }
    public override var isHighlighted: Bool {
        get { false }
        set {}
    }

    public var pageMenu: PageMenu? {
        didSet { setPageMenu(pageMenu) }
    }

    public init(image: UIImage, accessibilityLabel: String, action: (@MainActor () -> Void)? = nil) {
        super.init(frame: .zero)
        configureChrome(image: image, accessibilityLabel: accessibilityLabel)
        if let action { addAction(UIAction { _ in action() }, for: .touchUpInside) }
    }

    public init(image: UIImage, accessibilityLabel: String, pageMenu: PageMenu?) {
        super.init(frame: .zero)
        configureChrome(image: image, accessibilityLabel: accessibilityLabel)
        self.pageMenu = pageMenu
        setPageMenu(pageMenu)
    }

    public init(image: UIImage, accessibilityLabel: String, pageMenuProvider: @escaping @MainActor () -> PageMenu?) {
        super.init(frame: .zero)
        configureChrome(image: image, accessibilityLabel: accessibilityLabel)
        setPageMenu(pageMenuProvider)
    }

    private func configureChrome(image: UIImage, accessibilityLabel: String) {
        setImage(image.withRenderingMode(.alwaysTemplate), for: .normal)
        self.accessibilityLabel = accessibilityLabel
        tintAdjustmentMode = .normal
        adjustsImageWhenHighlighted = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        busySpinner.hidesWhenStopped = true
        busySpinner.isUserInteractionEnabled = false
        busySpinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(busySpinner)
        NSLayoutConstraint.activate([
            busySpinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            busySpinner.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    public override func tintColorDidChange() {
        super.tintColorDidChange()
        if isBusy { busySpinner.color = tintColor }
    }

    private func updateBusyAppearance() {
        if isBusy {
            busySpinner.color = tintColor
            busySpinner.startAnimating()
            imageView?.alpha = 0
            isUserInteractionEnabled = false
        } else {
            busySpinner.stopAnimating()
            imageView?.alpha = 1
            isUserInteractionEnabled = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor
public final class PageHeaderTextButton: UIButton, PageThemeable {
    private let busySpinner = UIActivityIndicatorView(style: .medium)
    public var isBusy: Bool = false {
        didSet {
            guard oldValue != isBusy else { return }
            updateBusyAppearance()
        }
    }

    public override var intrinsicContentSize: CGSize {
        CGSize(width: max(44, super.intrinsicContentSize.width), height: 44)
    }
    public override var isHighlighted: Bool {
        get { false }
        set {}
    }

    public init(title: String, accessibilityLabel: String? = nil,
                action: @escaping @MainActor () -> Void) {
        super.init(frame: .zero)
        setTitle(title, for: .normal)
        titleLabel?.font = .systemFont(ofSize: 15)
        self.accessibilityLabel = accessibilityLabel ?? title
        tintAdjustmentMode = .normal
        addAction(UIAction { _ in action() }, for: .touchUpInside)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        busySpinner.hidesWhenStopped = true
        busySpinner.isUserInteractionEnabled = false
        busySpinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(busySpinner)
        NSLayoutConstraint.activate([
            busySpinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            busySpinner.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func applyTheme(_ theme: PageTheme) {
        tintColor = UIColor(theme.ink)
        if var updated = configuration {
            updated.baseForegroundColor = UIColor(theme.ink)
            configuration = updated
        } else {
            setTitleColor(UIColor(theme.ink), for: .normal)
            setTitleColor(UIColor(theme.muted), for: .disabled)
            setTitleColor(UIColor(theme.ink), for: .highlighted)
        }
        if isBusy { busySpinner.color = tintColor }
    }

    private func updateBusyAppearance() {
        if isBusy {
            busySpinner.color = tintColor
            busySpinner.startAnimating()
            titleLabel?.alpha = 0
            isUserInteractionEnabled = false
        } else {
            busySpinner.stopAnimating()
            titleLabel?.alpha = 1
            isUserInteractionEnabled = true
        }
    }
}

@MainActor
public final class PageHeaderView: UIView {
    public let background: WindowGradientView
    public var horizontalInset: CGFloat = 8 {
        didSet {
            leadingPosition?.constant = horizontalInset
            trailingPosition?.constant = -horizontalInset
        }
    }
    public var statusBarHeight: CGFloat = 0 {
        didSet {
            guard statusBarHeight != oldValue else { return }
            rowTop.constant = statusBarHeight
            background.setNeedsLayout()
        }
    }
    public var title: String? {
        get { titleLabel.text }
        set {
            titleLabel.text = newValue
            titleLabel.isHidden = newValue == nil || titleContent != nil
            setNeedsLayout()
        }
    }
    public var titleFont: UIFont {
        get { titleLabel.font }
        set { titleLabel.font = newValue }
    }
    public var hasExplicitLeading: Bool { leading != nil }
    /// Page chrome uses the same row geometry without reaching into internal stacks.
    public var contentFrame: CGRect {
        row.convert(row.bounds, to: self)
    }

    private let row = UIView()
    private let leadingStack = UIStackView()
    private let trailingStack = UIStackView()
    private let titleLabel = UILabel()
    private let titleContainer = UIView()
    private var rowTop: NSLayoutConstraint!
    private var leadingPosition: NSLayoutConstraint?
    private var trailingPosition: NSLayoutConstraint?
    private var emptyLeadingWidth: NSLayoutConstraint!
    private var emptyTrailingWidth: NSLayoutConstraint!
    private var leading: UIView?
    private var titleContent: UIView?
    private var trailing: [UIView] = []
    private var currentTheme: PageTheme?
    private var themeables = ThemeableRegistry()

    public init(themeProvider: any PageThemeProviding) {
        background = WindowGradientView(themeProvider: themeProvider)
        super.init(frame: .zero)
        clipsToBounds = true
        backgroundColor = .clear
        background.isUserInteractionEnabled = false
        background.accessibilityElementsHidden = true
        addSubview(background)
        background.pinEdges(to: self)
        addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        rowTop = row.topAnchor.constraint(equalTo: topAnchor)
        emptyLeadingWidth = leadingStack.widthAnchor.constraint(equalToConstant: 0)
        emptyTrailingWidth = trailingStack.widthAnchor.constraint(equalToConstant: 0)
        leadingStack.axis = .horizontal
        leadingStack.alignment = .center
        leadingStack.spacing = 0
        trailingStack.axis = .horizontal
        trailingStack.alignment = .center
        trailingStack.spacing = 0
        for stack in [leadingStack, trailingStack] {
            row.addSubview(stack)
            stack.translatesAutoresizingMaskIntoConstraints = false
            stack.setContentHuggingPriority(.required, for: .horizontal)
            stack.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        titleLabel.font = .systemFont(ofSize: 17)
        titleLabel.textAlignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.numberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleContainer.addSubview(titleLabel)
        row.addSubview(titleContainer)
        titleContainer.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        let leadingPosition = leadingStack.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: horizontalInset)
        let trailingPosition = trailingStack.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -horizontalInset)
        self.leadingPosition = leadingPosition; self.trailingPosition = trailingPosition
        let titleCenter = titleLabel.centerXAnchor.constraint(equalTo: row.centerXAnchor)
        titleCenter.priority = .defaultHigh
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            rowTop,
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            leadingPosition,
            leadingStack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            leadingStack.heightAnchor.constraint(equalToConstant: 44),
            emptyLeadingWidth,
            trailingPosition,
            trailingStack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            trailingStack.heightAnchor.constraint(equalToConstant: 44),
            emptyTrailingWidth,
            titleContainer.leadingAnchor.constraint(equalTo: leadingStack.trailingAnchor, constant: 4),
            titleContainer.trailingAnchor.constraint(equalTo: trailingStack.leadingAnchor, constant: -4),
            titleContainer.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            titleContainer.heightAnchor.constraint(equalToConstant: PageLayoutMetrics.searchControl),
            titleCenter,
            titleLabel.centerYAnchor.constraint(equalTo: titleContainer.centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleContainer.leadingAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: titleContainer.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func setLeading(_ view: UIView?) {
        guard leading !== view else { return }
        for item in leadingStack.arrangedSubviews {
            leadingStack.removeArrangedSubview(item)
            item.removeFromSuperview()
        }
        leading?.removeFromSuperview()
        leading = view
        emptyLeadingWidth.isActive = view == nil
        setNeedsLayout()
        guard let view else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        leadingStack.addArrangedSubview(view)
        if let themeable = view as? any PageThemeable { themeables.register(themeable) }
        if let currentTheme { applyTheme(currentTheme, to: view) }
    }

    public func setTitleView(_ view: UIView?) {
        guard titleContent !== view else { return }
        titleContent?.removeFromSuperview()
        titleContent = view
        titleLabel.isHidden = view != nil || titleLabel.text == nil
        setNeedsLayout()
        guard let view else { return }
        titleContainer.addSubview(view)
        view.pinEdges(to: titleContainer)
        if let themeable = view as? any PageThemeable { themeables.register(themeable) }
        if let currentTheme { applyTheme(currentTheme, to: view) }
    }

    public func setTrailing(_ views: [UIView]) {
        guard !trailing.elementsEqual(views, by: { $0 === $1 }) else { return }
        for item in trailingStack.arrangedSubviews {
            trailingStack.removeArrangedSubview(item)
            item.removeFromSuperview()
        }
        trailing = views
        emptyTrailingWidth.isActive = views.isEmpty
        setNeedsLayout()
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            trailingStack.addArrangedSubview(view)
            if let themeable = view as? any PageThemeable { themeables.register(themeable) }
            if let currentTheme { applyTheme(currentTheme, to: view) }
        }
    }

    public func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        titleLabel.textColor = UIColor(theme.ink)
        themeables.apply(theme)
        for item in [leading, titleContent].compactMap({ $0 }) + trailing where !(item is any PageThemeable) {
            if let button = item as? UIButton {
                button.tintColor = UIColor(theme.ink)
            }
        }
        background.applyTheme()
    }

    private func applyTheme(_ theme: PageTheme, to item: UIView) {
        if let themeable = item as? any PageThemeable {
            themeable.applyTheme(theme)
        } else if let button = item as? UIButton {
            button.tintColor = UIColor(theme.ink)
        }
    }

}
#endif
