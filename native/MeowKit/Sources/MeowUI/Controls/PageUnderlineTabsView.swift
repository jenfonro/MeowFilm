#if os(iOS)
import UIKit

public enum PagePagingTabTransition {
    public static func selectionAmount(position: CGFloat, index: Int) -> CGFloat { max(0, 1 - abs(position - CGFloat(index))) }
    public static func interval(position: CGFloat, count: Int) -> (lower: Int, upper: Int, progress: CGFloat)? {
        guard count > 0 else { return nil }; let value = min(CGFloat(count - 1), max(0, position)); let lower = Int(value)
        return (lower, min(lower + 1, count - 1), value - CGFloat(lower))
    }
    public static func interpolate(_ lower: CGFloat, _ upper: CGFloat, progress: CGFloat) -> CGFloat { lower + (upper - lower) * progress }
}

@MainActor
private final class PageUnderlineTabButton: UIButton {
    var expandsHitArea = false

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard expandsHitArea else { return super.point(inside: point, with: event) }
        let vertical = max(0, (44 - bounds.height) / 2)
        return bounds.insetBy(dx: 0, dy: -vertical).contains(point)
    }
}

@MainActor
public final class PageUnderlineTabsView: UIView, PageThemeable {
    public enum IndicatorTone: Sendable, Equatable { case ink, accent }
    public var titles: [String] = [] { didSet { rebuild() } }
    public var itemAccessibilityIdentifiers: [String] = [] {
        didSet {
            if buttons.count == titles.count {
                updateAccessibilityIdentifiers()
            } else {
                rebuild()
            }
        }
    }
    public var usesSettingsPalette: Bool = false {
        didSet { updateAppearance() }
    }
    public var expandsHitArea = false {
        didSet {
            for button in buttons {
                button.expandsHitArea = expandsHitArea
            }
        }
    }
    private let fontSize: CGFloat, indicatorTone: IndicatorTone, indicatorBottomInset: CGFloat, defaultSpacing: CGFloat, minSpacing: CGFloat
    private let onSelect: (Int) -> Void
    private var theme = PageTheme()
    private var buttons: [PageUnderlineTabButton] = []
    private let indicator = UIView()
    private var position: CGFloat = 0

    public init(fontSize: CGFloat = 17, indicatorTone: IndicatorTone = .ink, indicatorBottomInset: CGFloat = 4, defaultSpacing: CGFloat = 20, minSpacing: CGFloat = 10, onSelect: @escaping (Int) -> Void) {
        self.fontSize = fontSize
        self.indicatorTone = indicatorTone
        self.indicatorBottomInset = indicatorBottomInset
        self.defaultSpacing = defaultSpacing
        self.minSpacing = minSpacing
        self.onSelect = onSelect
        super.init(frame: .zero)
        indicator.layer.cornerRadius = 1.5
        addSubview(indicator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func setPosition(_ position: CGFloat) {
        self.position = position
        updateAppearance()
        setNeedsLayout()
    }

    public func applyTheme(_ theme: PageTheme) {
        self.theme = theme
        updateAppearance()
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard expandsHitArea else { return super.point(inside: point, with: event) }
        let vertical = max(0, (44 - bounds.height) / 2)
        return bounds.insetBy(dx: 0, dy: -vertical).contains(point)
    }

    private func rebuild() {
        buttons.forEach { $0.removeFromSuperview() }
        buttons = titles.enumerated().map { index, title in
            let button = PageUnderlineTabButton(type: .system)
            button.expandsHitArea = expandsHitArea
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: fontSize, weight: .regular)
            button.addAction(UIAction { [weak self] _ in self?.onSelect(index) }, for: .touchUpInside)
            addSubview(button)
            return button
        }
        updateAccessibilityIdentifiers()
        updateAppearance()
        setNeedsLayout()
    }

    private func updateAccessibilityIdentifiers() {
        for (index, button) in buttons.enumerated() {
            button.accessibilityIdentifier = itemAccessibilityIdentifiers.indices.contains(index) ? itemAccessibilityIdentifiers[index] : nil
        }
    }

    private func updateAppearance() {
        let paletteInk = usesSettingsPalette ? theme.settings.ink : theme.ink
        let paletteMuted = usesSettingsPalette ? theme.settings.muted : theme.muted
        indicator.backgroundColor = UIColor(indicatorTone == .ink ? paletteInk : theme.accent)
        guard !buttons.isEmpty else { return }
        let activeIndex = min(buttons.count - 1, max(0, Int(position.rounded())))
        for (index, button) in buttons.enumerated() {
            let amount = PagePagingTabTransition.selectionAmount(position: position, index: index)
            let color = UIColor(paletteMuted.mixed(with: paletteInk, ratio: Double(amount)))
            button.setTitleColor(color, for: .normal)
            button.accessibilityTraits = (index == activeIndex) ? [.button, .selected] : .button
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        guard !buttons.isEmpty else { indicator.frame = .zero; return }
        let widths = buttons.map { ceil($0.titleLabel?.intrinsicContentSize.width ?? 0) }
        let natural = widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * defaultSpacing
        let spacing = natural <= bounds.width
            ? defaultSpacing
            : max(minSpacing, (bounds.width - widths.reduce(0, +)) / CGFloat(max(1, widths.count - 1)))
        var x: CGFloat = 0
        for (i, button) in buttons.enumerated() {
            button.frame = CGRect(x: x, y: 0, width: widths[i], height: bounds.height)
            x += widths[i] + spacing
        }
        guard let interval = PagePagingTabTransition.interval(position: position, count: buttons.count) else { return }
        let a = buttons[interval.lower].frame
        let b = buttons[interval.upper].frame
        let left = PagePagingTabTransition.interpolate(a.minX, b.minX, progress: interval.progress)
        let width = PagePagingTabTransition.interpolate(a.width, b.width, progress: interval.progress)
        indicator.frame = CGRect(x: left, y: bounds.height - indicatorBottomInset - 3, width: width, height: 3)
        bringSubviewToFront(indicator)
    }
}
#endif
