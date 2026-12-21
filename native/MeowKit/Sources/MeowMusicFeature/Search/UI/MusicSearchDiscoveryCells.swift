// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import UIKit
import MeowUI

enum MusicSearchKeywordAction {
    case remove, rotate
}

@MainActor
class MusicSearchKeywordCell: UITableViewCell, PageThemeable {
    private let heading = UILabel()
    private let action = UIButton(type: .system)
    private let empty = UILabel()
    private var buttons: [String: MusicSearchKeywordButton] = [:]
    private var ordered: [MusicSearchKeywordButton] = []
    private var title = ""
    private var actionKind: MusicSearchKeywordAction = .remove
    private var prefix = ""
    private var expanded = true
    private var capsule = false
    private var emptyText: String?
    private var actionSuffix = ".rotate"
    private var actionAccessibilityLabel = "换一组推荐关键词"
    private var reservesEmptyHeight = true
    private var theme = PageTheme()
    private var keyword: ((String) -> Void)?
    private var headerAction: (() -> Void)?
    private var toggleAction: (() -> Void)?
    private let toggle = UIButton(type: .system)
    private var font: UIFont { UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14), compatibleWith: traitCollection) }
    private var headerHeight: CGFloat { max(44, font.lineHeight + 20) }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        heading.accessibilityTraits = .header
        action.addAction(UIAction { [weak self] _ in self?.headerAction?() }, for: .touchUpInside)
        toggle.addAction(UIAction { [weak self] _ in self?.toggleAction?() }, for: .touchUpInside)
        for view in [heading, action, empty, toggle] { contentView.addSubview(view) }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (cell: MusicSearchKeywordCell, _: UITraitCollection) in cell.applyTheme(cell.theme)
        }
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(words: [String], title: String, actionKind: MusicSearchKeywordAction, prefix: String, capsule: Bool, emptyText: Optional<String>, actionSuffix: String, actionAccessibilityLabel: String, reservesEmptyHeight: Bool, expanded: Bool,
                   theme: PageTheme, keyword: @escaping (String) -> Void, action: @escaping () -> Void,
                   toggle: (() -> Void)? = nil) {
        self.title = title
        self.actionKind = actionKind
        self.prefix = prefix
        self.capsule = capsule
        self.emptyText = emptyText
        self.actionSuffix = actionSuffix
        self.actionAccessibilityLabel = actionAccessibilityLabel
        self.reservesEmptyHeight = reservesEmptyHeight
        self.expanded = expanded
        self.keyword = keyword
        headerAction = action
        toggleAction = toggle
        let ids = words.map { Data($0.utf8).base64EncodedString() }
        let retained = Set(ids)
        for id in buttons.keys.filter({ !retained.contains($0) }) { buttons.removeValue(forKey: id)?.removeFromSuperview() }
        ordered = zip(ids, words).map { id, word in
            let button: MusicSearchKeywordButton
            if let existing = buttons[id] { button = existing }
            else {
                button = MusicSearchKeywordButton(identity: id, capsule: capsule)
                button.onKeyword = { [weak self] in self?.keyword?($0) }
                buttons[id] = button
                contentView.addSubview(button)
            }
            button.configure(keyword: word, font: font, theme: theme, identifier: prefix + ".keyword." + id)
            return button
        }
        applyTheme(theme)
    }

    func applyTheme(_ theme: PageTheme) {
        self.theme = theme
        heading.text = title
        heading.font = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 16), compatibleWith: traitCollection)
        heading.textColor = UIColor(theme.ink)
        switch actionKind {
        case .remove: action.setImage(PageIcon.image(.remove, size: 16), for: .normal)
        case .rotate: action.setImage(UIImage(systemName: "arrow.clockwise", withConfiguration: UIImage.SymbolConfiguration(
            font: UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 14, weight: .regular), compatibleWith: traitCollection),
            scale: .medium)), for: .normal)
        }
        action.tintColor = UIColor(theme.muted)
        toggle.setImage(PageIcon.image(.down, size: 12), for: .normal)
        toggle.transform = expanded ? CGAffineTransform(rotationAngle: .pi) : .identity
        toggle.tintColor = UIColor(theme.muted)
        empty.text = emptyText
        empty.font = font
        empty.textColor = UIColor(theme.muted)
        empty.isHidden = !ordered.isEmpty
        accessibilityIdentifier = prefix
        heading.accessibilityIdentifier = prefix + ".title"
        action.accessibilityIdentifier = prefix + actionSuffix
        action.accessibilityLabel = actionAccessibilityLabel
        toggle.accessibilityIdentifier = prefix + ".toggle"
        toggle.accessibilityLabel = expanded ? "收起搜索历史" : "展开搜索历史"
        for button in ordered {
            button.configure(keyword: button.keyword, font: font, theme: theme, identifier: prefix + ".keyword." + button.identity)
        }
        setNeedsLayout()
    }

    private func rows(width: CGFloat) -> FilterTagRows {
        FilterTagRows(width: max(1, width - 32), items: ordered.map {
            CGSize(width: max(44, $0.idealWidth), height: max(44, font.lineHeight + 20))
        }, rowSpacing: 4)
    }
    func height(for width: CGFloat) -> CGFloat {
        let geometry = rows(width: width)
        let body = expanded ? geometry.size.height : geometry.frames.first?.height ?? 0
        return headerHeight + max(body, reservesEmptyHeight ? 44 : 0) + 12
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width
        heading.frame = CGRect(x: 16, y: 0, width: max(0, width - 128), height: headerHeight)
        action.frame = CGRect(x: max(16, width - 60), y: 0, width: 44, height: headerHeight)
        toggle.bounds = CGRect(origin: .zero, size: CGSize(width: 44, height: headerHeight))
        toggle.center = CGPoint(x: max(16, width - 104) + 22, y: headerHeight / 2)
        toggle.isHidden = toggleAction == nil || rows(width: width).frames.allSatisfy { $0.minY == 0 }
        for (button, frame) in zip(ordered, rows(width: width).frames) {
            button.isHidden = !expanded && frame.minY > 0
            button.frame = frame.offsetBy(dx: 16, dy: headerHeight)
        }
        empty.frame = CGRect(x: 16, y: headerHeight, width: max(0, width - 32), height: 44)
    }
}

