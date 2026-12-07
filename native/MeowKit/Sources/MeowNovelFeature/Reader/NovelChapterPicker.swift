#if os(iOS)
import UIKit
import Combine
import MeowUI

@MainActor
final class NovelChapterPicker: PageViewController, UITableViewDelegate {
    private let chapters: [NovelChapter]
    private let selected: Int
    private let choose: (Int) -> Void
    private let refresh: (() -> Void)?
    var onCancel: (() -> Void)?
    private var chosen = false
    private var reversed = false
    private let table = UITableView(frame: .zero, style: .plain)
    private var dataSource: UITableViewDiffableDataSource<Int, Int>!
    private var projection = IndexedDiffableProjection<Int, Int, Int>()

    init(chapters: [NovelChapter], selected: Int, title: String, themeProvider: any PageThemeProviding,
         refresh: (() -> Void)? = nil, choose: @escaping (Int) -> Void) {
        self.chapters = chapters; self.selected = selected; self.choose = choose; self.refresh = refresh
        super.init(themeProvider: themeProvider); pageTitle = title
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        table.backgroundColor = .clear
        table.delegate = self
        table.rowHeight = UITableView.automaticDimension; table.estimatedRowHeight = 52
        table.accessibilityIdentifier = "novel.catalog"
        table.register(NovelChapterCell.self, forCellReuseIdentifier: NovelChapterCell.reuseIdentifier)
        view.addSubview(table); table.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([table.topAnchor.constraint(equalTo: contentTopAnchor), table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            table.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor), table.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor)])
        dataSource = UITableViewDiffableDataSource<Int, Int>(tableView: table) { [weak self] tableView, indexPath, chapterIndex in
            let cell = tableView.dequeueReusableCell(withIdentifier: NovelChapterCell.reuseIdentifier, for: indexPath) as! NovelChapterCell
            if let self, self.chapters.indices.contains(chapterIndex) {
                cell.configure(chapter: self.chapters[chapterIndex], selected: chapterIndex == self.selected, theme: self.theme)
            }
            return cell
        }
        dataSource.defaultRowAnimation = .none
        let order = PageHeaderTextButton(title: "倒序") { [weak self] in
            guard let self else { return }
            self.reversed.toggle()
            self.applyChapterSnapshot()
            self.scrollToCurrent()
        }
        var buttons: [UIButton] = [order]
        if let refresh { buttons.append(PageHeaderTextButton(title: "刷新") { [weak self] in refresh(); self?.navigationController?.popViewController(animated: true) }) }
        pageHeader.setTrailing(buttons)
        applyChapterSnapshot()
    }

    override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded, dataSource != nil else { return }
        for indexPath in table.indexPathsForVisibleRows ?? [] {
            guard let chapterIndex = dataSource.itemIdentifier(for: indexPath),
                  chapters.indices.contains(chapterIndex),
                  let cell = table.cellForRow(at: indexPath) as? NovelChapterCell else { continue }
            cell.configure(chapter: chapters[chapterIndex], selected: chapterIndex == selected, theme: theme)
        }
    }

    override func pageDidFinishAppearing() { scrollToCurrent() }
    override func pageDidBecomeInactive() { if !chosen { onCancel?() } }

    private func applyChapterSnapshot() {
        let indices = Array(chapters.indices)
        let update = projection.update(section: 0, items: reversed ? Array(indices.reversed()) : indices, id: { $0 }, isChanged: !=)
        dataSource.applyIfNeeded(update, animatingDifferences: false)
    }

    private func scrollToCurrent() {
        guard chapters.indices.contains(selected), let indexPath = dataSource.indexPath(for: selected) else { return }
        table.scrollToRow(at: indexPath, at: .middle, animated: false)
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let index = dataSource.itemIdentifier(for: indexPath) else { return }
        chosen = true; choose(index); navigationController?.popViewController(animated: true)
    }
}

@MainActor
private final class NovelChapterCell: UITableViewCell {
    static let reuseIdentifier = "novel.chapter"
    private let lockIcon = UIImageView(image: UIImage(systemName: "lock"))

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: .default, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        lockIcon.accessibilityLabel = "付费章节"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        accessoryType = .none
        accessoryView = nil
    }

    func configure(chapter: NovelChapter, selected: Bool, theme: PageTheme) {
        var content = UIListContentConfiguration.cell()
        content.text = chapter.name
        content.textProperties.font = .preferredFont(forTextStyle: .body)
        content.textProperties.adjustsFontForContentSizeCategory = true
        content.textProperties.numberOfLines = 0
        content.textProperties.color = UIColor(selected ? theme.accent : theme.ink)
        contentConfiguration = content
        tintColor = UIColor(theme.accent)
        if chapter.isVip && !chapter.isPay {
            lockIcon.tintColor = UIColor(theme.muted)
            accessoryType = .none
            accessoryView = lockIcon
        } else {
            accessoryView = nil
            accessoryType = selected ? .checkmark : .none
        }
    }
}
#endif
