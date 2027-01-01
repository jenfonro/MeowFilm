#if os(iOS)
import UIKit
import MeowRuntime
import MeowUI

@MainActor
final class FilmTargetSearchSheet: PageViewController, UITableViewDelegate {
    private let owner: FilmPlaybackSettingsModel
    private let images: ArtworkImages?
    private let onSelect: (FilmTargetMeta) -> Void
    private let search = SettingsTextField()
    private let table = SettingsTableView()
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private var candidates: [(rowID: String, target: FilmTargetMeta)] = []
    private var task: Task<Void, Never>?

    init(owner: FilmPlaybackSettingsModel, images: ArtworkImages?, onSelect: @escaping (FilmTargetMeta) -> Void, themeProvider: any PageThemeProviding) {
        self.owner = owner; self.images = images; self.onSelect = onSelect
        super.init(themeProvider: themeProvider); pageTitle = "选择影片"
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        search.inputAppearance = .capsule; search.placeholder = "搜索影片"; search.returnKeyType = .search; search.delegate = self
        search.translatesAutoresizingMaskIntoConstraints = false; table.translatesAutoresizingMaskIntoConstraints = false
        table.delegate = self; table.register(FilmSearchResultCell.self, forCellReuseIdentifier: FilmSearchResultCell.reuseIdentifier)
        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] table, index, rowID in
            let cell = table.dequeueReusableCell(withIdentifier: FilmSearchResultCell.reuseIdentifier, for: index) as! FilmSearchResultCell
            guard let self, let item = candidates.first(where: { $0.rowID == rowID })?.target else { return cell }
            let kind = item.kind == "tv" ? "剧集" : item.kind == "movie" ? "电影" : ""
            let subtitle = [item.year.map(String.init), kind].compactMap { $0 }.joined(separator: " · ")
            cell.configure(title: item.title, subtitle: subtitle, poster: FilmPlaybackPresentation.artwork(.string(item.poster)), images: images)
            cell.applyTheme(theme); return cell
        }
        dataSource.defaultRowAnimation = .none
        view.addSubview(search); view.addSubview(table)
        NSLayoutConstraint.activate([search.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16), search.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16), search.topAnchor.constraint(equalTo: contentTopAnchor, constant: 8), search.heightAnchor.constraint(equalToConstant: 42), table.leadingAnchor.constraint(equalTo: view.leadingAnchor), table.trailingAnchor.constraint(equalTo: view.trailingAnchor), table.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8), table.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        pageHeader.setTrailing([PageHeaderTextButton(title: "搜索") { [weak self] in self?.searchOnline() }])
        loadLocal()
    }
    override func pageDidBecomeVisible() { super.pageDidBecomeVisible(); for cell in table.visibleCells.compactMap({ $0 as? FilmSearchResultCell }) { cell.setListVisible(true) } }
    override func pageDidBecomeInactive() { super.pageDidBecomeInactive(); task = nil; for cell in table.visibleCells.compactMap({ $0 as? FilmSearchResultCell }) { cell.setListVisible(false) } }
    override func applyTheme() { super.applyTheme(); search.applyTheme(theme); table.backgroundColor = .clear }

    private func loadLocal() {
        var all = Array(owner.libraryMeta.targets.values)
        for entry in owner.library?.historyTargets ?? [] where !all.contains(where: { $0.targetID == entry.targetID }) {
            all.append(FilmTargetMeta(targetID: entry.targetID, title: entry.title, poster: "", kind: nil, year: nil, tmdbKind: nil, tmdbID: nil))
        }
        if let snapshot = owner.playbackSnapshot?(), !all.contains(where: { $0.targetID == snapshot.targetID }) {
            all.insert(FilmTargetMeta(targetID: snapshot.targetID, title: snapshot.work.title, poster: snapshot.work.poster, kind: nil, year: nil, tmdbKind: nil, tmdbID: nil), at: 0)
        }
        candidates = all.enumerated().map { ("local/\($0.offset)/\($0.element.targetID)", $0.element) }; render()
    }
    private func searchOnline() {
        let query = (search.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { loadLocal(); return }
        task = Task { [weak self, owner] in
            guard let self else { return }
            do {
                let results = try await owner.searchTMDBTargets(query: query)
                guard !Task.isCancelled, isPageVisible, (search.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
                candidates = results.enumerated().map { index, item in
                    ("tmdb/\(item.kind)/\(item.tmdbID)/\(index)", FilmTargetMeta(targetID: item.targetID, title: item.title, poster: item.poster, kind: item.kind, year: item.year, tmdbKind: item.kind, tmdbID: item.tmdbID))
                }
                if candidates.isEmpty { candidates = [("work/\(query)", FilmTargetMeta(targetID: "work:\(query)", title: query, poster: "", kind: nil, year: nil, tmdbKind: nil, tmdbID: nil))] }
                render()
            } catch { guard isPageVisible else { return }; enqueueError(error.localizedDescription) }
        }
    }
    private func render() {
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>(); snapshot.appendSections([0]); snapshot.appendItems(candidates.map(\.rowID)); dataSource.apply(snapshot, animatingDifferences: false)
    }
    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) { (cell as? FilmSearchResultCell)?.setListVisible(isPageVisible) }
    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) { (cell as? FilmSearchResultCell)?.setListVisible(false) }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath), let item = candidates.first(where: { $0.rowID == id })?.target else { return }
        onSelect(item); navigationController?.popViewController(animated: true)
    }
}
extension FilmTargetSearchSheet: UITextFieldDelegate {
    func textFieldShouldReturn(_ textField: UITextField) -> Bool { textField.resignFirstResponder(); searchOnline(); return true }
}
#endif