@MainActor
final class MusicSearchHistoryCell: MusicSearchKeywordCell {
    func configure(entries: [SearchHistoryEntry], expanded: Bool, theme: PageTheme,
                   onKeyword: @escaping (String) -> Void, onToggle: @escaping () -> Void, onClear: @escaping () -> Void) {
        configure(words: entries.map(\.text), title: "搜索历史", actionKind: .remove, prefix: "music.search.history",
            capsule: true, emptyText: nil, actionSuffix: ".clear", actionAccessibilityLabel: "清空搜索历史", reservesEmptyHeight: false, expanded: expanded, theme: theme, keyword: onKeyword, action: onClear, toggle: onToggle)
    }
}

@MainActor
final class MusicSearchSuggestionsCell: MusicSearchKeywordCell {
    func configure(keywords: [String], theme: PageTheme, onKeyword: @escaping (String) -> Void, onRotate: @escaping () -> Void) {
        var seen = Set<Data>()
        let words = Array(keywords.filter { !$0.isEmpty && seen.insert(Data($0.utf8)).inserted }.prefix(6))
        configure(words: words, title: "猜你喜欢", actionKind: .rotate, prefix: "music.search.suggestions",
            capsule: true, emptyText: "暂无推荐关键词", actionSuffix: ".rotate", actionAccessibilityLabel: "换一组推荐关键词", reservesEmptyHeight: true, expanded: true, theme: theme, keyword: onKeyword, action: onRotate)
    }
}

@MainActor
private final class MusicSearchKeywordButton: UIButton {
    let identity: String
    private(set) var keyword = ""
    private(set) var idealWidth: CGFloat = 44
    var onKeyword: ((String) -> Void)?
    private let capsule: Bool
    private let background = UIView()
    private let label = UILabel()
    private var measuredText: Data?

    init(identity: String, capsule: Bool) {
        self.identity = identity
        self.capsule = capsule
        super.init(frame: .zero)
        background.isUserInteractionEnabled = false
        background.isHidden = !capsule
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.isAccessibilityElement = false
        label.isUserInteractionEnabled = false
        addSubview(background)
        addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = .button
        addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.onKeyword?(self.keyword)
        }, for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(keyword: String, font: UIFont, theme: PageTheme, identifier: String) {
        let text = Data(keyword.utf8)
        if measuredText != text || !label.font.isEqual(font) {
            idealWidth = ceil((keyword as NSString).size(withAttributes: [.font: font]).width)
                + (capsule ? 24 : 0)
            measuredText = text
        }
        self.keyword = keyword
        label.text = keyword
        label.font = font
        label.textColor = UIColor(theme.ink)
        label.accessibilityIdentifier = identifier + ".title"
        background.backgroundColor = UIColor(theme.chip)
        background.layer.borderColor = UIColor(theme.border).cgColor
        background.layer.borderWidth = 0.5
        accessibilityIdentifier = identifier
        accessibilityLabel = keyword
        setNeedsLayout()
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.65 : 1 }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset: CGFloat = capsule ? 12 : 0
        let visualHeight = min(bounds.height, max(30, ceil(label.font.lineHeight + 12)))
        background.frame = CGRect(x: 0, y: (bounds.height - visualHeight) / 2,
                                  width: bounds.width, height: visualHeight)
        background.layer.cornerRadius = visualHeight / 2
        label.frame = CGRect(x: inset, y: 0, width: max(0, bounds.width - inset * 2), height: bounds.height)
    }
}
#endif
