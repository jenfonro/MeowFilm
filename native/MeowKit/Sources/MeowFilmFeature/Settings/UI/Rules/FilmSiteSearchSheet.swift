#if os(iOS)
import UIKit
import MeowUI

@MainActor
final class FilmSiteSearchSheet: PageViewController, UITableViewDelegate {
    private let owner: FilmPlaybackSettingsModel
    private let source: FilmAvailableSourceItem
    private let initialQuery: String
    private let images: ArtworkImages?
    private let onSelect: (FilmSiteSearchCandidate) -> Void
    private let search = SettingsTextField()
    private let table = SettingsTableView()
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private var results: [(rowID: String, candidate: FilmSiteSearchCandidate)] = []
    private var task: Task<Void, Never>?

    init(owner: FilmPlaybackSettingsModel, source: FilmAvailableSourceItem, query: String, images: ArtworkImages?, onSelect: @escaping (FilmSiteSearchCandidate) -> Void, themeProvider: any PageThemeProviding) {
        self.owner = owner; self.source = source; initialQuery = query; self.images = images; self.onSelect = onSelect
        super.init(themeProvider: themeProvider); pageTitle = source.name
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        search.inputAppearance = .capsule; search.placeholder = "搜索片源"; search.text = initialQuery; search.returnKeyType = .search; search.delegate = self
        search.translatesAutoresizingMaskIntoConstraints = false; table.translatesAutoresizingMaskIntoConstraints = false
        table.delegate = self; table.register(FilmSearchResultCell.self, forCellReuseIdentifier: FilmSearchResultCell.reuseIdentifier)
        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] table, index, id in
            let cell = table.dequeueReusableCell(withIdentifier: FilmSearchResultCell.reuseIdentifier, for: index) as! FilmSearchResultCell
            guard let self, let item = results.first(where: { $0.rowID == id })?.candidate else { return cell }
            cell.configure(title: item.title, subtitle: [item.remark, item.detailID.display].filter { !$0.isEmpty }.joined(separator: " · "), poster: FilmPlaybackPresentation.artwork(.string(item.poster)), images: images)
            cell.applyTheme(theme); return cell
        }
        dataSource.defaultRowAnimation = .none
        view.addSubview(search); view.addSubview(table)
        NSLayoutConstraint.activate([search.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16), search.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16), search.topAnchor.constraint(equalTo: contentTopAnchor, constant: 8), search.heightAnchor.constraint(equalToConstant: 42), table.leadingAnchor.constraint(equalTo: view.leadingAnchor), table.trailingAnchor.constraint(equalTo: view.trailingAnchor), table.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8), table.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        pageHeader.setTrailing([PageHeaderTextButton(title: "搜索") { [weak self] in self?.searchNow() }])
    }
    override func pageDidBecomeVisible() { super.pageDidBecomeVisible(); for cell in table.visibleCells.compactMap({ $0 as? FilmSearchResultCell }) { cell.setListVisible(true) } }
    override func pageDidBecomeInactive() { super.pageDidBecomeInactive(); task = nil; for cell in table.visibleCells.compactMap({ $0 as? FilmSearchResultCell }) { cell.setListVisible(false) } }
    override func applyTheme() { super.applyTheme(); search.applyTheme(theme); table.backgroundColor = .clear }
    private func searchNow() {
        let query = (search.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { results = []; render(); return }
        task = Task { [weak self, owner, source] in
            guard let self else { return }
            do {
                let page = try await owner.searchSiteDetails(sourceKey: source.sourceKey, query: query)
                guard !Task.isCancelled, isPageVisible, (search.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
                results = page.items.enumerated().map { index, item in ("detail/\(item.detailID.display)/\(index)", item) }
                render()
            } catch { guard isPageVisible else { return }; enqueueError(error.localizedDescription) }
        }
    }
    private func render() {
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>(); snapshot.appendSections([0]); snapshot.appendItems(results.map(\.rowID)); dataSource.apply(snapshot, animatingDifferences: false)
    }
    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) { (cell as? FilmSearchResultCell)?.setListVisible(isPageVisible) }
    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) { (cell as? FilmSearchResultCell)?.setListVisible(false) }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath), let item = results.first(where: { $0.rowID == id })?.candidate else { return }
        onSelect(item); navigationController?.popViewController(animated: true)
    }
}
extension FilmSiteSearchSheet: UITextFieldDelegate {
    func textFieldShouldReturn(_ textField: UITextField) -> Bool { textField.resignFirstResponder(); searchNow(); return true }
}
#endif
