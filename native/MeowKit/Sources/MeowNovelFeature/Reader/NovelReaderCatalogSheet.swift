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
    let body = UIStackView(), header = UIStackView(), titleLabel = UILabel(); let ink: UIColor; var onClose: (() -> Void)?
    init(title: String, surface: UIColor, ink: UIColor) {
        self.ink = ink; super.init(frame: .zero); backgroundColor = surface; tintColor = ink
        layer.cornerRadius = 24; layer.borderWidth = 0.5; layer.borderColor = ink.withAlphaComponent(0.12).cgColor
        body.axis = .vertical; body.spacing = 8; body.translatesAutoresizingMaskIntoConstraints = false; addSubview(body)
        let handle = UIView(); handle.backgroundColor = ink.withAlphaComponent(0.35); handle.layer.cornerRadius = 2; handle.translatesAutoresizingMaskIntoConstraints = false; addSubview(handle)
        header.axis = .horizontal; header.alignment = .center; header.spacing = 8; titleLabel.text = title; titleLabel.font = .systemFont(ofSize: 17); titleLabel.textColor = ink; header.addArrangedSubview(titleLabel); body.addArrangedSubview(header)
        NSLayoutConstraint.activate([handle.topAnchor.constraint(equalTo: topAnchor, constant: 8), handle.centerXAnchor.constraint(equalTo: centerXAnchor), handle.widthAnchor.constraint(equalToConstant: 36), handle.heightAnchor.constraint(equalToConstant: 4), body.topAnchor.constraint(equalTo: topAnchor, constant: 20), body.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16), body.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16), body.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12), header.heightAnchor.constraint(equalToConstant: 40)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    func button(_ title: String, icon: PageIcon.Kind? = nil, action: @escaping () -> Void) -> UIButton { let b = UIButton(type: .system); b.setTitle(title, for: .normal); b.titleLabel?.font = .systemFont(ofSize: 14); if let icon { b.setImage(PageIcon.image(icon, size: PageIconMetrics.Size.menu), for: .normal) }; b.addAction(UIAction { _ in action() }, for: .touchUpInside); return b }
}

@MainActor
final class NovelReaderCatalogSheet: NovelReaderSheet, UITableViewDelegate {
    private let table = UITableView(); private var dataSource: UITableViewDiffableDataSource<Int, Int>!; private let chapters: [NovelChapter], selected: Int, selectingSource: Bool; private var reversed = false, shouldCenter = true; private var projection = IndexedDiffableProjection<Int, Int, Int>(); var onSelect: ((Int) -> Void)?; var onRefresh: (() -> Void)?
    init(session: NovelReadingSession, surface: UIColor, ink: UIColor) {
        chapters = session.sourceSelection?.chapters ?? session.chapters; selected = session.chapterIndex; selectingSource = session.sourceSelection != nil; super.init(title: "目录 (\(chapters.count))", surface: surface, ink: ink)
        let controls = UIStackView(); controls.distribution = .fillEqually; controls.addArrangedSubview(button("倒序") { [weak self] in guard let self else { return }; reversed.toggle(); (controls.arrangedSubviews.first as? UIButton)?.setTitle(reversed ? "正序" : "倒序", for: .normal); apply() }); controls.addArrangedSubview(button("顶部") { [weak self] in self?.table.setContentOffset(.zero, animated: false) }); controls.addArrangedSubview(button("底部") { [weak self] in guard let self else { return }; table.setContentOffset(CGPoint(x: 0, y: max(0, table.contentSize.height-table.bounds.height)), animated: false) }); controls.addArrangedSubview(button("刷新") { [weak self] in self?.onRefresh?() }); body.addArrangedSubview(controls); body.addArrangedSubview(table)
        table.delegate = self; table.backgroundColor = .clear; table.rowHeight = 42; table.register(UITableViewCell.self, forCellReuseIdentifier: "chapter")
        dataSource = UITableViewDiffableDataSource<Int, Int>(tableView: table) { [weak self] table, path, index in let cell = table.dequeueReusableCell(withIdentifier: "chapter", for: path); guard let self else { return cell }; var c = cell.defaultContentConfiguration(); c.text = chapters[index].name; c.image = chapters[index].isVip && !chapters[index].isPay ? UIImage(systemName: "lock.fill") : nil; c.textProperties.font = .systemFont(ofSize: 15); c.textProperties.color = ink; cell.contentConfiguration = c; cell.backgroundColor = index == selected && !selectingSource ? UIColor.systemBlue.withAlphaComponent(0.14) : .clear; cell.layer.cornerRadius = 12; cell.accessoryType = index == selected && !selectingSource ? .checkmark : .none; return cell }; apply()
    }
    private func apply() {
        var values = Array(0..<chapters.count); if reversed { values.reverse() }; shouldCenter = true
        dataSource.applyIfNeeded(projection.update(section: 0, items: values, id: { $0 }), animatingDifferences: false) { [weak self] in self?.positionCurrentIfNeeded() }
    }
    func positionCurrentIfNeeded() {
        guard shouldCenter, table.bounds.height > 0, chapters.indices.contains(selected), let path = dataSource.indexPath(for: selected) else { return }
        shouldCenter = false; table.scrollToRow(at: path, at: .middle, animated: false)
    }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) { if let index = dataSource.itemIdentifier(for: indexPath) { onSelect?(index) } }
}
#endif
