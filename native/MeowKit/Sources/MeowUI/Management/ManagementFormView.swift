#if os(iOS)
import UIKit

/// Scrollable management/editor form using explicit `SettingsDividerView` and `PageThemeable` tracking
/// (zero `subviews` crawling).
@MainActor
public final class ManagementFormView: UIScrollView, PageThemeable {
    public let fields = UIStackView()
    weak var interactiveBackOwner: PageViewController?
    private lazy var fieldsTop = fields.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor, constant: 14)
    private lazy var fieldsBottom = fields.bottomAnchor.constraint(equalTo: contentLayoutGuide.bottomAnchor, constant: -12)
    private lazy var fieldsLeading = fields.leadingAnchor.constraint(equalTo: contentLayoutGuide.leadingAnchor, constant: 16)
    private lazy var fieldsTrailing = fields.trailingAnchor.constraint(equalTo: contentLayoutGuide.trailingAnchor, constant: -16)
    private lazy var fieldsWidth = fields.widthAnchor.constraint(equalTo: frameLayoutGuide.widthAnchor, constant: -32)
    private var embeddedInCard = false
    private var showsSectionDividers = true
    private var themeables = ThemeableRegistry()
    private var checkRows: [(row: UIStackView, spacer: UIView)] = []
    private var sectionEntries: [(container: UIStackView, section: UIView, separator: SettingsDividerView?, observation: NSKeyValueObservation)] = []

    public override init(frame: CGRect) {
        super.init(frame: frame)
        keyboardDismissMode = .interactive
        alwaysBounceVertical = true
        contentInsetAdjustmentBehavior = .never
        fields.axis = .vertical
        fields.layer.cornerRadius = 12
        fields.clipsToBounds = true
        fields.layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
        fields.layer.cornerCurve = .continuous
        addSubview(fields)
        fields.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            fieldsTop,
            fieldsBottom, fieldsLeading, fieldsTrailing, fieldsWidth,
        ])
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (form: ManagementFormView, _: UITraitCollection) in
            form.updateCheckRows()
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        updateCheckRows()
    }

    public func clear() {
        for subview in fields.arrangedSubviews {
            fields.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        sectionEntries.removeAll()
        themeables.removeAll()
        checkRows.removeAll()
    }

    public func registerThemeable(_ item: any PageThemeable) {
        themeables.register(item)
    }

    @discardableResult
    public func text(_ label: String, value: String, rows: Int = 1, id: String,
                     theme: PageTheme? = nil, appearance: SettingsInputAppearance = .plain,
                     isRequiredTitle: Bool = false,
                     in container: UIStackView? = nil,
                     changed: @escaping (String) -> Void) -> UIView {
        let input: UIView
        if rows > 1 {
            let text = SettingsTextView()
            text.configureMinimumRows(
                rows,
                minimumHeight: max(72, CGFloat(rows) * 23 + 24)
            )
            text.text = value; text.onTextChanged = changed
            text.inputAppearance = appearance
            text.autocorrectionType = .no; text.autocapitalizationType = .none
            text.smartQuotesType = .no; text.smartDashesType = .no
            text.font = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: 15, weight: .regular), compatibleWith: traitCollection)
            text.adjustsFontForContentSizeCategory = true; text.backgroundColor = .clear
            text.textContainer.lineFragmentPadding = 0
            input = text
        } else {
            let text = SettingsTextField()
            text.text = value
            text.font = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: 15, weight: .regular), compatibleWith: traitCollection)
            text.adjustsFontForContentSizeCategory = true
            text.inputAppearance = appearance
            text.autocorrectionType = .no; text.autocapitalizationType = .none
            text.smartQuotesType = .no; text.smartDashesType = .no
            text.setContentCompressionResistancePriority(.required, for: .vertical)
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            text.addAction(UIAction { [weak text] _ in changed(text?.text ?? "") }, for: .editingChanged)
            input = text
        }
        interactiveBackOwner?.registerInteractiveBackExclusion(input)
        let section = SettingsInputSection(title: label, input: input, isRequiredTitle: isRequiredTitle)
        section.spacing = 5
        section.isLayoutMarginsRelativeArrangement = true
        section.layoutMargins = .init(top: 11, left: 14, bottom: 10, right: 14)
        let resolvedSettings = (theme ?? PageTheme(dark: traitCollection.userInterfaceStyle == .dark)).settings
        if !isRequiredTitle { section.titleLabel.textColor = UIColor(resolvedSettings.muted) }
        section.titleLabel.font = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: 12), compatibleWith: traitCollection)
        if let text = input as? UITextField { resolvedSettings.apply(to: text) }
        if let text = input as? UITextView { resolvedSettings.apply(to: text) }
        input.accessibilityIdentifier = id; input.accessibilityLabel = label
        if let container { registerThemeable(section); addSection(section, to: container, theme: theme) }
        else { addSection(section) }
        return input
    }

    public func configureSurface(usesCard: Bool) {
        showsSectionDividers = usesCard
        fields.spacing = usesCard ? 0 : 14
        let showsCardBox = usesCard && !embeddedInCard
        fields.clipsToBounds = showsCardBox
        fields.layer.cornerRadius = showsCardBox ? 12 : 0
        fields.layer.borderWidth = showsCardBox ? SettingsVisualMetrics.cardBorderWidth : 0
        if !showsCardBox {
            fields.backgroundColor = .clear
        }
        reconcileDividers()
    }

    public func addSection(_ section: UIView) {
        if let themeable = section as? any PageThemeable { registerThemeable(themeable) }
        var separator: SettingsDividerView?
        if showsSectionDividers && !fields.arrangedSubviews.isEmpty {
            let divider = SettingsDividerView()
            registerThemeable(divider)
            fields.addArrangedSubview(divider)
            separator = divider
        }
        fields.addArrangedSubview(section)
        trackSection(section, in: fields, separator: separator)
        reconcileDividers()
        updateCheckRows()
    }

    private func addSection(_ section: UIView, to container: UIStackView, theme: PageTheme?) {
        var separator: SettingsDividerView?
        if (container !== fields || showsSectionDividers) && !container.arrangedSubviews.isEmpty {
            let divider = SettingsDividerView(theme: theme)
            registerThemeable(divider)
            container.addArrangedSubview(divider)
            separator = divider
        }
        container.addArrangedSubview(section)
        trackSection(section, in: container, separator: separator)
        reconcileDividers()
    }

    private func trackSection(_ section: UIView, in container: UIStackView, separator: SettingsDividerView?) {
        let observation = section.observe(\.isHidden, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.reconcileDividers()
            }
        }
        sectionEntries.append((container: container, section: section, separator: separator, observation: observation))
    }

    private func reconcileDividers() {
        var hasVisibleByContainer: [ObjectIdentifier: Bool] = [:]
        for entry in sectionEntries {
            let containerID = ObjectIdentifier(entry.container)
            if !showsSectionDividers && entry.container === fields {
                entry.separator?.isHidden = true
                continue
            }
            let hasPrecedingVisible = hasVisibleByContainer[containerID] ?? false
            let isVisible = !entry.section.isHidden
            entry.separator?.isHidden = !(isVisible && hasPrecedingVisible)
            if isVisible {
                hasVisibleByContainer[containerID] = true
            }
        }
    }

    public func addCheckRow(_ buttons: [UIButton], spacing: CGFloat = 14) {
        let spacer = UIView()
        let row = UIStackView(arrangedSubviews: buttons + [spacer])
        row.spacing = spacing
        for button in buttons {
            if let themeable = button as? any PageThemeable { registerThemeable(themeable) }
        }
        checkRows.append((row: row, spacer: spacer))
        addSection(row)
    }

    private func updateCheckRows() {
        let vertical = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        for entry in checkRows {
            entry.row.axis = vertical ? .vertical : .horizontal
            entry.spacer.isHidden = vertical
        }
    }

    public static func check(_ title: String, value: Bool, round: Bool = false, changed: @escaping (Bool) -> Void) -> UIButton {
        let button = ManagementCheckButton(round: round)
        button.isSelected = value
        button.contentHorizontalAlignment = .leading
        button.setTitle(title, for: .normal)
        button.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        button.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .vertical)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
        button.accessibilityLabel = title
        button.accessibilityValue = value ? "已勾选" : "未勾选"
        button.addAction(UIAction { [weak button] _ in
            guard let button else { return }
            button.isSelected.toggle()
            button.accessibilityValue = button.isSelected ? "已勾选" : "未勾选"
            changed(button.isSelected)
        }, for: .touchUpInside)
        return button
    }

    public func applyTheme(_ theme: PageTheme) {
        let settings = theme.settings
        let usesCardSurface = !embeddedInCard && showsSectionDividers
        fields.backgroundColor = usesCardSurface ? UIColor(settings.surface) : .clear
        fields.layer.borderWidth = usesCardSurface ? SettingsVisualMetrics.cardBorderWidth : 0
        fields.layer.borderColor = UIColor(theme.settings.border).cgColor
        tintColor = UIColor(settings.accent)
        themeables.apply(theme)
    }

    public func configureEmbeddedInCard() {
        embeddedInCard = true
        fieldsTop.constant = 0; fieldsBottom.constant = 0
        fieldsLeading.constant = 0; fieldsTrailing.constant = 0; fieldsWidth.constant = 0
        fields.layer.cornerRadius = 0; fields.layer.borderWidth = 0
        fields.clipsToBounds = false; fields.backgroundColor = .clear
    }
}

