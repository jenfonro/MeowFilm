#if os(iOS)
import UIKit
import MeowUI

enum NovelReaderPanel: String {
    case none, catalog, sources = "switch_source", settings
    case font = "settings:font", background = "settings:background", spacing = "settings:spacing", more = "settings:more"
    case click = "click_zones", intro = "intro_modal", automatic = "auto_read", paused = "auto_pause"
}

@MainActor
class NovelReaderSheet: UIView {
    let body = UIStackView(), header = UIStackView(), titleLabel = UILabel()
    let ink: UIColor
    var onClose: (() -> Void)?

    init(title: String, surface: UIColor, ink: UIColor) {
        self.ink = ink
        super.init(frame: .zero)
        backgroundColor = surface; tintColor = ink
        layer.cornerRadius = 18; layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        body.axis = .vertical; body.spacing = 8
        addSubview(body)
        body.translatesAutoresizingMaskIntoConstraints = false
        header.spacing = 12; header.alignment = .center
        titleLabel.text = title; titleLabel.font = .systemFont(ofSize: 17); titleLabel.textColor = ink
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        header.addArrangedSubview(titleLabel)
        let close = button("", symbol: "xmark") { [weak self] in self?.onClose?() }
        close.accessibilityLabel = "关闭"
        header.addArrangedSubview(close)
        body.addArrangedSubview(header)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 8),
            body.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -12),
            body.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            body.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            header.heightAnchor.constraint(equalToConstant: 44), close.widthAnchor.constraint(equalToConstant: 40)
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func button(_ title: String, symbol: String? = nil, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 15)
        if let symbol {
            button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)), for: .normal)
        }
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }
}

@MainActor
final class NovelReaderCatalogSheet: NovelReaderSheet, UITableViewDelegate {
    private let table = UITableView()
    private var dataSource: UITableViewDiffableDataSource<Int, Int>!
    private var reversed = false, centerSelection = false
    private let chapters: [NovelChapter], selected: Int, selectingSource: Bool
    private var projection = IndexedDiffableProjection<Int, Int, Int>()
    var onSelect: ((Int) -> Void)?
    var onRefresh: (() -> Void)?

    init(session: NovelReadingSession, surface: UIColor, ink: UIColor) {
        chapters = session.sourceSelection?.chapters ?? session.chapters
        selected = session.chapterIndex; selectingSource = session.sourceSelection != nil
        super.init(title: (selectingSource ? "选择对应章节" : "目录") + " · \(chapters.count) 章", surface: surface, ink: ink)
        let order = button("倒序") { [weak self] in self?.reverseOrder() }
        header.insertArrangedSubview(order, at: 1)
        if !selectingSource {
            header.insertArrangedSubview(button("刷新") { [weak self] in self?.onRefresh?() }, at: 2)
        }
        body.addArrangedSubview(table)
        table.backgroundColor = .clear; table.delegate = self; table.rowHeight = 48
        table.register(UITableViewCell.self, forCellReuseIdentifier: "chapter")
        dataSource = UITableViewDiffableDataSource<Int, Int>(tableView: table) { [weak self] table, path, index in
            let cell = table.dequeueReusableCell(withIdentifier: "chapter", for: path)
            guard let self else { return cell }
            var content = cell.defaultContentConfiguration()
            content.text = index == -1 ? "导读" : chapters[index].name
            content.textProperties.font = .systemFont(ofSize: 15); content.textProperties.color = ink
            content.textProperties.numberOfLines = 1
            if index >= 0, chapters[index].isVip && !chapters[index].isPay {
                content.image = UIImage(systemName: "lock", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .regular))
            }
            cell.accessoryType = index == selected && !selectingSource ? .checkmark : .none
            cell.contentConfiguration = content; cell.backgroundColor = .clear
            return cell
        }
        update()
    }
    private func reverseOrder() {
        reversed.toggle()
        (header.arrangedSubviews[1] as? UIButton)?.setTitle(reversed ? "正序" : "倒序", for: .normal)
        update()
    }
    private func update() {
        var indices = Array((selectingSource ? 0 : -1)..<chapters.count)
        if reversed { indices.reverse() }
        dataSource.applyIfNeeded(projection.update(section: 0, items: indices, id: { $0 })) { [weak self] in
            self?.centerSelection = true
            self?.setNeedsLayout()
        }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard centerSelection, table.bounds.height > 0, let path = dataSource.indexPath(for: selected) else { return }
        centerSelection = false
        table.scrollToRow(at: path, at: .middle, animated: false)
    }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        if let index = dataSource.itemIdentifier(for: indexPath) { onSelect?(index) }
    }
}
#endif
