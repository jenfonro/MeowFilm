#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import Combine
import MeowUI

@MainActor
public final class MusicSearchResultsViewController: SearchPageViewController,
    UITableViewDelegate
{
    enum Kind: Hashable {
        case all, songs, playlists, additional(String)
        static let music: [Kind] = [.all, .songs, .playlists]
        var isAdditional: Bool { if case .additional = self { return true }; return false }
        var title: String {
            switch self { case .all: return "综合"; case .songs: return "单曲"; case .playlists: return "歌单"; case .additional: return "" }
        }
    }
    let model: MusicViewModel
    let appearance: MusicAppearancePreferencesStore
    weak var router: (any MusicUIRouting)?
    let preferences: MusicSearchPreferencesStore
    let history: SearchHistoryStore
    let additionalCategories: [SearchResultCategory]
    let primaryTarget: SearchTargetOption
    var additionalContents: [String: any SearchResultContent] = [:]
    let results: MusicSearchResultsModel
    let actions: MusicSearchActions
    private let categories = MusicSearchResultTabsView()
    private lazy var pager = MeowUI.RetainedPagesController(
        pageFactories: (Kind.music + additionalCategories.map { .additional($0.target.id) }).map { kind in
            { [unowned self] in self.controller(for: kind)! }
        }, allowsHorizontalPaging: true)
    private var categoriesHeight: NSLayoutConstraint!
    var pages: [Kind: MusicSearchTableController] = [:]
    var selected = Kind.all
    var paging = false
    private var pagingOriginIndex: Int?
    private var pagingTargetIndex: Int?
    private var pendingKind: Kind?
    var songRows: [Data: (song: MusicSearchSong, index: Int)] = [:]
    var renderedSongs: [MusicSearchSong] = []
    var renderedPlaylists: [MusicPublicBrowseCollection] = []
    private var renderedRequest: UUID?
    var submittedKeyword: String
    var allKinds: [Kind] { Kind.music + additionalCategories.map { .additional($0.target.id) } }
    var kinds: [Kind] {
        if !additionalCategories.isEmpty { return Kind.music + additionalCategories.map { .additional($0.target.id) } }
        return results.preferences.searchPlaylists ? Kind.music : [.songs]
    }
    private func controller(for kind: Kind) -> UIViewController? {
        if case .additional(let id) = kind { return additionalContents[id]?.controller }
        return pages[kind]
    }

    public init(model: MusicViewModel, query: String, appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding,
         router: (any MusicUIRouting)?, history: SearchHistoryStore,
         primaryTarget: SearchTargetOption = .init(id: "music", title: "音乐", placeholder: "搜索歌曲、歌手、歌单"),
         additionalCategories: [SearchResultCategory] = [], initialTargetID: String? = nil) {
        submittedKeyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = model; self.appearance = appearance; self.router = router
        self.history = history
        self.additionalCategories = additionalCategories; self.primaryTarget = primaryTarget
        selected = additionalCategories.first(where: { $0.target.id == initialTargetID }).map { .additional($0.target.id) } ?? .all
        preferences = model.searchPreferences
        actions = MusicSearchActions(model: model)
        results = MusicSearchResultsModel(owner: model)
        super.init(themeProvider: themeProvider, query: query)
        searchTargets = [primaryTarget] + additionalCategories.map(\.target)
        searchTargetID = initialTargetID ?? primaryTarget.id
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        if searchTargets.isEmpty { searchField.placeholder = primaryTarget.placeholder }
        onSubmit = { [weak self] _ in self?.submit() }
        categories.onSelect = { [weak self] index in
            guard let self, self.kinds.indices.contains(index) else { return }
            self.select(self.kinds[index], animated: true)
        }
        view.addSubview(categories)
        categories.translatesAutoresizingMaskIntoConstraints = false
        additionalContents = Dictionary(
            additionalCategories.map { ($0.target.id, $0.makeContent()) },
            uniquingKeysWith: { first, _ in first }
        )
        for content in additionalContents.values {
            content.applyTheme(theme)
        }
        for (index, kind) in Kind.music.enumerated() {
            let page = MusicSearchTableController()
            page.table.tag = index
            page.table.accessibilityIdentifier = "music.search.results.page.\(index)"
            page.table.delegate = self
            page.table.delaysContentTouches = false
            page.table.canCancelContentTouches = true
            page.table.backgroundColor = .clear; page.table.separatorStyle = .none
            page.table.sectionHeaderTopPadding = 0
            page.table.estimatedSectionHeaderHeight = 0
            page.table.estimatedSectionFooterHeight = 0
            page.table.register(MusicSearchSongCell.self, forCellReuseIdentifier: MusicSearchSongCell.reuseIdentifier)
            page.table.register(MusicSearchSectionHeaderCell.self,
                                forCellReuseIdentifier: MusicSearchSectionHeaderCell.reuseIdentifier)
            page.table.register(MusicSearchPlaylistCell.self, forCellReuseIdentifier: "Playlists")
            page.table.register(MusicSearchStatusCell.self, forCellReuseIdentifier: MusicSearchStatusCell.reuseIdentifier)
            page.dataSource = UITableViewDiffableDataSource(tableView: page.table) { [weak self] view, path, id in
                self?.makeCell(in: view, at: path, id: id)
            }
            page.onLayout = { [weak self, weak page] in
                guard let self, let page, page.columns != self.playlistColumns(page.table) else { return }
                self.render()
            }
            pages[kind] = page
        }
        addChild(pager)
        pager.onScrollProgress = { [weak self] in self?.categories.setPosition($0) }
        pager.didSelect = { [weak self] index in
            guard let self else { return }
            let all = Kind.music + additionalCategories.map { Kind.additional($0.target.id) }
            selected = all[index]
            synchronizeSearchTarget(); finishPagingTransition(at: selected); activateSelectedContent()
        }
        view.addSubview(pager.view)
        pager.view.translatesAutoresizingMaskIntoConstraints = false
        categoriesHeight = categories.heightAnchor.constraint(equalToConstant: 48)
        NSLayoutConstraint.activate([
            categories.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            categories.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            categories.topAnchor.constraint(equalTo: contentTopAnchor),
            categoriesHeight,
            pager.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pager.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pager.view.topAnchor.constraint(equalTo: categories.bottomAnchor),
            pager.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        pager.didMove(toParent: self)
        observeDistinct(results.$selectionState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(results.$contentState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(results.$activityState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }

        observeDistinct(actions.$contentState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisibleSongs() }
        observeDistinct(actions.$activityState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisibleSongs() }

        observeDistinct(actions.$feedbackState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.showActionError() }

        observeDistinct(model.accountChanges) { [weak self] _ in
            guard let self else { return }
            _ = results.syncAccess(accountChanged: true)
            if isPageVisible { activateSelectedContent() }
            render()
        }
        observeDistinct(model.libraryState.$collections.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.actions.refreshFavorites()
            self?.updateVisibleSongs()
        }
        observeDistinct(model.playbackState.$transport.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisibleSongs() }
        observeDistinct(appearance.$preferences.map(\.playlistView).removeDuplicates().dropFirst().eraseToAnyPublisher(), whenVisible: true) {
            [weak self] _ in self?.render()
        }
        select(selected, animated: false)
    }

    public override func pageDidBecomeActive() {
        let preferences = self.preferences
        runPageTask { await preferences.reload() }
        _ = results.syncAccess()
        actions.setActive(true)
        activateSelectedContent()
        render()
    }

    public override func pageDidBecomeInactive() {
        results.disappear(); actions.suspend()
        for content in additionalContents.values { content.close() }
        updateLoadingSkeletons()
    }
    public override func pageDidBecomeHidden() {
        results.disappear()
        results.holdPagination()
        paging = false
        pendingKind = nil
        finishPagingTransition(at: selected)
        resetPlaylistPressFeedback()
        updatePlaylistDisplayVisibility(visible: false)
    }
    public override func pageDidBecomeVisible() {
        activateSelectedContent()
        updateLoadingSkeletons()
        updateVisibleSongs()
        updatePlaylistDisplayVisibility(visible: true)
        showActionError(); showSearchFailure()
    }

    public override func applyTheme() {
        super.applyTheme()
        categories.applyTheme(theme)
        for content in additionalContents.values { content.applyTheme(theme) }
        updateVisibleSongs()
        for page in pages.values {
            for path in page.table.indexPathsForVisibleRows ?? [] {
                guard let id = page.dataSource.itemIdentifier(for: path),
                      let cell = page.table.cellForRow(at: path) else { continue }
                if case .playlists = id { configurePlaylistCell(cell, id: id, page: page) }
                else if case .status(let section) = id,
                        let statusCell = cell as? MusicSearchStatusCell {
                    configureStatusCell(statusCell, in: page.table, section: section)
                }
                else if case .heading(let section) = id,
                        let cell = cell as? MusicSearchSectionHeaderCell {
                    configureHeaderCell(cell, in: page.table, section: section)
                }
            }
        }
    }

    public override func shouldBeginInteractiveBack(at point: CGPoint, in view: UIView) -> Bool {
        kinds.firstIndex(of: selected) == 0 && !paging
    }

    private func finishPagingTransition(at kind: Kind) {
        pagingOriginIndex = nil
        pagingTargetIndex = nil
        let index = kinds.firstIndex(of: kind) ?? 0
        categories.setSelectedIndex(index)
        categories.setPosition(CGFloat(index))
        updateLoadingSkeletons()
        updatePlaylistDisplayVisibility(visible: isPageVisible)
    }
    private func synchronizeSearchTarget() {
        if case .additional(let id) = selected { searchTargetID = id }
        else { searchTargetID = primaryTarget.id }
    }
    private func activateSelectedContent() {
        guard isPageVisible, !submittedKeyword.isEmpty else { return }
        for (id, content) in additionalContents {
            if selected != .additional(id) { content.cancel() }
        }
        if case .additional(let id) = selected {
            results.holdPagination()
            additionalContents[id]?.submit(submittedKeyword)
        } else if !model.isClosed {
            if !results.query.utf8.elementsEqual(submittedKeyword.utf8) {
                results.disappear()
                results.submit(submittedKeyword, preferences: preferences.preferences)
                results.appear()
                results.holdPagination()
            } else { results.appear() }
        }
    }
    private func updateLoadingSkeletons() {
        for (kind, page) in pages {
            for skeleton in page.skeletons.values {
                skeleton.setDisplayVisible(isPageVisible && selected == kind)
            }
        }
    }
    private func submit() {
        let query = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        let additional = additionalCategories.first { $0.target.id == searchTargetID }
        guard additional != nil || !model.isClosed else { return }
        if !submittedKeyword.utf8.elementsEqual(query.utf8) {
            results.disappear()
            for content in additionalContents.values { content.cancel() }
        }
        submittedKeyword = query
        Task { await history.record(query) }
        model.query = query
        actions.suspend()
        actions.setActive(true)
        select(additional.map { .additional($0.target.id) } ?? (kinds.contains(.all) ? .all : .songs), animated: false)
    }
    private func reconcileAccess() {
        let open = !model.isClosed
        let keyword = submittedKeyword
        guard results.syncAccess() else { return }
        if isPageVisible, open, !selected.isAdditional, !keyword.isEmpty {
            results.submit(keyword, preferences: preferences.preferences)
            results.holdPagination()
        }
        actions.setActive(open)
        render()
    }
    private func render() {
        guard isViewLoaded else { return }
        if !paging, !kinds.contains(selected) { selected = .songs }
        pager.setVisibleIndices(kinds.compactMap { allKinds.firstIndex(of: $0) })
        if !paging { pager.select(allKinds.firstIndex(of: selected)!, animated: false) }
        let titles = kinds.map { kind -> String in
            if case .additional(let id) = kind { return additionalCategories.first { $0.target.id == id }?.target.title ?? "" }
            return kind.title
        }
        categories.setTitles(titles, theme: theme)
        categories.isHidden = titles.count <= 1
        categoriesHeight.constant = categories.isHidden ? 0 : 48
        if !paging {
            let index = kinds.firstIndex(of: selected) ?? 0
            categories.setSelectedIndex(index)
            categories.setPosition(CGFloat(index))
        }
        let requestChanged = renderedRequest != results.requestID
        let songsChanged = requestChanged || renderedSongs != results.songs
        let playlistsChanged = requestChanged || renderedPlaylists != results.playlists
        var changedSongs: Set<Data> = []
        if songsChanged {
            let previousSongs = songRows
            songRows = Dictionary(
                results.songs.enumerated().map {
                    (Data($0.element.id.utf8), (song: $0.element, index: $0.offset))
                },
                uniquingKeysWith: { first, _ in first }
            )
            changedSongs = Set(songRows.keys.filter {
                guard let previous = previousSongs[$0], let row = songRows[$0] else { return false }
                return requestChanged || previous.song != row.song || previous.index != row.index
            })
            renderedSongs = results.songs
        }
        if playlistsChanged { renderedPlaylists = results.playlists }
        renderedRequest = results.requestID
        for (kind, page) in pages {
            let columns = playlistColumns(page.table)
            let updateSongs = songsChanged && kind != .playlists
            let updatePlaylists = (playlistsChanged || page.columns != columns) && kind != .songs
            var headers: [Int: MusicSearchHeaderState] = [:]
            var footers: [Int: MusicSearchFooterState] = [:]
            for section in 0...1 {
                if let title = headingTitle(kind: kind, section: section) {
                    headers[section] = .init(title: title,
                        showsPlay: section == 0 && !results.songs.isEmpty, request: results.requestID)
                }
                footers[section] = footerState(kind: kind, section: section)
            }
            guard updateSongs || updatePlaylists ||
                    page.headerStates != headers || page.footerStates != footers else { continue }
            let previous = page.dataSource.snapshot()
            let previousItems = Set(previous.itemIdentifiers)
            var changed: [MusicSearchResultRowID] = []
            if updatePlaylists {
                let previousRows = page.playlistRows
                page.playlistRows = [:]
                page.playlistRowIDs = []
                let count = playlistCount(kind)
                for start in stride(from: 0, to: count, by: columns) {
                    let items = Array(results.playlists[start..<min(start + columns, count)])
                    let id = Data(items[0].id.utf8)
                    guard page.playlistRows[id] == nil else { continue }
                    page.playlistRows[id] = items
                    page.playlistRowIDs.append(id)
                    if let oldItems = previousRows[id],
                       requestChanged || page.columns != columns || oldItems != items {
                        changed.append(.playlists(id))
                    }
                }
            }
            var sectionRows: [[MusicSearchResultRowID]] = [[], []]
            if headers[0] != nil { sectionRows[0].append(contentsOf: [.heading(0)]) }
            if kind != .playlists {
                let songs = kind == .all ? Array(results.songs.prefix(5)) : results.songs
                let songIDs = songs.map { MusicSearchResultRowID.song(Data($0.id.utf8)) }
                sectionRows[0].append(contentsOf: songIDs)
                let admitted = songIDs
                if updateSongs {
                    changed += admitted.filter {
                        if case .song(let id) = $0 { return previousItems.contains($0) && changedSongs.contains(id) }
                        return false
                    }
                }
            }
            if footers[0] != nil { sectionRows[0].append(contentsOf: [.status(0)]) }
            if headers[1] != nil { sectionRows[1].append(contentsOf: [.heading(1)]) }
            if kind != .songs {
                let playlistIDs = page.playlistRowIDs.map(MusicSearchResultRowID.playlists)
                sectionRows[1].append(contentsOf: playlistIDs)
            }
            if footers[1] != nil { sectionRows[1].append(contentsOf: [.status(1)]) }
            for section in 0...1 {
                if headers[section] != nil, page.headerStates[section] != nil,
                   headers[section] != page.headerStates[section] {
                    changed.append(.heading(section))
                }
                if footers[section] != nil, page.footerStates[section] != nil,
                   footers[section] != page.footerStates[section] {
                    changed.append(.status(section))
                }
            }
            page.columns = columns
            page.headerStates = headers
            page.footerStates = footers
            let reconfigured = changed.filter { previousItems.contains($0) }
            let update = page.projection.update(sections: sectionRows.enumerated().map { section, ids in
                (id: section, items: ids.map { id in
                    let song: MusicSearchSong?
                    let playlists: [MusicPublicBrowseCollection]
                    switch id {
                    case .song(let key): song = songRows[key]?.song; playlists = []
                    case .playlists(let key): song = nil; playlists = page.playlistRows[key] ?? []
                    default: song = nil; playlists = []
                    }
                    return MusicSearchTableController.RowProjection(id: id, song: song, playlists: playlists,
                        header: headers[section], footer: footers[section], columns: columns)
                })
            }, id: \.id)
            let snapshot = update.snapshot
            page.dataSource.applyIfNeeded(update, animatingDifferences: false)
        }
        showActionError()
        showSearchFailure()
    }

    func select(_ kind: Kind, animated: Bool) {
        let all = Kind.music + additionalCategories.map { Kind.additional($0.target.id) }
        guard let index = all.firstIndex(of: kind) else { return }
        selected = kind
        results.holdPagination()
        pager.select(index, animated: animated)
        synchronizeSearchTarget(); finishPagingTransition(at: kind); activateSelectedContent()
    }
}
#endif
