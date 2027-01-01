#if os(iOS)
import UIKit
import Combine
import MeowUI
import MeowRuntime

@MainActor
final class FilmPlaybackLibraryController: PageViewController, UITableViewDelegate {
    private let owner: FilmPlaybackSettingsModel
    let area: FilmPlaybackLibrary.Area
    private let images: ArtworkImages?
    private let search = SettingsTextField()
    private let table = SettingsTableView()
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private var groups: [(id: String, title: String, poster: String, count: Int)] = []

    init(owner: FilmPlaybackSettingsModel, area: FilmPlaybackLibrary.Area, images: ArtworkImages? = nil, themeProvider: any PageThemeProviding) {
        self.owner = owner; self.area = area; self.images = images
        super.init(themeProvider: themeProvider)
        pageTitle = area == .manual ? "人工匹配管理" : "匹配禁用管理"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        search.inputAppearance = .capsule
        search.placeholder = "搜索影片"
        search.addTarget(self, action: #selector(filterChanged), for: .editingChanged)
        search.translatesAutoresizingMaskIntoConstraints = false
        table.translatesAutoresizingMaskIntoConstraints = false
        table.delegate = self
        table.register(FilmLibraryGroupCell.self, forCellReuseIdentifier: FilmLibraryGroupCell.reuseIdentifier)
        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] tableView, indexPath, id in
            guard let self else { return UITableViewCell() }
            guard let group = groups.first(where: { $0.id == id }) else {
                let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
                cell.textLabel?.text = search.text?.isEmpty == false ? "无匹配结果" : (area == .manual ? "暂无人工匹配" : "暂无禁用源")
                cell.textLabel?.font = .systemFont(ofSize: 15, weight: .regular)
                cell.textLabel?.textColor = UIColor(theme.ink)
                cell.backgroundColor = .clear; cell.contentView.backgroundColor = .clear
                cell.accessoryType = .none; cell.selectionStyle = .none
                return cell
            }
            guard let cell = tableView.dequeueReusableCell(withIdentifier: FilmLibraryGroupCell.reuseIdentifier, for: indexPath) as? FilmLibraryGroupCell else { return UITableViewCell() }
            cell.configure(title: group.title, subtitle: "", count: group.count, area: area,
                posterURL: FilmPlaybackPresentation.artwork(.string(group.poster)), images: images)
            cell.accessoryType = .disclosureIndicator; cell.selectionStyle = .default
            cell.applyTheme(theme)
            return cell
        }
        dataSource.defaultRowAnimation = .none
        view.addSubview(search); view.addSubview(table)
        NSLayoutConstraint.activate([
            search.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16), search.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            search.topAnchor.constraint(equalTo: contentTopAnchor, constant: 8), search.heightAnchor.constraint(equalToConstant: 42),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor), table.trailingAnchor.constraint(equalTo: view.trailingAnchor), table.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8), table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        if area == .manual {
            pageHeader.setTrailing([PageHeaderButton(image: PageIcon.image(.plus, size: PageIconMetrics.Size.pageHeader), accessibilityLabel: "添加人工匹配", action: { [weak self] in self?.add() })])
        } else {
            pageHeader.setTrailing([])
        }
        observe(owner.$library.dropFirst().map { _ in () }.eraseToAnyPublisher(), whenVisible: true) { [weak self] in self?.render() }
        observe(owner.$busy.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(), whenVisible: true) { [weak self] in self?.render() }
    }

    override func pageDidBecomeVisible() { super.pageDidBecomeVisible(); load(); for cell in table.visibleCells.compactMap({ $0 as? FilmLibraryGroupCell }) { cell.setListVisible(true) } }
    override func pageDidBecomeInactive() { super.pageDidBecomeInactive(); for cell in table.visibleCells.compactMap({ $0 as? FilmLibraryGroupCell }) { cell.setListVisible(false) } }
    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) { (cell as? FilmLibraryGroupCell)?.setListVisible(isPageVisible) }
    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) { (cell as? FilmLibraryGroupCell)?.setListVisible(false) }
    override func applyTheme() { super.applyTheme(); search.applyTheme(theme); table.backgroundColor = .clear }
    @objc private func filterChanged() { render() }

    private func load() {
        runPageTask(key: "film.playback.library") { [owner, area] in try await owner.loadLibrary(area: area, force: true) }
    }

    private func render() {
        guard isViewLoaded, dataSource != nil, let library = owner.library, library.area == area else { return }
        let oldGroups = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        var order: [String] = []
        for item in area == .manual ? library.manual.map(\.targetID) : library.blocks.map(\.targetID) where !order.contains(item) { order.append(item) }
        if area == .blocks {
            pageHeader.setTrailing(library.blocks.isEmpty ? [] : [PageHeaderTextButton(title: "全部解除") { [weak self] in self?.clearAll() }])
        }
        groups = order.map { id in
            let count = area == .manual ? library.manual.filter { $0.targetID == id }.count : library.blocks.filter { $0.targetID == id }.count
            let title = owner.displayTarget(for: id)
            return (id, title, owner.libraryMeta.targets[id]?.poster ?? "", count)
        }
        let query = (search.text ?? "").lowercased()
        let visible = groups.filter { group in
            let names: [String]
            if area == .manual {
                names = (library.manual.filter { $0.targetID == group.id && $0.kind == "site" }).compactMap { $0.value["sourceKey"]?.filmText }.map(owner.displaySourceName(for:))
            } else {
                names = library.blocks.filter { $0.targetID == group.id }.map { owner.displaySourceName(for: $0.sourceKey) }
            }
            return query.isEmpty || group.title.lowercased().contains(query) || names.contains { $0.lowercased().contains(query) }
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0]); snapshot.appendItems(visible.isEmpty ? ["empty"] : visible.map(\.id))
        let changed = groups.compactMap { group -> String? in
            guard let previous = oldGroups[group.id], previous.title != group.title || previous.poster != group.poster || previous.count != group.count,
                  snapshot.itemIdentifiers.contains(group.id) else { return nil }
            return group.id
        }
        if !changed.isEmpty { snapshot.reconfigureItems(changed) }
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let id = dataSource.itemIdentifier(for: indexPath), id != "empty", groups.contains(where: { $0.id == id }) else { return }
        let page: UIViewController = area == .manual
            ? FilmManualMatchDetailController(owner: owner, targetID: id, images: images, themeProvider: themeProvider)
            : FilmMatchBlocksDetailController(owner: owner, targetID: id, images: images, themeProvider: themeProvider)
        navigationController?.pushViewController(page, animated: true)
    }

    func debugOpenAdd() { add() }

    private func add() {
        navigationController?.pushViewController(FilmManualMatchEditor(owner: owner, item: nil, images: images, themeProvider: themeProvider), animated: true)
    }
    private func clearAll() {
        presentPageConfirmation(title: "解除全部片源禁用", confirmTitle: "解除", destructive: true) { [weak self] in
            guard let self else { return }
            runPageTask(key: "film.blocks.clear") { [owner] in try await owner.removeBlock() }
        }
    }

    var debugGroups: [(id: String, title: String, count: Int)] { groups.map { ($0.id, $0.title, $0.count) } }
    var debugFilter: String { search.text ?? "" }
    func debugRefresh() { load() }
    func debugFilter(_ text: String) { search.text = text; render() }
    func debugOpenGroup(_ id: String) {
        let page: UIViewController = area == .manual
            ? FilmManualMatchDetailController(owner: owner, targetID: id, images: images, themeProvider: themeProvider)
            : FilmMatchBlocksDetailController(owner: owner, targetID: id, images: images, themeProvider: themeProvider)
        navigationController?.pushViewController(page, animated: false)
    }
}
#endif
