#if os(iOS)
import UIKit
import MeowMusicPlatform
import MeowMusicNativeService
import MeowUI
import MeowDebug

@MainActor
final class MusicExclusionAddViewController: PageViewController, UITableViewDelegate {
    private enum Stage { case song, sources }
    private enum SongSource: Int { case online, queue, library }
    private let model: MusicFeature
    private let preselectedSong: MusicSong?
    private var stage: Stage = .song
    private var songSource: SongSource = .online
    private var songs: [MusicSong] = []
    private var selectedSong: MusicSong?
    private var selectedSources = Set<String>()
    private var excludedSources = Set<String>()
    private var sourceRows: [(id: String, title: String, provider: String, platform: String, providerName: String)] = []
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private let table = SettingsTableView()
    private let search = SettingsTextField()
    private let segment = UISegmentedControl(items: ["在线搜索", "当前队列", "本地曲库"])
    private let controls = UIStackView()
    private let contentStack = UIStackView()
    private let songHeader = UILabel()
    private var task: Task<Void, Never>?
    private var searchFailure: String?

    init(model: MusicFeature, preselectedSong: MusicSong? = nil, themeProvider: any PageThemeProviding) {
        self.model = model; self.preselectedSong = preselectedSong
        super.init(themeProvider: themeProvider)
        pageTitle = "添加错源"
        if let preselectedSong { selectedSong = preselectedSong; stage = .sources }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        search.inputAppearance = .capsule; search.placeholder = "搜索歌曲或歌手"
        search.addTarget(self, action: #selector(searchChanged), for: .editingChanged)
        search.returnKeyType = .search; search.delegate = self
        segment.selectedSegmentIndex = songSource.rawValue
        segment.addTarget(self, action: #selector(sourceChanged), for: .valueChanged)
        songHeader.font = .systemFont(ofSize: 16, weight: .regular); songHeader.numberOfLines = 2
        controls.axis = .vertical; controls.spacing = 8
        controls.addArrangedSubview(segment); controls.addArrangedSubview(search)
        contentStack.axis = .vertical; contentStack.spacing = 8
        contentStack.addArrangedSubview(controls); contentStack.addArrangedSubview(songHeader)
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        search.translatesAutoresizingMaskIntoConstraints = false; segment.translatesAutoresizingMaskIntoConstraints = false
        songHeader.translatesAutoresizingMaskIntoConstraints = false; table.translatesAutoresizingMaskIntoConstraints = false
        table.delegate = self; table.register(MusicExclusionAddCell.self, forCellReuseIdentifier: MusicExclusionAddCell.reuseIdentifier)
        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] table, index, id in
            let cell = table.dequeueReusableCell(withIdentifier: MusicExclusionAddCell.reuseIdentifier, for: index) as! MusicExclusionAddCell
            guard let self else { return cell }
            if stage == .song, let song = songs.first(where: { "song/\($0.songID)" == id }) {
                cell.configure(song: song, title: song.title, subtitle: song.artistText, mode: .song, selected: false, disabled: false, images: model.artworkImages)
            } else if stage == .sources, let row = sourceRows.first(where: { "source/\($0.id)" == id }) {
                cell.configure(song: selectedSong, title: row.title, subtitle: excludedSources.contains(row.id) ? "已禁用" : "", mode: .source,
                    selected: selectedSources.contains(row.id), disabled: excludedSources.contains(row.id), images: model.artworkImages)
            }
            cell.applyTheme(theme)
            return cell
        }
        dataSource.defaultRowAnimation = .none
        view.addSubview(contentStack); view.addSubview(table)
        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16), contentStack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16), contentStack.topAnchor.constraint(equalTo: contentTopAnchor, constant: 8),
            search.heightAnchor.constraint(equalToConstant: 42),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor), table.trailingAnchor.constraint(equalTo: view.trailingAnchor), table.topAnchor.constraint(equalTo: contentStack.bottomAnchor, constant: 8), table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        configureHeaderActions()
        if let preselectedSong { selectSong(preselectedSong) }
    }

    override func pageDidBecomeVisible() { super.pageDidBecomeVisible(); if stage == .song && songs.isEmpty { loadCandidates() } }
    override func pageDidBecomeInactive() { super.pageDidBecomeInactive(); task = nil }
    override func applyTheme() { super.applyTheme(); search.applyTheme(theme); table.backgroundColor = .clear; songHeader.textColor = UIColor(theme.ink); render() }

    private func configureHeaderActions() {
        pageHeader.setTrailing([PageHeaderTextButton(title: stage == .song ? "搜索" : "添加") { [weak self] in
            guard let self else { return }
            if stage == .song { if songSource == .online { searchOnline() } else { render() } } else { save() }
        }])
    }

    @objc private func sourceChanged() {
        guard let source = SongSource(rawValue: segment.selectedSegmentIndex) else { return }
        songSource = source; searchFailure = nil; search.text = ""
        if source == .online { songs = []; render() } else { loadCandidates() }
    }

    @objc private func searchChanged() {
        if stage == .song && songSource != .online { render() }
    }

    private func loadCandidates() {
        guard stage == .song, songSource != .online else { render(); return }
        let queueSongs = model.queue.entries.map { model.queue.song(for: $0) }
        task = Task { [weak self, services = model.services, songSource] in
            guard let self else { return }
            var candidates = songSource == .queue ? queueSongs : []
            if songSource == .library {
                let collections = (try? await services.collections.collections()) ?? []
                for collection in collections { candidates.append(contentsOf: (try? await services.collections.tracks(in: collection)) ?? []) }
                candidates.append(contentsOf: ((try? await services.history.playedSongs()) ?? []).map(\.track))
                do {
                    let persisted = try await services.songs.readSongs(Set(candidates.map(\.songID)))
                    candidates = candidates.compactMap { persisted[$0.songID] ?? $0 }
                } catch {
                    enqueueError(error.localizedDescription)
                }
            }
            guard !Task.isCancelled, isPageVisible else { return }
            var seen = Set<String>(); songs = candidates.filter { seen.insert($0.songID).inserted }
            render()
        }
    }

    private func searchOnline(completion: (() -> Void)? = nil) {
        let query = (search.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { render(); completion?(); return }
        searchFailure = nil
        task = Task { [weak self, catalog = model.services.catalog] in
            defer { completion?() }
            guard let self else { return }
            let outcomes = await withTaskGroup(of: (MusicPlatformID, Result<[MusicSong], Error>).self) { group in
                for platform in MusicPlatformID.allCases {
                    group.addTask {
                        do { return (platform, .success(try await catalog.search(platform: platform, query: query).items)) }
                        catch { return (platform, .failure(error)) }
                    }
                }
                var all: [(MusicPlatformID, Result<[MusicSong], Error>)] = []
                for await outcome in group { all.append(outcome) }
                return all
            }
            guard !Task.isCancelled, isPageVisible, (search.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
            let succeeded = outcomes.compactMap { try? $0.1.get() }.flatMap { $0 }
            if succeeded.isEmpty, !outcomes.isEmpty, outcomes.allSatisfy({ if case .failure = $0.1 { true } else { false } }) {
                searchFailure = outcomes.compactMap { if case .failure(let error) = $0.1 { error.localizedDescription } else { nil } }.joined(separator: " · ")
                enqueueError(searchFailure ?? "搜索失败")
            }
            var seen = Set<String>(); songs = succeeded.filter { seen.insert($0.songID).inserted }
            render()
        }
    }

    private func selectSong(_ song: MusicSong) {
        selectedSong = song; stage = .sources; pageTitle = "选择音源"
        controls.isHidden = true
        songHeader.text = "\(song.title) · \(song.artistText)"
        sourceRows = MusicPlatformID.allCases.map { platform in
            let provider = "official:\(platform.rawValue)"
            return (provider, "官方音源 · \(platform.title)", provider, platform.rawValue, "官方音源")
        }
        task = Task { [weak self, model] in
            guard let self else { return }
            let exclusions = (try? await model.services.exclusions.sourceExclusions()) ?? []
            let scripts = (try? await model.services.scripts.scriptSources()) ?? []
            sourceRows += scripts.flatMap { script in script.platforms.map { ("\(script.id)|\($0.rawValue)", "\(script.name) · \($0.title)", script.id, $0.rawValue, script.name) } }
            excludedSources = Set(sourceRows.filter { row in exclusions.contains { $0.songID == song.songID && $0.provider == row.provider && $0.platform == row.platform } }.map(\.id))
            selectedSources = []
            render()
        }
        configureHeaderActions(); render()
    }

    private func render() {
        guard isViewLoaded, dataSource != nil else { return }
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>(); snapshot.appendSections([0])
        if stage == .song {
            let query = (search.text ?? "").lowercased()
            let shown = songs.filter { query.isEmpty || $0.title.lowercased().contains(query) || $0.artistText.lowercased().contains(query) }
            snapshot.appendItems(shown.map { "song/\($0.songID)" })
        } else { snapshot.appendItems(sourceRows.map { "source/\($0.id)" }) }
        dataSource.apply(snapshot, animatingDifferences: false)
        if stage == .sources {
            let currentIDs = Set(dataSource.snapshot().itemIdentifiers)
            let rows = sourceRows.map { "source/\($0.id)" }.filter { currentIDs.contains($0) }
            if !rows.isEmpty { var current = dataSource.snapshot(); current.reconfigureItems(rows); dataSource.apply(current, animatingDifferences: false) }
        }
    }

    private func save() {
        guard let song = selectedSong else { return }
        let items = sourceRows.filter { selectedSources.contains($0.id) && !excludedSources.contains($0.id) }.map { (provider: $0.provider, platform: $0.platform, providerName: $0.providerName) }
        guard !items.isEmpty else { return }
        runPageTask(key: "music.exclusion.add") { [weak self, model] in
            guard let self else { return }
            try await model.services.exclusions.excludeSources(songID: song.songID, items: items)
            navigationController?.popViewController(animated: true)
        }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
        if stage == .song, let song = songs.first(where: { "song/\($0.songID)" == id }) { selectSong(song) }
        else if stage == .sources, let row = sourceRows.first(where: { "source/\($0.id)" == id }), !excludedSources.contains(row.id) {
            if !selectedSources.insert(row.id).inserted { selectedSources.remove(row.id) }
            render()
        }
    }

    func debugSnapshot(maxItems: Int) -> [String: DebugJSONValue] {
        ["stage": .string(stage == .song ? "songs" : "sources"), "filter": .string(search.text ?? ""),
         "items": .array(stage == .song ? songs.prefix(maxItems).map { .object(["id": .string($0.songID), "title": .string($0.title), "artist": .string($0.artistText)]) } : sourceRows.prefix(maxItems).map { .object(["id": .string($0.id), "title": .string($0.title), "selected": .bool(selectedSources.contains($0.id)), "disabled": .bool(excludedSources.contains($0.id))]) })]
    }
    func debugLoad() { loadCandidates() }
    func debugSearch(_ query: String, completion: @escaping () -> Void) {
        search.text = query
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { songs = []; render(); completion(); return }
        searchOnline(completion: completion)
    }
    func debugSelectSong(_ id: String) throws {
        guard let song = songs.first(where: { $0.songID == id }) else { throw DebugAPIError.notFound("Unknown song") }
        selectSong(song)
    }
    func debugToggleSource(_ id: String) { guard !excludedSources.contains(id) else { return }; if !selectedSources.insert(id).inserted { selectedSources.remove(id) }; render() }
    func debugSubmit() async throws {
        guard let song = selectedSong else { throw DebugAPIError.invalidState("Select a song") }
        let items = sourceRows.filter { selectedSources.contains($0.id) && !excludedSources.contains($0.id) }.map { (provider: $0.provider, platform: $0.platform, providerName: $0.providerName) }
        try await model.services.exclusions.excludeSources(songID: song.songID, items: items)
    }
}

@MainActor
private final class MusicExclusionAddCell: UITableViewCell, PageThemeable {
    enum Mode { case song, source }
    static let reuseIdentifier = "MusicExclusionAddCell"
    private let art = MusicArtworkView(size: 46)
    private let title = UILabel(); private let subtitle = UILabel(); private let mark = UILabel()
    private var labelsLeading: NSLayoutConstraint!
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        title.font = .systemFont(ofSize: 16, weight: .regular); subtitle.font = .systemFont(ofSize: 13, weight: .regular); mark.font = .systemFont(ofSize: 14, weight: .regular)
        let labels = UIStackView(arrangedSubviews: [title, subtitle]); labels.axis = .vertical; labels.spacing = 4
        [art, labels, mark].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; contentView.addSubview($0) }
        labelsLeading = labels.leadingAnchor.constraint(equalTo: art.trailingAnchor, constant: 12)
        NSLayoutConstraint.activate([art.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14), art.centerYAnchor.constraint(equalTo: contentView.centerYAnchor), labelsLeading, labels.centerYAnchor.constraint(equalTo: contentView.centerYAnchor), mark.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -22), mark.leadingAnchor.constraint(greaterThanOrEqualTo: labels.trailingAnchor, constant: 8), mark.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)])
        selectionStyle = .none
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(song: MusicSong?, title: String, subtitle: String, mode: Mode, selected: Bool, disabled: Bool, images: MusicArtworkImages) {
        self.title.text = title; self.subtitle.text = subtitle; mark.text = mode == .song ? "›" : (disabled ? "已禁用" : selected ? "✓" : "□")
        mark.textColor = disabled ? .tertiaryLabel : .secondaryLabel; isUserInteractionEnabled = !disabled
        if let song { art.load(song, images: images) }
        art.isHidden = mode == .source
        labelsLeading.constant = mode == .source ? -46 : 12
    }
    func applyTheme(_ theme: PageTheme) { title.textColor = .label; subtitle.textColor = .secondaryLabel; art.applyTheme(theme); backgroundColor = .clear; contentView.backgroundColor = .clear }
}

extension MusicExclusionAddViewController: UITextFieldDelegate {
    func textFieldShouldReturn(_ textField: UITextField) -> Bool { textField.resignFirstResponder(); searchOnline(); return true }
}
#endif
