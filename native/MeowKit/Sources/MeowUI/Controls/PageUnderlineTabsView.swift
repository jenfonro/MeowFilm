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
        let vertical = max(0, (PageIconMetrics.hitTarget - bounds.height) / 2)
        return bounds.insetBy(dx: 0, dy: -vertical).contains(point)
    }
}

@MainActor
private final class PageUnderlineTabScrollView: UIScrollView, UIScrollViewDelegate {
    var updateFade: (() -> Void)?
    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateFade?() }
    var expandsHitArea = false

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard expandsHitArea else { return super.point(inside: point, with: event) }
        let vertical = max(0, (PageIconMetrics.hitTarget - bounds.height) / 2)
        return bounds.insetBy(dx: 0, dy: -vertical).contains(point)
    }
}

@MainActor
public final class PageUnderlineTabsView: UIView, PageThemeable {
    public enum IndicatorTone: Sendable, Equatable { case ink, accent }
    public var titles: [String] = [] { didSet { rebuild() } }
    public var badges: [Int?] = [] { didSet { rebuild() } }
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
            scrollView.expandsHitArea = expandsHitArea
            for button in buttons {
                button.expandsHitArea = expandsHitArea
            }
        }
    }
    private let fontSize: CGFloat, indicatorTone: IndicatorTone, indicatorBottomInset: CGFloat, defaultSpacing: CGFloat, minSpacing: CGFloat
    private let allowsHorizontalScrolling: Bool, contentInsetX: CGFloat
    private let onSelect: (Int) -> Void
    private var theme = PageTheme()
    private var buttons: [PageUnderlineTabButton] = []
    private let indicator = UIView()
    private let scrollView = PageUnderlineTabScrollView()
    private let edgeFade = CAGradientLayer()
    private var position: CGFloat = 0
    private var pendingScrollToActive = false

    public init(fontSize: CGFloat = 17, indicatorTone: IndicatorTone = .ink, indicatorBottomInset: CGFloat = 4, defaultSpacing: CGFloat = 20, minSpacing: CGFloat = 10, allowsHorizontalScrolling: Bool = false, contentInsetX: CGFloat = 0, onSelect: @escaping (Int) -> Void) {
        self.fontSize = fontSize
        self.indicatorTone = indicatorTone
        self.indicatorBottomInset = indicatorBottomInset
        self.defaultSpacing = defaultSpacing
        self.minSpacing = minSpacing
        self.allowsHorizontalScrolling = allowsHorizontalScrolling
        self.contentInsetX = contentInsetX
        self.onSelect = onSelect
        super.init(frame: .zero)
        scrollView.delegate = scrollView
        scrollView.updateFade = { [weak self] in self?.updateEdgeFade() }
        scrollView.showsHorizontalScrollIndicator = false; scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceVertical = false; scrollView.alwaysBounceHorizontal = false
        scrollView.bounces = allowsHorizontalScrolling; scrollView.isScrollEnabled = allowsHorizontalScrolling
        scrollView.contentInsetAdjustmentBehavior = .never
        addSubview(scrollView)
        indicator.layer.cornerRadius = 1.5
        scrollView.addSubview(indicator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func setPosition(_ position: CGFloat) {
        self.position = position
        if allowsHorizontalScrolling { pendingScrollToActive = true }
        updateAppearance()
        setNeedsLayout()
    }

    public func applyTheme(_ theme: PageTheme) {
        self.theme = theme
        updateAppearance()
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard expandsHitArea else { return super.point(inside: point, with: event) }
        let vertical = max(0, (PageIconMetrics.hitTarget - bounds.height) / 2)
        return bounds.insetBy(dx: 0, dy: -vertical).contains(point)
    }

    private func rebuild() {
        buttons.forEach { $0.removeFromSuperview() }
        buttons = titles.enumerated().map { index, title in
            let button = PageUnderlineTabButton(type: .system)
            button.expandsHitArea = expandsHitArea
            button.setTitle(title, for: .normal)
            if badges.indices.contains(index), let value = badges[index] {
                button.accessibilityValue = "\(value)"
                let badge = UILabel()
                badge.text = "\(value)"; badge.font = .systemFont(ofSize: 10, weight: .regular)
                badge.textAlignment = .center; badge.textColor = .white; badge.backgroundColor = .systemRed
                badge.layer.cornerRadius = 8; badge.clipsToBounds = true; badge.tag = 941
                button.addSubview(badge)
            }
            button.titleLabel?.font = .systemFont(ofSize: fontSize, weight: .regular)
            button.addAction(UIAction { [weak self] _ in self?.onSelect(index) }, for: .touchUpInside)
            scrollView.addSubview(button)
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
        scrollView.frame = bounds
        guard !buttons.isEmpty else { indicator.frame = .zero; scrollView.contentSize = .zero; return }
        let widths = buttons.map { ceil($0.titleLabel?.intrinsicContentSize.width ?? 0) }
        let natural = widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * defaultSpacing
        let spacing = allowsHorizontalScrolling ? defaultSpacing : (natural <= bounds.width ? defaultSpacing : max(minSpacing, (bounds.width - widths.reduce(0, +)) / CGFloat(max(1, widths.count - 1))))
        var x: CGFloat = allowsHorizontalScrolling ? contentInsetX : 0
        for (i, button) in buttons.enumerated() {
            button.frame = CGRect(x: x, y: 0, width: widths[i], height: bounds.height)
            if let badge = button.viewWithTag(941) as? UILabel {
                badge.sizeToFit(); let w = max(16, badge.bounds.width + 8)
                badge.frame = CGRect(x: button.bounds.width - w / 2, y: 0, width: w, height: 16)
            }
            x += widths[i] + spacing
        }
        scrollView.contentSize = allowsHorizontalScrolling ? CGSize(width: max(bounds.width, (buttons.last?.frame.maxX ?? 0) + contentInsetX), height: bounds.height) : bounds.size
        updateEdgeFade()
        guard let interval = PagePagingTabTransition.interval(position: position, count: buttons.count) else { return }
        let a = buttons[interval.lower].frame
        let b = buttons[interval.upper].frame
        let left = PagePagingTabTransition.interpolate(a.minX, b.minX, progress: interval.progress)
        let width = PagePagingTabTransition.interpolate(a.width, b.width, progress: interval.progress)
        indicator.frame = CGRect(x: left, y: bounds.height - indicatorBottomInset - 3, width: width, height: 3)
        scrollView.bringSubviewToFront(indicator)
        if allowsHorizontalScrolling, pendingScrollToActive, bounds.width > 0 {
            pendingScrollToActive = false
            let activeIndex = min(buttons.count - 1, max(0, Int(position.rounded())))
            let targetRect = buttons[activeIndex].frame.insetBy(dx: -max(16, contentInsetX), dy: 0)
            let clampedX = min(max(0, targetRect.minX), max(0, scrollView.contentSize.width - bounds.width))
            if targetRect.minX < scrollView.contentOffset.x { scrollView.setContentOffset(CGPoint(x: clampedX, y: 0), animated: window != nil) }
            else if targetRect.maxX > scrollView.contentOffset.x + bounds.width { scrollView.setContentOffset(CGPoint(x: min(max(0, scrollView.contentSize.width - bounds.width), targetRect.maxX - bounds.width), y: 0), animated: window != nil) }
        }
    }

    private func updateEdgeFade() {
        guard allowsHorizontalScrolling, bounds.width > 0 else { scrollView.layer.mask = nil; return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeFade.frame = scrollView.bounds
        let maxOffset = max(0, scrollView.contentSize.width - scrollView.bounds.width)
        let fade: CGFloat = 18
        let left = scrollView.contentOffset.x > 0.5
        let right = scrollView.contentOffset.x < maxOffset - 0.5
        edgeFade.startPoint = CGPoint(x: 0, y: 0.5); edgeFade.endPoint = CGPoint(x: 1, y: 0.5)
        edgeFade.locations = [0, NSNumber(value: Double(left ? fade / bounds.width : 0)), NSNumber(value: Double(right ? 1 - fade / bounds.width : 1)), 1]
        edgeFade.colors = [left ? UIColor.clear.cgColor : UIColor.black.cgColor, UIColor.black.cgColor, UIColor.black.cgColor, right ? UIColor.clear.cgColor : UIColor.black.cgColor]
        scrollView.layer.mask = edgeFade
        CATransaction.commit()
        edgeFade.setNeedsDisplay()
    }
}
#endif
