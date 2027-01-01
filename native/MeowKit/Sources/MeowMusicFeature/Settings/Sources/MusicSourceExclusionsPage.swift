#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import Combine
import MeowUI

@MainActor
final class MusicSourceExclusionsViewController: PageViewController, UITableViewDelegate {
    private struct Group: Hashable {
        let songID: String
        let title: String
        let artist: String
        let count: Int
    }
    let model: MusicFeature
    let appearance: MusicAppearancePreferencesStore
    private let search = SettingsTextField()
    private let table = SettingsTableView()
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private var rows: [MusicSourceExclusion] = []
    private var groups: [String: Group] = [:]
    private var songsByID: [String: MusicSong] = [:]
    private var loading = false
    private var observationStarted = false
    var debugGroups: [(id: String, title: String, artist: String, count: Int)] { groups.values.map { ($0.songID, $0.title, $0.artist, $0.count) } }
    var debugFilter: String { search.text ?? "" }

    init(model: MusicFeature, appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        self.model = model; self.appearance = appearance
        super.init(themeProvider: themeProvider)
        pageTitle = "错源管理"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        search.inputAppearance = .capsule
        search.placeholder = "搜索歌曲或歌手"
        search.addTarget(self, action: #selector(filterChanged), for: .editingChanged)
        search.translatesAutoresizingMaskIntoConstraints = false
        table.translatesAutoresizingMaskIntoConstraints = false
        table.delegate = self
        table.register(MusicExclusionSongCell.self, forCellReuseIdentifier: MusicExclusionSongCell.reuseIdentifier)
        table.register(UITableViewCell.self, forCellReuseIdentifier: "MusicExclusionEmptyCell")
        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] table, index, id in
            guard let self else { return UITableViewCell() }
            guard let group = groups[id] else {
                let cell = table.dequeueReusableCell(withIdentifier: "MusicExclusionEmptyCell", for: index)
                let query = (search.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                cell.textLabel?.text = query.isEmpty ? "暂无错源" : "无匹配结果"
                cell.textLabel?.font = .systemFont(ofSize: 15, weight: .regular)
                cell.textLabel?.textColor = UIColor(theme.ink)
                cell.backgroundColor = .clear; cell.contentView.backgroundColor = .clear
                cell.accessoryType = .none; cell.selectionStyle = .none
                return cell
            }
            guard let cell = table.dequeueReusableCell(withIdentifier: MusicExclusionSongCell.reuseIdentifier, for: index) as? MusicExclusionSongCell else { return UITableViewCell() }
            cell.configure(song: songsByID[group.songID], title: group.title, artist: group.artist, count: group.count, images: model.artworkImages)
            cell.accessoryType = .disclosureIndicator; cell.selectionStyle = .default
            cell.applyTheme(theme)
            return cell
        }
        dataSource.defaultRowAnimation = .none
        view.addSubview(search); view.addSubview(table)
        NSLayoutConstraint.activate([
            search.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            search.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            search.topAnchor.constraint(equalTo: contentTopAnchor, constant: 8), search.heightAnchor.constraint(equalToConstant: 42),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor), table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8), table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        pageHeader.setTrailing([PageHeaderButton(image: PageIcon.image(.plus, size: PageIconMetrics.Size.pageHeader), accessibilityLabel: "添加错源", action: { [weak self] in self?.add() })])
    }

    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        if !observationStarted {
            observationStarted = true
            runObservationTask(key: "music.exclusions.changes") { [weak self] in
                guard let self else { return }
                for await _ in model.services.exclusions.changes() where isPageVisible { await reload() }
            }
        }
        reload()
        for cell in table.visibleCells.compactMap({ $0 as? MusicExclusionSongCell }) { cell.setListVisible(true) }
    }
    override func pageDidBecomeInactive() { super.pageDidBecomeInactive(); for cell in table.visibleCells.compactMap({ $0 as? MusicExclusionSongCell }) { cell.setListVisible(false) } }
    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) { (cell as? MusicExclusionSongCell)?.setListVisible(isPageVisible) }
    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) { (cell as? MusicExclusionSongCell)?.setListVisible(false) }
    override func applyTheme() { super.applyTheme(); search.applyTheme(theme); table.backgroundColor = .clear }

    @objc private func filterChanged() { render() }

    private func reload() {
        guard isPageActive, !loading else { return }
        loading = true
        runPageTask(key: "music.exclusions.reload", onFinally: { [weak self] in self?.loading = false }) { [weak self] in
            guard let self else { return }
            rows = try await model.services.exclusions.sourceExclusions()
            let songIDs = Set(rows.map(\.songID))
            let songs = try await model.services.songs.readSongs(songIDs)
            songsByID = songs
            let previousGroups = groups
            var nextGroups: [String: Group] = [:]
            var ordered: [Group] = []
            for row in rows {
                guard nextGroups[row.songID] == nil else { continue }
                let song = songs[row.songID]
                let count = rows.filter { $0.songID == row.songID }.count
                let group = Group(songID: row.songID, title: song?.title ?? row.title,
                    artist: song?.artistText ?? row.artist, count: count)
                nextGroups[row.songID] = group
                ordered.append(group)
            }
            groups = nextGroups
            render(groups: ordered, changedIDs: Set(ordered.compactMap { previousGroups[$0.songID] == $0 ? nil : $0.songID }))
        }
    }

    private func render(groups values: [Group]? = nil, changedIDs: Set<String> = []) {
        guard isViewLoaded, dataSource != nil else { return }
        let query = (search.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = values ?? groups.values.sorted { lhs, rhs in
            let left = rows.firstIndex(where: { $0.songID == lhs.songID }) ?? .max
            let right = rows.firstIndex(where: { $0.songID == rhs.songID }) ?? .max
            return left < right
        }
        let filtered = all.filter { query.isEmpty || $0.title.lowercased().contains(query) || $0.artist.lowercased().contains(query) }
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(filtered.map(\.songID).isEmpty ? ["empty"] : filtered.map(\.songID))
        let stableChanged = changedIDs.filter { snapshot.itemIdentifiers.contains($0) }
        if !stableChanged.isEmpty { snapshot.reconfigureItems(Array(stableChanged)) }
        dataSource.apply(snapshot, animatingDifferences: false)
    }


    func debugSetFilter(_ query: String) { search.text = query; render() }
    func debugReload() { reload() }
    func debugOpenAdd() { add() }
    func debugOpenGroup(_ id: String) {
        navigationController?.pushViewController(MusicSongExclusionDetailViewController(model: model, songID: id, themeProvider: themeProvider), animated: false)
    }

    private func add() {
        navigationController?.pushViewController(MusicExclusionAddViewController(model: model, themeProvider: themeProvider), animated: true)
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let songID = dataSource.itemIdentifier(for: indexPath), groups[songID] != nil else { return }
        navigationController?.pushViewController(MusicSongExclusionDetailViewController(model: model, songID: songID, themeProvider: themeProvider), animated: true)
    }
}
#endif
