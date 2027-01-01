// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import Combine
import MeowMusicNativeService
import MeowMusicPlatform
import MeowUI
import UIKit

@MainActor
private final class MusicSearchTrailingAccessoryHost: UIView {
    private(set) var accessory: UIView?

    func mount(_ view: UIView?) {
        guard accessory !== view else { return }
        accessory?.removeFromSuperview()
        accessory = view
        guard let view else {
            return
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
}

@MainActor
public final class MusicSearchResultsViewController: SearchPageViewController, UITableViewDelegate, MusicHandoffEligiblePage {
    public var isMusicHandoffEligible: Bool {
        switch selected {
        case .all, .songs, .playlists: return true
        case .additional: return false
        }
    }
    enum Kind: Hashable {
        case all, songs, playlists, additional(String)
        static let music: [Kind] = [.all, .songs, .playlists]
        var isAdditional: Bool { if case .additional = self { return true }; return false }
        var title: String {
            switch self {
            case .all: return "综合"
            case .songs: return "单曲"
            case .playlists: return "歌单"
            case .additional: return ""
            }
        }
    }
    let library: MusicLibraryController
    let queue: MusicQueueController
    let playback: MusicPlaybackController
    let accounts: MusicAccountAccessStore
    let resolver: MusicSourceResolver
    let exclusions: MusicExclusionService
    let sourceSession: MusicSourceSessionController
    let artworkImages: MusicArtworkImages
    let appearance: MusicAppearancePreferencesStore
    let preferences: MusicSearchPreferencesStore
    let history: SearchHistoryStore
    let results: MusicSearchResultsModel
    private let catalog: MusicCatalogService
    weak var router: (any MusicUIRouting)?
    let additionalCategories: [SearchResultCategory]
    let primaryTarget: SearchTargetOption
    var additionalContents: [String: any SearchResultContent] = [:]
    var pages: [Kind: MusicSearchTableController] = [:]
    var selected = Kind.all
    var renderedSongs: [MusicSearchSong] { results.songs }
    var renderedPlaylists: [MusicPublicBrowseCollection] { results.playlists }
    var submittedKeyword: String
    private var syncingSearchTarget = false
    private var paginationDragStarted = false
    var songRows: [Data: (song: MusicSearchSong, index: Int)] = [:]
    var actionTask: Task<Void, Never>?
    private var loadingPlaylistID: String?
    private var emptyStateLabels: [Kind: UILabel] = [:]
    private var emptyStateContainers: [Kind: UIView] = [:]
    private var emptyStateSpinners: [Kind: UIActivityIndicatorView] = [:]
    private static let overviewSongSlots = 5
    private static let songRowHeight: CGFloat = 72
    private static let overviewSongFooterHeight: CGFloat = 64
    private struct FooterKey: Hashable { let kind: Kind; let section: Int }
    private var footerSpinnerViews: [FooterKey: (footer: UIView, spinner: UIActivityIndicatorView)] = [:]
    var kinds: [Kind] {
        (results.preferences.searchPlaylists || !additionalCategories.isEmpty ? Kind.music : [.songs])
            + additionalCategories.map { .additional($0.target.id) }
    }
    private lazy var categories = PageUnderlineTabsView(fontSize: 15, indicatorTone: .accent,
        indicatorBottomInset: 9, defaultSpacing: 16, minSpacing: 10, allowsHorizontalScrolling: true) { [weak self] index in
        guard let self, self.kinds.indices.contains(index) else { return }
        self.select(self.kinds[index], animated: true)
    }
    private let historyOverlay = SearchHistoryOverlayView()
    var isSearchHistoryOpen: Bool { historyOverlay.isPresented }
    private let tabRow = UIView()
    private let trailingAccessoryHost = MusicSearchTrailingAccessoryHost()
    private var categoriesTrailingToRow: NSLayoutConstraint!
    private var categoriesTrailingToAccessory: NSLayoutConstraint!
    private var accessoryWidth: NSLayoutConstraint!
    private var categoryTitles: [String] = []
    private var isPagingDragging = false
    private var isAnimatingPager = false
    private lazy var pager = RetainedPagesController(pageFactories: allKinds.map { kind in
        { [unowned self] in
            if case .additional(let id) = kind { return self.additionalContents[id]!.controller }
            return self.pages[kind]!
        }
    }, allowsHorizontalPaging: true)
    private var allKinds: [Kind] { Kind.music + additionalCategories.map { .additional($0.target.id) } }

    public init(catalog: MusicCatalogService, songs: MusicSongService, matcher: MusicSongMatcher,
         accounts: MusicAccountAccessStore, library: MusicLibraryController, queue: MusicQueueController,
         playback: MusicPlaybackController, resolver: MusicSourceResolver, exclusions: MusicExclusionService,
         sourceSession: MusicSourceSessionController, artworkImages: MusicArtworkImages,
         preferences: MusicSearchPreferencesStore, cache: MusicSearchResultsCache.Storage, query: String, appearance: MusicAppearancePreferencesStore,
         themeProvider: any PageThemeProviding, router: (any MusicUIRouting)?, history: SearchHistoryStore,
         primaryTarget: SearchTargetOption = .init(id: "music", title: "音乐", placeholder: "搜索歌曲、歌手、歌单"),
         additionalCategories: [SearchResultCategory] = [], initialTargetID: String? = nil,
         searchActivity: MusicSearchActivityTracker? = nil) {
        self.catalog = catalog
        self.accounts = accounts
        self.library = library
        self.queue = queue
        self.playback = playback
        self.resolver = resolver
        self.exclusions = exclusions
        self.sourceSession = sourceSession
        self.artworkImages = artworkImages
        self.preferences = preferences
        self.appearance = appearance
        self.router = router
        self.history = history
        self.primaryTarget = primaryTarget
        self.additionalCategories = additionalCategories
        submittedKeyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        selected = additionalCategories.first { $0.target.id == initialTargetID }.map { .additional($0.target.id) } ?? (preferences.preferences.searchPlaylists ? .all : .songs)
        results = .init(catalog: catalog, songs: songs, matcher: matcher, accounts: accounts, cache: cache, activity: searchActivity)
        super.init(themeProvider: themeProvider, query: query)
        searchTargets = [primaryTarget] + additionalCategories.map(\.target)
        syncSearchTarget(initialTargetID ?? primaryTarget.id)
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        onSubmit = { [weak self] _ in self?.submit() }
        categories.accessibilityIdentifier = "music.search.results.tabs"
        categories.expandsHitArea = true
        additionalContents = Dictionary(uniqueKeysWithValues: additionalCategories.map { ($0.target.id, $0.makeContent()) })
        for (index, kind) in Kind.music.enumerated() {
            let page = MusicSearchTableController()
            let table = page.table
            table.tag = index
            table.delegate = self
            table.backgroundColor = .clear
            table.separatorStyle = .none
            table.sectionHeaderTopPadding = 0
            table.accessibilityIdentifier = "music.search.results.page.\(index)"
            table.register(MusicSearchSongCell.self, forCellReuseIdentifier: MusicSearchSongCell.reuseIdentifier)
            table.register(MusicSearchPlaylistCell.self, forCellReuseIdentifier: "Playlists")
            table.register(MusicSearchSectionHeaderCell.self, forCellReuseIdentifier: MusicSearchSectionHeaderCell.reuseIdentifier)
            table.register(MusicSearchStatusCell.self, forCellReuseIdentifier: MusicSearchStatusCell.reuseIdentifier)
            page.dataSource = UITableViewDiffableDataSource(tableView: table) { [weak self] table, path, id in
                self?.cell(in: table, at: path, id: id)
            }
            pages[kind] = page
        }
        addChild(pager)
        view.addSubview(tabRow)
        tabRow.addSubview(categories)
        tabRow.addSubview(trailingAccessoryHost)
        view.addSubview(pager.view)
        tabRow.translatesAutoresizingMaskIntoConstraints = false
        categories.translatesAutoresizingMaskIntoConstraints = false
        trailingAccessoryHost.translatesAutoresizingMaskIntoConstraints = false
        pager.view.translatesAutoresizingMaskIntoConstraints = false
        categories.setContentHuggingPriority(.defaultLow, for: .horizontal)
        categories.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        trailingAccessoryHost.setContentHuggingPriority(.required, for: .horizontal)
        trailingAccessoryHost.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailingAccessoryHost.isHidden = true
        categoriesTrailingToRow = categories.trailingAnchor.constraint(equalTo: tabRow.trailingAnchor)
        categoriesTrailingToAccessory = categories.trailingAnchor.constraint(equalTo: trailingAccessoryHost.leadingAnchor, constant: -12)
        accessoryWidth = trailingAccessoryHost.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            tabRow.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            tabRow.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            tabRow.topAnchor.constraint(equalTo: contentTopAnchor),
            tabRow.heightAnchor.constraint(equalToConstant: 48),
            categories.leadingAnchor.constraint(equalTo: tabRow.leadingAnchor),
            categories.topAnchor.constraint(equalTo: tabRow.topAnchor),
            categories.bottomAnchor.constraint(equalTo: tabRow.bottomAnchor),
            categoriesTrailingToRow,
            trailingAccessoryHost.trailingAnchor.constraint(equalTo: tabRow.trailingAnchor),
            trailingAccessoryHost.topAnchor.constraint(equalTo: tabRow.topAnchor),
            trailingAccessoryHost.bottomAnchor.constraint(equalTo: tabRow.bottomAnchor),
            accessoryWidth,
            pager.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pager.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pager.view.topAnchor.constraint(equalTo: tabRow.bottomAnchor),
            pager.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        pager.didMove(toParent: self)
        view.addSubview(historyOverlay)
        historyOverlay.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            historyOverlay.topAnchor.constraint(equalTo: contentTopAnchor),
            historyOverlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            historyOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            historyOverlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        historyOverlay.onSelect = { [weak self] in self?.selectSearchHistory($0) }
        historyOverlay.onRemove = { [weak self] in self?.removeSearchHistory($0) }
        historyOverlay.onClear = { [weak self] in self?.clearSearchHistory() }
        historyOverlay.onDismiss = { [weak self] in self?.closeSearchHistory(resignFocus: true) }
        historyOverlay.setItems(history.entries.map(\.text))
        observeDistinct(history.$entries.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.refreshSearchHistory()
        }
        observeDistinct(history.$persistenceError.eraseToAnyPublisher(), whenVisible: true) { [weak self] message in
            self?.syncErrorSource("history", message: message)
        }
        pager.willSelect = { [weak self] _, duration in
            self?.isAnimatingPager = duration > 0
            self?.results.holdPagination()
            self?.setPlaylistVisibility(false)
        }
        pager.onScrollProgress = { [weak self] position in
            guard let self else { return }
            if abs(position - position.rounded()) > 0.0001 {
                self.isPagingDragging = true
            } else {
                self.isPagingDragging = false
                self.isAnimatingPager = false
            }
            self.categories.setPosition(position)
        }
        pager.didSelect = { [weak self] index in
            guard let self else { return }
            self.isAnimatingPager = false
            let target = self.allKinds[index]
            if self.selected != target { self.select(target, animated: false) }
        }
        observeDistinct(results.$songs.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(results.$playlists.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(results.$songsLoading.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(results.$playlistsLoading.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(results.$songFailures.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(results.$playlistFailures.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(library.$favoriteSongIDs.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisibleSongs() }
        observeDistinct(library.$isChangingLibrary.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisibleSongs() }
        observeDistinct(queue.$queueState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisiblePlayback() }
        observeDistinct(preferences.$preferences.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(appearance.$preferences.map(\.playlistView).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(queue.$isChangingQueue.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisibleSongs() }
        observeDistinct(playback.$phase.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisiblePlayback() }
        observeDistinct(accounts.$snapshots.eraseToAnyPublisher()) { [weak self] _ in
            guard let self, self.results.syncAccess() else { return }
            self.activateSelectedContent()
            self.render()
        }
        select(selected, animated: false)
    }

    public override func pageDidBecomeActive() {
        _ = results.syncAccess()
        runPageTask { [preferences] in await preferences.reload() }
    }
    public override func pageApplicationWillResignActive() { updateVisiblePlayback() }
    public override func pageApplicationDidBecomeActive() { updateVisiblePlayback() }
    public override func pageDidBecomeVisible() {
        updateVisiblePlayback()
        activateSelectedContent()
        render()
        setPlaylistVisibility(true)
    }
    public override func pageDidBecomeHidden() {
        isPagingDragging = false
        isAnimatingPager = false
        results.disappear()
        for content in additionalContents.values { content.setPresentationVisible(false) }
        setPlaylistVisibility(false)
        updateVisiblePlayback()
    }
    public override func pageDidBecomeInactive() {
        results.disappear()
        for content in additionalContents.values { content.close() }
    }
    public override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        categories.applyTheme(theme)
        historyOverlay.applyTheme(theme)
        for content in additionalContents.values { content.applyTheme(theme) }
        for label in emptyStateLabels.values { label.textColor = UIColor(theme.muted) }
        for spinner in emptyStateSpinners.values { spinner.color = UIColor(theme.muted) }
        for entry in footerSpinnerViews.values { entry.spinner.color = UIColor(theme.muted) }
        render()
        for page in pages.values {
            for path in page.table.indexPathsForVisibleRows ?? [] {
                guard let id = page.dataSource.itemIdentifier(for: path) else { continue }
                guard let cell = page.table.cellForRow(at: path) else { continue }
                configure(cell, in: page, id: id)
            }
        }
    }

    public override func shouldBeginInteractiveBack(at point: CGPoint, in view: UIView) -> Bool {
        guard super.shouldBeginInteractiveBack(at: point, in: view) else { return false }
        return (!isSearchHistoryOpen && kinds.first == selected) || self.view.convert(point, from: view).x <= 28
    }

    public override func searchFieldDidBeginEditing() { openSearchHistory() }
    public override func searchFieldDidTapWhileEditing() { openSearchHistory() }
    public override func searchFieldDidEndEditing() { closeSearchHistory(resignFocus: false) }
    public override func searchTargetMenuWillOpen() { closeSearchHistory(resignFocus: false) }
    public override func searchPresentationWillDisappear() {
        closeSearchHistory(resignFocus: true, animated: false)
    }

    public override var keyCommands: [UIKeyCommand]? {
        guard isSearchHistoryOpen else { return super.keyCommands }
        let escape = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(dismissSearchHistory))
        escape.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [escape]
    }

    @objc private func dismissSearchHistory() { closeSearchHistory(resignFocus: true) }

    var canOpenSearchHistory: Bool {
        isViewLoaded && isPageVisible && presentedViewController == nil
            && navigationController?.presentedViewController == nil
            && view.window?.rootViewController?.presentedViewController == nil
            && !history.entries.isEmpty
    }

    func openSearchHistory(animated: Bool = true) {
        guard canOpenSearchHistory else { return }
        if PagePopupMenu.isPresented { PagePopupMenu.dismissActive(animated: false) }
        refreshSearchHistory()
        historyOverlay.applyTheme(theme)
        historyOverlay.setPresented(true, animated: animated)
    }

    func closeSearchHistory(resignFocus: Bool, animated: Bool = true) {
        historyOverlay.setPresented(false, animated: animated)
        if resignFocus, searchField.isFirstResponder { searchField.resignFirstResponder() }
    }

    func selectSearchHistory(_ keyword: String) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        closeSearchHistory(resignFocus: true)
        query = trimmed
        submit()
    }

    private func removeSearchHistory(_ keyword: String) {
        runPageTask { [history] in await history.remove(keyword) }
    }

    private func clearSearchHistory() {
        runPageTask { [history] in await history.clear() }
    }

    func refreshSearchHistory(animated: Bool = true) {
        historyOverlay.setItems(history.entries.map(\.text))
        if history.entries.isEmpty, isSearchHistoryOpen {
            closeSearchHistory(resignFocus: false, animated: animated)
        }
    }

    private func syncSearchTarget(_ id: String) {
        guard !syncingSearchTarget, searchTargetID != id else { return }
        syncingSearchTarget = true
        defer { syncingSearchTarget = false }
        searchTargetID = id
    }

    func select(_ kind: Kind, animated: Bool) {
        guard let index = allKinds.firstIndex(of: kind) else { return }
        selected = kind
        switch kind {
        case .additional(let id): syncSearchTarget(id)
        case .songs, .playlists: syncSearchTarget(primaryTarget.id)
        case .all: break
        }
        guard isViewLoaded else { return }
        pager.select(index, animated: animated)
        results.holdPagination()
        activateSelectedContent()
        render()
    }
    func submit() {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        submittedKeyword = keyword
        Task { await history.record(keyword) }
        results.clear()
        select(additionalCategories.first { $0.target.id == searchTargetID }.map { .additional($0.target.id) } ?? (preferences.preferences.searchPlaylists ? .all : .songs), animated: false)
    }
    private func activateSelectedContent() {
        let previous = selected
        if !kinds.contains(selected) { selected = .songs }
        for (id, content) in additionalContents {
            content.setPresentationVisible(isPageVisible && selected == .additional(id))
        }
        guard isViewLoaded, isPageVisible else { return }
        if previous != selected, let index = allKinds.firstIndex(of: selected) { pager.select(index, animated: false) }
        // Keep short first-page requests alive when moving between tabs; their
        // completed snapshots are reused by the selected tab in O(1).
        if case .additional(let id) = selected {
            syncSearchTarget(id)
            results.disappear()
            additionalContents[id]?.submit(submittedKeyword)
        } else {
            if selected != .all { syncSearchTarget(primaryTarget.id) }
            if !results.isCurrentQuery(submittedKeyword) {
                results.submit(submittedKeyword, preferences: preferences.preferences)
                results.holdPagination()
            }
            results.appear()
        }
        setPlaylistVisibility(true)
    }

    func render() {
        guard isViewLoaded, !pages.isEmpty else { return }
        if !kinds.contains(selected) {
            select(.songs, animated: false)
            return
        }
        pager.setVisibleIndices(kinds.compactMap { allKinds.firstIndex(of: $0) })
        let titles = kinds.map { kind in
            if case .additional(let id) = kind { return additionalCategories.first { $0.target.id == id }!.target.title }
            return kind.title
        }
        let titlesChanged = categoryTitles != titles
        if titlesChanged {
            categoryTitles = titles
            categories.titles = titles
            categories.itemAccessibilityIdentifiers = titles.indices.map { "music.search.results.tab.\($0)" }
        }
        categories.applyTheme(theme)
        if titlesChanged || (!isPagingDragging && !isAnimatingPager) {
            categories.setPosition(CGFloat(kinds.firstIndex(of: selected) ?? 0))
        }
        updateTrailingAccessory()
        songRows = Dictionary(uniqueKeysWithValues: results.songs.enumerated().map { (Data($0.element.id.utf8), ($0.element, $0.offset)) })
        for (kind, page) in pages {
            let centeredMessage = emptyStateMessage(kind)
            let showsEmptySpinner = kind != .all && isEmptyLoading(kind)
            if centeredMessage != nil || showsEmptySpinner {
                let (background, label, spinner) = emptyStateBackground(for: kind, table: page.table)
                label.text = centeredMessage
                label.isHidden = centeredMessage == nil
                if showsEmptySpinner, isPageVisible, selected == kind {
                    spinner.startAnimating()
                } else {
                    spinner.stopAnimating()
                }
                page.table.backgroundView = background
                page.dataSource.applyIfNeeded(page.projection.update(sections: [], id: \.id), animatingDifferences: false)
                for (key, entry) in footerSpinnerViews where key.kind == kind { entry.spinner.stopAnimating() }
                continue
            }
            emptyStateSpinners[kind]?.stopAnimating()
            page.table.backgroundView = nil
            let columns = playlistColumns(page.table)
            var sections: [(id: Int, items: [MusicSearchTableController.RowProjection])] = []
            for section in 0...1 where section == 0 ? kind != .playlists : kind != .songs {
                let header = MusicSearchHeaderState(title: section == 0 ? "单曲" : "歌单", showsPlay: section == 0 && !results.songs.isEmpty, query: results.query)
                let footer = footerState(kind: kind, section: section)
                var rows: [MusicSearchTableController.RowProjection] = []
                func row(_ id: MusicSearchResultRowID, song: MusicSearchSong? = nil, playlists: [MusicPublicBrowseCollection] = []) -> MusicSearchTableController.RowProjection {
                    let heading: MusicSearchHeaderState?
                    let status: MusicSearchFooterState?
                    if case .heading = id { heading = header } else { heading = nil }
                    if case .status = id { status = footer } else { status = nil }
                    return .init(id: id, song: song, playlists: playlists, header: heading, footer: status,
                        columns: playlists.isEmpty ? 1 : columns)
                }
                rows.append(row(.heading(section)))
                if section == 0 {
                    for song in kind == .all ? Array(results.songs.prefix(5)) : results.songs { rows.append(row(.song(Data(song.id.utf8)), song: song)) }
                } else {
                    let collections = kind == .all ? Array(results.playlists.prefix(5)) : results.playlists
                    var retained: [Data: [MusicPublicBrowseCollection]] = [:]
                    for start in stride(from: 0, to: collections.count, by: columns) {
                        let items = Array(collections[start..<min(start + columns, collections.count)])
                        let key = Data(items[0].id.utf8)
                        retained[key] = items
                        rows.append(row(.playlists(key), playlists: items))
                    }
                    page.playlistRows = retained
                }
                if footer != nil { rows.append(row(.status(section))) }
                sections.append((section, rows))
            }
            page.columns = columns
            page.dataSource.applyIfNeeded(page.projection.update(sections: sections, id: \.id), animatingDifferences: false)
            for (key, entry) in footerSpinnerViews where key.kind == kind {
                let loading = key.section == 0
                    ? (key.kind == .all ? isOverviewSongsPending() : results.songsLoading)
                    : results.playlistsLoading
                if !loading { entry.spinner.stopAnimating() }
            }
        }
        showSearchFailure()
    }

    private func emptyStateBackground(for kind: Kind, table: UITableView) -> (UIView, UILabel, UIActivityIndicatorView) {
        if let background = emptyStateContainers[kind],
           let label = emptyStateLabels[kind],
           let spinner = emptyStateSpinners[kind] {
            return (background, label, spinner)
        }
        let background = UIView(frame: table.bounds)
        background.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let label = UILabel()
        label.textColor = UIColor(theme.muted)
        label.font = .systemFont(ofSize: 15, weight: .regular)
        label.textAlignment = .center
        label.numberOfLines = 0
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.hidesWhenStopped = true
        spinner.color = UIColor(theme.muted)
        background.addSubview(label)
        background.addSubview(spinner)
        label.translatesAutoresizingMaskIntoConstraints = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -24),
            label.centerYAnchor.constraint(equalTo: background.centerYAnchor),
            label.topAnchor.constraint(greaterThanOrEqualTo: background.topAnchor, constant: 24),
            label.bottomAnchor.constraint(lessThanOrEqualTo: background.bottomAnchor, constant: -24),
            spinner.centerXAnchor.constraint(equalTo: background.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: background.centerYAnchor),
        ])
        emptyStateContainers[kind] = background
        emptyStateLabels[kind] = label
        emptyStateSpinners[kind] = spinner
        return (background, label, spinner)
    }

    private func isEmptyLoading(_ kind: Kind) -> Bool {
        let songsEmpty = results.songs.isEmpty
        let playlistsEmpty = results.playlists.isEmpty
        if kind == .all { return false }
        let isSongs = kind == .songs
        let empty = isSongs ? songsEmpty : playlistsEmpty
        let loading = isSongs ? results.songsLoading : results.playlistsLoading
        return empty && loading
    }

    private func updateTrailingAccessory() {
        let accessory: UIView?
        if case .additional(let id) = selected {
            accessory = additionalContents[id]?.trailingAccessoryView
        } else {
            accessory = nil
        }
        trailingAccessoryHost.mount(accessory)
        trailingAccessoryHost.isHidden = accessory == nil
        if accessory == nil {
            categoriesTrailingToAccessory.isActive = false
            accessoryWidth.constant = 0
            accessoryWidth.isActive = true
            categoriesTrailingToRow.isActive = true
        } else {
            categoriesTrailingToRow.isActive = false
            accessoryWidth.isActive = false
            categoriesTrailingToAccessory.isActive = true
        }
    }

    private func emptyStateMessage(_ kind: Kind) -> String? {
        let songsEmpty = results.songs.isEmpty
        let playlistsEmpty = results.playlists.isEmpty
        if kind == .all {
            guard songsEmpty, playlistsEmpty, !results.songsLoading, !results.playlistsLoading else { return nil }
            if results.songPlatformsEmpty && results.playlistPlatformsEmpty { return "尚未启用搜索平台" }
            if !results.songFailures.isEmpty || !results.playlistFailures.isEmpty {
                return (results.songFailures.first ?? results.playlistFailures.first)?.error.localizedDescription ?? "搜索暂不可用"
            }
            guard results.songsLoaded && results.playlistsLoaded else { return nil }
            return "未找到内容"
        }
        let isSongs = kind == .songs
        let empty = isSongs ? songsEmpty : playlistsEmpty
        let loading = isSongs ? results.songsLoading : results.playlistsLoading
        let failures = isSongs ? results.songFailures : results.playlistFailures
        let noPlatforms = isSongs ? results.songPlatformsEmpty : results.playlistPlatformsEmpty
        let loaded = isSongs ? results.songsLoaded : results.playlistsLoaded
        guard empty, !loading else { return nil }
        if noPlatforms { return "尚未启用搜索平台" }
        if let failure = failures.first { return failure.error.localizedDescription }
        guard loaded else { return nil }
        return isSongs ? "未找到歌曲" : "未找到歌单"
    }

    private func cell(in table: UITableView, at path: IndexPath, id: MusicSearchResultRowID) -> UITableViewCell {
        let identifier: String
        switch id {
        case .song: identifier = MusicSearchSongCell.reuseIdentifier
        case .playlists: identifier = "Playlists"
        case .heading: identifier = MusicSearchSectionHeaderCell.reuseIdentifier
        case .status: identifier = MusicSearchStatusCell.reuseIdentifier
        }
        let cell = table.dequeueReusableCell(withIdentifier: identifier, for: path)
        configure(cell, in: pages[Kind.music[table.tag]]!, id: id)
        return cell
    }
    private func configure(_ cell: UITableViewCell, in page: MusicSearchTableController, id: MusicSearchResultRowID) {
        let kind = Kind.music[page.table.tag]
        let request = results.query
        switch id {
        case .song(let key):
            let songCell = cell as! MusicSearchSongCell
            let song = songRows[key]!.song
            configure(songCell, song: song)
            songCell.setPageLongPressMenu { [weak self, weak songCell] _ in
                self?.songMenu(song, sourceView: songCell?.moreButton)
            }
        case .playlists(let key):
            (cell as! MusicSearchPlaylistCell).configure(page.playlistRows[key]!, columns: page.columns,
                displayVisible: isPageVisible && selected == kind, theme: theme, images: artworkImages,
                isPlaying: { [weak self] collection in
                    guard let self else { return false }
                    return MusicPlaybackMatch.matchesCollection(collection, queue: self.queue) && MusicPlaybackMatch.isActivelyPlaying(self.playback.phase)
                },
                loadingID: loadingPlaylistID, onPlay: { [weak self] in self?.playCollection($0) }) { [weak self] in
                guard let self, self.results.isCurrentQuery(request) else { return }
                self.router?.showPublicCollection($0)
            }
        case .heading(let section):
            (cell as! MusicSearchSectionHeaderCell).configure(title: section == 0 ? "单曲" : "歌单",
                showsPlay: section == 0 && !results.songs.isEmpty,
                isPlaying: section == 0 && MusicPlaybackMatch.matchesSearchBatch(query: results.query, queue: queue) && MusicPlaybackMatch.isActivelyPlaying(playback.phase), theme: theme, add: { [weak self] sourceView in
                    guard let self, !self.results.songs.isEmpty else { return }
                    let task = self.perform {
                        let request = self.results.query
                        let songs = try await self.results.batchSongs()
                        guard self.results.isCurrentQuery(request), self.isPageVisible else { return }
                        try await self.queue.append(songs)
                    }
                    if task != nil {
                        self.router?.animateAddToQueue(from: sourceView)
                    }
                }) { [weak self] in self?.playAll() }
        case .status(let section): (cell as! MusicSearchStatusCell).setFooter(statusView(kind: kind, section: section))
        }
    }
    private func configure(_ cell: MusicSearchSongCell, song: MusicSearchSong) {
        let request = results.query
        let active = queue.current?.songID == song.track.songID
        cell.configure(song: song, active: active,
            favorite: library.isFavorite(song.track), enabled: true, theme: theme,
            playing: isPageRendered && active && MusicPlaybackMatch.isActivelyPlaying(playback.phase),
            onPlay: { [weak self] in
                guard let self, self.results.isCurrentQuery(request) else { return }
                if self.queue.current?.songID == song.track.songID { self.perform { try await self.playback.togglePlayback() } }
                else { self.playSingle(song) }
            }, onFavorite: { [weak self] in
                guard let self, self.results.isCurrentQuery(request) else { return }
                self.toggleFavorite(song)
            }, onAppend: { [weak self] sourceView in
                guard let self, self.results.isCurrentQuery(request) else { return }
                self.append(song, sourceView: sourceView)
            }, menu: songMenu(song, sourceView: cell.moreButton))
    }
    func updateVisibleSongs() {
        for page in pages.values {
            for path in page.table.indexPathsForVisibleRows ?? [] {
                guard case .song(let key)? = page.dataSource.itemIdentifier(for: path), let row = songRows[key],
                      let cell = page.table.cellForRow(at: path) as? MusicSearchSongCell else { continue }
                configure(cell, song: row.song)
            }
        }
    }
    func updateVisiblePlayback() {
        for (_, page) in pages {
            for path in page.table.indexPathsForVisibleRows ?? [] {
                guard let cell = page.table.cellForRow(at: path) else { continue }
                if case .song(let key)? = page.dataSource.itemIdentifier(for: path), let row = songRows[key], let songCell = cell as? MusicSearchSongCell {
                    let active = queue.current?.songID == row.song.track.songID
                    songCell.setPlayback(active: active, playing: isPageRendered && active && MusicPlaybackMatch.isActivelyPlaying(playback.phase), theme: theme)
                } else if case .heading(0)? = page.dataSource.itemIdentifier(for: path), let header = cell as? MusicSearchSectionHeaderCell {
                    header.setPlaying(MusicPlaybackMatch.matchesSearchBatch(query: results.query, queue: queue) && MusicPlaybackMatch.isActivelyPlaying(playback.phase))
                } else if let playlists = cell as? MusicSearchPlaylistCell {
                    playlists.updatePlayback(isPlaying: { [weak self] collection in
                        guard let self else { return false }; return MusicPlaybackMatch.matchesCollection(collection, queue: self.queue) && MusicPlaybackMatch.isActivelyPlaying(self.playback.phase)
                    }, loadingID: loadingPlaylistID)
                }
            }
        }
    }
    @discardableResult
    func perform(_ operation: @escaping @MainActor () async throws -> Void) -> Task<Void, Never>? {
        guard isPageVisible, !playback.isClosed else { return nil }
        guard actionTask == nil else { return nil }
        let request = results.query
        let access = accounts.snapshots
        results.holdPagination()
        let work = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled { self.actionTask = nil }
                self.updateVisibleSongs()
            }
            do {
                guard self.results.isCurrentQuery(request), self.accounts.snapshots == access else { throw MusicServiceError.staleAccess }
                try await operation()
            } catch {
                let failure = MusicServiceError.sanitized(error)
                if !failure.isCancellationError, self.isPageVisible, self.results.isCurrentQuery(request) { self.enqueueError(failure.localizedDescription) }
            }
        }
        actionTask = work
        updateVisibleSongs()
        return work
    }
    func playAll() {
        perform {
            if MusicPlaybackMatch.matchesSearchBatch(query: self.results.query, queue: self.queue) { try await self.playback.togglePlayback(); return }
            let songs = try await self.results.batchSongs()
            try await self.queue.playSearchBatch(songs, query: self.results.query, index: 0)
        }
    }
    func playCollection(_ collection: MusicPublicBrowseCollection) {
        if MusicPlaybackMatch.matchesCollection(collection, queue: queue) {
            perform { try await self.playback.togglePlayback() }; return
        }
        guard loadingPlaylistID == nil, isPageVisible, !playback.isClosed else { return }
        loadingPlaylistID = collection.id
        updateVisiblePlayback()
        let request = results.query
        let task = perform {
            defer {
                self.loadingPlaylistID = nil
                self.updateVisiblePlayback()
            }
            let tracks = try await self.catalog.collectionTracks(collection)
            guard self.isPageVisible, self.results.isCurrentQuery(request), !Task.isCancelled else { throw MusicServiceError.cancelled }
            try await self.queue.playRemoteSongs(tracks, title: collection.title,
                reference: .init(platform: collection.platform, remoteID: collection.nativeID), index: 0,
                sourceType: collection.kind == .album ? "album" : "playlist")
        }
        if task == nil {
            loadingPlaylistID = nil
            updateVisiblePlayback()
        }
    }
    func playSingle(_ song: MusicSearchSong) {
        perform {
            let track = try await self.results.refreshTrack(song)
            try await self.queue.playSearchBatch([track], query: self.results.query, index: 0)
        }
    }
    func toggleFavorite(_ song: MusicSearchSong) {
        perform {
            let track = try await self.results.refreshTrack(song)
            try await self.library.toggleFavorite(track)
        }
    }
    func append(_ song: MusicSearchSong, sourceView: UIView? = nil) {
        let task = perform {
            let track = try await self.results.refreshTrack(song)
            try await self.queue.append([track])
        }
        if task != nil, let sourceView {
            router?.animateAddToQueue(from: sourceView)
        }
    }
    private func songMenu(_ song: MusicSearchSong, sourceView: UIView? = nil) -> PageMenu {
        let request = results.query
        var items: [PageMenuItem] = [
            PageMenuItem(title: library.isFavorite(song.track) ? "取消收藏" : "收藏") { [weak self] in
                guard let self, self.results.isCurrentQuery(request) else { return }; self.toggleFavorite(song)
            }
        ]
        if let wyID = song.track.neteaseSongID { items.append(PageMenuItem(title: "相似歌曲") { [weak self] in
            guard let self, self.results.isCurrentQuery(request) else { return }
            self.perform { let track = try await self.results.refreshTrack(song); let id = track.neteaseSongID ?? wyID; try await self.queue.startSimilarMode(.songRoaming(sourceIDs: [id], sourceName: track.title)) }
        }) }
        if let album = song.track.neteaseAlbumCollection { items.append(PageMenuItem(title: "专辑") { [weak self] in self?.router?.showPublicCollection(album) }) }
        items += [
            PageMenuItem(title: "下一首播放") { [weak self, weak sourceView] in
                guard let self, self.results.isCurrentQuery(request) else { return }
                let task = self.perform {
                    let track = try await self.results.refreshTrack(song)
                    try await self.queue.insertNext([track])
                }
                if task != nil, let sourceView {
                    self.router?.animateAddToQueue(from: sourceView)
                }
            },
            PageMenuItem(title: "添加到播放队列") { [weak self, weak sourceView] in
                guard let self, self.results.isCurrentQuery(request) else { return }
                self.append(song, sourceView: sourceView)
            },
            PageMenuItem(title: "音源") { [weak self] in
                guard let self, self.results.isCurrentQuery(request) else { return }
                self.showSources(song)
            }
        ]
        let collections = library.collections.filter { $0.canEdit && $0.kind == "playlist" }.map { collection in
            PageMenuItem(title: collection.title) { [weak self] in
                guard let self, self.results.isCurrentQuery(request) else { return }
                self.perform {
                    let track = try await self.results.refreshTrack(song)
                    try await self.library.add(track, to: collection)
                }
            }
        }
        if !collections.isEmpty { items.append(PageMenuItem(title: "添加到歌单", submenu: PageMenu(title: "添加到歌单", items: collections))) }
        return PageMenu(items: items)
    }
    func showSources(_ song: MusicSearchSong) {
        guard results.songs.contains(where: { $0.id == song.id }), canPresentPageAlert else { return }
        let request = results.query
        results.holdPagination()
        presentPageModal(MusicSourcesViewController(resolver: resolver, exclusions: exclusions, sourceSession: sourceSession,
            queue: queue, accounts: accounts, tracks: song.variants, appearance: appearance, themeProvider: themeProvider,
            originIsCurrent: { [weak results] in results?.isCurrentQuery(request) == true }))
    }

    public func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        let kind = Kind.music[tableView.tag]
        switch pages[kind]?.dataSource.itemIdentifier(for: indexPath) {
        case .song: return Self.songRowHeight
        case .heading: return 44
        case .status(let section):
            if kind == .all, section == 0 {
                return pages[kind]?.projection[.status(section)]?.footer?.reservedHeight ?? UITableView.automaticDimension
            }
            if section == 1, kind == .all, results.playlistsLoading { return 176 }
            return UITableView.automaticDimension
        case .playlists:
            let columns = playlistColumns(tableView)
            return columns == 1 ? 80 : (tableView.bounds.width - 32 - CGFloat(columns - 1) * 12) / CGFloat(columns) + 60
        case nil: return 0
        }
    }
    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard case .song(let key)? = pages[Kind.music[tableView.tag]]?.dataSource.itemIdentifier(for: indexPath),
              let song = songRows[key]?.song else { return }
        if queue.current?.songID == song.track.songID { perform { try await self.playback.togglePlayback() } }
        else { playSingle(song) }
    }
    public func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard case .song(let key)? = pages[Kind.music[tableView.tag]]?.dataSource.itemIdentifier(for: indexPath),
              let song = songRows[key]?.song else { return nil }
        let request = results.query
        let action = UIContextualAction(style: .normal, title: library.isFavorite(song.track) ? "取消收藏" : "收藏") { [weak self] _, _, finish in
            guard let self, self.results.isCurrentQuery(request) else { finish(false); return }
            self.toggleFavorite(song)
            finish(true)
        }
        action.backgroundColor = UIColor(theme.accent)
        return UISwipeActionsConfiguration(actions: [action])
    }
    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard let kind = pages.first(where: { $0.value.table === scrollView })?.key,
              isPageVisible, selected == kind, kind != .all,
              scrollView.isDragging || scrollView.isDecelerating, scrollView.contentOffset.y > 0 else { return }
        if paginationDragStarted {
            paginationDragStarted = false
            results.resumePagination()
        }
        guard scrollView.contentSize.height > 0,
              scrollView.contentSize.height - scrollView.contentOffset.y - scrollView.bounds.height < 260 else { return }
        if kind == .songs { results.more(.songs, automatic: true) }
        if kind == .playlists { results.more(.playlists, automatic: true) }
    }
    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard scrollView === pages[selected]?.table else { return }
        for cell in pages[selected]?.table.visibleCells.compactMap({ $0 as? MusicSearchPlaylistCell }) ?? [] {
            cell.resetPressFeedback()
        }
        paginationDragStarted = true
    }
    public func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        let kind = Kind.music[tableView.tag]
        (cell as? MusicSearchPlaylistCell)?.setDisplayVisible(isPageVisible && selected == kind)
        guard isPageVisible, selected == kind, kind != .all,
              tableView.isDragging || tableView.isDecelerating, tableView.contentOffset.y > 0 else { return }
        let rowCount = tableView.numberOfRows(inSection: indexPath.section)
        if rowCount > 0, indexPath.row >= max(0, rowCount - 3),
           (kind == .songs ? results.moreSongs : results.morePlaylists) {
            results.more(kind == .songs ? .songs : .playlists, automatic: true)
        }
    }
    public func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        (cell as? MusicSearchPlaylistCell)?.setDisplayVisible(false)
        (cell as? MusicSearchPlaylistCell)?.resetPressFeedback()
    }
    private func playlistColumns(_ table: UITableView) -> Int {
        guard Kind.music[table.tag] == .playlists, appearance.preferences.playlistView == .grid else { return 1 }
        let width = table.bounds.width > 0 ? table.bounds.width : (pager.view.bounds.width > 0 ? pager.view.bounds.width : view.bounds.width)
        return width - 32 >= 327 ? 3 : 2
    }
    private func setPlaylistVisibility(_ visible: Bool) {
        for (kind, page) in pages {
            let active = visible && selected == kind
            for cell in page.table.visibleCells.compactMap({ $0 as? MusicSearchPlaylistCell }) {
                cell.setDisplayVisible(active)
                if !visible { cell.resetPressFeedback() }
            }
            for (key, entry) in footerSpinnerViews where key.kind == kind {
                let loading = key.section == 0
                    ? (key.kind == .all ? isOverviewSongsPending() : results.songsLoading)
                    : results.playlistsLoading
                if active, loading { entry.spinner.startAnimating() } else { entry.spinner.stopAnimating() }
            }
            if let spinner = emptyStateSpinners[kind] {
                if active, isEmptyLoading(kind) { spinner.startAnimating() } else { spinner.stopAnimating() }
            }
        }
    }
    func showSearchFailure(section requested: Int? = nil, force: Bool = false) {
        if results.songFailures.isEmpty { clearErrorSource("search.0") }
        if results.playlistFailures.isEmpty { clearErrorSource("search.1") }
        let sections = requested.map { [$0] } ?? (selected == .songs ? [0] : selected == .playlists ? [1] : [0, 1])
        guard !selected.isAdditional else { return }
        for section in sections {
            let sourceKey = "search.\(section)"
            let failures = section == 0 ? results.songFailures : results.playlistFailures
            guard !failures.isEmpty else { continue }
            let hasItems = section == 0 ? !results.songs.isEmpty : !results.playlists.isEmpty
            let isLoading = section == 0 ? results.songsLoading : results.playlistsLoading
            if (hasItems || isLoading) && !force {
                clearErrorSource(sourceKey)
                continue
            }
            let message = failures.map { $0.error.message(operation: section == 0 ? "单曲搜索" : "歌单搜索",
                platform: $0.platform.title, diagnosticID: $0.diagnosticID) }.joined(separator: "；")
            let request = results.query
            if force { clearErrorSource(sourceKey) }
            let token = failures.map { "\($0.platform.rawValue)|\($0.error.rawValue)" }.joined(separator: ",")
            syncErrorSource(sourceKey, message: message, token: "\(request)|\(section)|\(token)")
            return
        }
    }
    private func statusView(kind: Kind, section: Int) -> UIView? {
        guard let state = footerState(kind: kind, section: section) else { return nil }
        if state.showsSkeleton, state.message == nil, state.label == nil {
            return footerSpinnerFooter(kind: kind, section: section)
        }
        let footer = UIStackView()
        footer.axis = .vertical
        footer.spacing = 8
        footer.isLayoutMarginsRelativeArrangement = true
        footer.layoutMargins = UIEdgeInsets(top: 8, left: 16, bottom: 16, right: 16)
        if let message = state.message {
            let text = UILabel()
            text.text = message
            text.numberOfLines = 0
            text.textColor = UIColor(theme.muted)
            text.font = .systemFont(ofSize: 13)
            text.textAlignment = .center
            footer.addArrangedSubview(text)
        }
        if let label = state.label, let action = state.action {
            let button = UIButton(type: .system)
            button.setTitle(label, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 14)
            button.tintColor = UIColor(theme.ink)
            button.heightAnchor.constraint(equalToConstant: 40).isActive = true
            button.accessibilityIdentifier = "music.search.results.action.\(Kind.music.firstIndex(of: kind)!).\(section)"
            button.addAction(UIAction { [weak self] _ in
                guard let self, self.isPageVisible, self.results.isCurrentQuery(state.query) else { return }
                let type: MusicSearchSection = section == 0 ? .songs : .playlists
                switch action {
                case .cancel: self.results.cancel(type)
                self.render()
                case .more: self.results.more(type)
                case .category: self.select(section == 0 ? .songs : .playlists, animated: true)
                }
            }, for: .touchUpInside)
            footer.addArrangedSubview(button)
        }
        return footer
    }

    private func footerSpinnerFooter(kind: Kind, section: Int) -> UIView {
        let key = FooterKey(kind: kind, section: section)
        if let existing = footerSpinnerViews[key] {
            if isPageVisible, selected == kind { existing.spinner.startAnimating() } else { existing.spinner.stopAnimating() }
            return existing.footer
        }
        let footer = UIView()
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.hidesWhenStopped = true
        spinner.color = UIColor(theme.muted)
        footer.addSubview(spinner)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        var constraints = [
            spinner.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
        ]
        if !(kind == .all && section == 0) {
            constraints.append(footer.heightAnchor.constraint(equalToConstant: kind == .all ? 176 : 32))
        }
        NSLayoutConstraint.activate(constraints)
        if isPageVisible, selected == kind { spinner.startAnimating() }
        footerSpinnerViews[key] = (footer, spinner)
        return footer
    }

    private func isOverviewSongsPending() -> Bool {
        !results.songPlatformsEmpty && (
            results.songsLoading || (!results.songsLoaded && results.songs.isEmpty && results.songFailures.isEmpty)
        )
    }

    private func overviewSongsStatusHeight() -> CGFloat {
        let remainingSlots = max(0, Self.overviewSongSlots - min(Self.overviewSongSlots, results.songs.count))
        return CGFloat(remainingSlots) * Self.songRowHeight + Self.overviewSongFooterHeight
    }

    func footerState(kind: Kind, section: Int) -> MusicSearchFooterState? {
        guard section == 0 ? kind != .playlists : kind != .songs else { return nil }
        if kind == .all, section == 0 {
            if results.songPlatformsEmpty {
                return .init(message: "尚未启用搜索平台", label: nil, action: nil, showsSkeleton: false, query: results.query, reservedHeight: nil)
            }
            if isOverviewSongsPending() {
                if results.songs.count > Self.overviewSongSlots {
                    return .init(message: nil, label: "查看更多", action: .category, showsSkeleton: false, query: results.query, reservedHeight: Self.overviewSongFooterHeight)
                }
                return .init(message: nil, label: nil, action: nil, showsSkeleton: true, query: results.query, reservedHeight: overviewSongsStatusHeight())
            }
            if results.songs.count > Self.overviewSongSlots || (results.moreSongs && !results.songs.isEmpty) {
                return .init(message: nil, label: "查看更多", action: .category, showsSkeleton: false, query: results.query, reservedHeight: Self.overviewSongFooterHeight)
            }
            if !results.songs.isEmpty {
                return nil
            }
            let message = results.songFailures.first?.error.localizedDescription ?? "未找到歌曲"
            return .init(message: message, label: nil, action: nil, showsSkeleton: false, query: results.query, reservedHeight: nil)
        }
        let loading = section == 0 ? results.songsLoading : results.playlistsLoading
        let noPlatforms = section == 0 ? results.songPlatformsEmpty : results.playlistPlatformsEmpty
        let loaded = section == 0 ? results.songsLoaded : results.playlistsLoaded
        let empty = section == 0 ? results.songs.isEmpty : results.playlists.isEmpty
        var showsLoading = false
        var message: String?
        var label: String?
        var action: MusicSearchFooterState.Action?
        if noPlatforms { message = "尚未启用搜索平台" }
        else if kind == .all, (section == 0 ? results.songs.count : results.playlists.count) > 5 {
            label = "查看更多"
            action = .category
        } else if loading {
            showsLoading = true
        } else if loaded && empty { message = section == 0 ? "未找到歌曲" : "未找到歌单" }
        guard message != nil || label != nil || showsLoading else { return nil }
        return .init(message: message, label: label, action: action, showsSkeleton: showsLoading, query: results.query, reservedHeight: nil)
    }
}
#endif