@MainActor
private final class ManagementCheckButton: UIButton, PageThemeable {
    private let round: Bool, size: CGFloat, fontSize: CGFloat
    private var currentTheme: PageTheme?

    init(round: Bool) {
        self.round = round
        size = round ? 20 : 18
        fontSize = round ? 14 : 13
        super.init(frame: .zero)
        var config = UIButton.Configuration.plain()
        config.contentInsets = .zero
        config.imagePadding = 5
        config.titleLineBreakMode = .byTruncatingTail
        configuration = config
        titleLabel?.numberOfLines = 1
        configurationUpdateHandler = { [weak self] button in
            self?.refreshConfiguration(button)
        }
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) {
            (button: ManagementCheckButton, _: UITraitCollection) in button.setNeedsUpdateConfiguration()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        setNeedsUpdateConfiguration()
    }

    private func refreshConfiguration(_ button: UIButton) {
        guard var config = button.configuration else { return }
        let settings = (currentTheme ?? PageTheme(dark: traitCollection.userInterfaceStyle == .dark)).settings
        let image = round
            ? PageIcon.image(button.isSelected ? .selectionChecked : .selection, filled: button.isSelected, size: size)
            : PageIcon.system(button.isSelected ? .checkmarkSquareFill : .square, pointSize: size)
        config.image = image
            .withTintColor(UIColor(button.isSelected ? settings.accent : settings.muted), renderingMode: .alwaysOriginal)
        config.baseForegroundColor = UIColor(settings.ink)
        config.background.backgroundColor = .clear
        let font = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: fontSize), compatibleWith: traitCollection)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var attrs = incoming; attrs.font = font; return attrs
        }
        button.configuration = config
        button.titleLabel?.numberOfLines = 1
    }
}
#endif
