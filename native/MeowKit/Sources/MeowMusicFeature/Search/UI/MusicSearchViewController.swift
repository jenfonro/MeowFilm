// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import Combine
import MeowUI

@MainActor
public final class MusicSearchViewController: SearchPageViewController,
    UITableViewDelegate
{
    private enum RowID: Hashable, Sendable { case history, suggestions, charts }
    let catalog: MusicCatalogService
    let songs: MusicSongService
    let matcher: MusicSongMatcher
    let accounts: MusicAccountAccessStore
    let library: MusicLibraryController
    let queue: MusicQueueController
    let playback: MusicPlaybackController
    let resolver: MusicSourceResolver
    let exclusions: MusicExclusionService
    let sourceSession: MusicSourceSessionController
    let artworkImages: MusicArtworkImages
    let cache: MusicSearchResultsCache.Storage
    let preferences: MusicSearchPreferencesStore
    let appearance: MusicAppearancePreferencesStore
    weak var router: (any MusicUIRouting)?
    let history: SearchHistoryStore
    let additionalCategories: [SearchResultCategory]
    let primaryTarget: SearchTargetOption
    private let table = UITableView(frame: .zero, style: .plain)
    private let historyCell = MusicSearchHistoryCell(style: .default, reuseIdentifier: "history")
    private let suggestionsCell = MusicSearchSuggestionsCell(style: .default, reuseIdentifier: "suggestions")
    private let chartsCell = MusicSearchChartRailCell(style: .default, reuseIdentifier: "charts")
    private let loading = MeowUI.LoadingSkeletonView()
    let discoveryPage: MusicSearchDiscoveryModel?
    private var historyExpanded = false
    private var applyingSnapshot = false, needsRender = false
    private var isLayingOut = false
    private var renderedTheme: PageTheme?
    var renderedHistory: [String] = [], renderedSuggestions: [String] = []
    private var renderedExpanded = false
    var renderedCards: [MusicSearchChartCardViewData] = []
    private var projection = MeowUI.IndexedDiffableProjection<Int, RowID, RowID>()
    private var dataSource: UITableViewDiffableDataSource<Int, RowID>!

    var isMusicTarget: Bool {
        searchTargetID.isEmpty || searchTargetID == primaryTarget.id
    }

    public override func searchTargetDidChange(from previousTargetID: String) {
        guard isViewLoaded else { return }
        reconcileTarget()
    }

    public init(catalog: MusicCatalogService, songs: MusicSongService, matcher: MusicSongMatcher,
                accounts: MusicAccountAccessStore, library: MusicLibraryController, queue: MusicQueueController,
                playback: MusicPlaybackController, resolver: MusicSourceResolver, exclusions: MusicExclusionService,
                sourceSession: MusicSourceSessionController, artworkImages: MusicArtworkImages,
                preferences: MusicSearchPreferencesStore, history: SearchHistoryStore, cache: MusicSearchResultsCache.Storage,
                appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding,
                router: any MusicUIRouting, query: String = "",
                primaryTarget: SearchTargetOption = .init(id: "music", title: "音乐", placeholder: "搜索歌曲、歌手、歌单"),
                additionalCategories: [SearchResultCategory] = [], initialTargetID: String? = nil) {
        self.catalog = catalog
        self.songs = songs
        self.matcher = matcher
        self.accounts = accounts
        self.library = library
        self.queue = queue
        self.playback = playback
        self.resolver = resolver
        self.exclusions = exclusions
        self.sourceSession = sourceSession
        self.artworkImages = artworkImages
        self.cache = cache
        self.preferences = preferences
        self.history = history
        self.appearance = appearance
        self.router = router
        self.additionalCategories = additionalCategories
        self.primaryTarget = primaryTarget
        discoveryPage = MusicSearchDiscoveryModel(catalog: catalog, songs: songs, accounts: accounts)
        super.init(themeProvider: themeProvider, query: query, initialFocus: true)
        searchTargets = [primaryTarget] + additionalCategories.map(\.target)
        searchTargetID = initialTargetID ?? primaryTarget.id
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        if searchTargets.isEmpty { searchField.placeholder = primaryTarget.placeholder }
        onSubmit = { [weak self] in self?.submit($0) }
        table.backgroundColor = .clear
        table.delegate = self
        table.accessibilityIdentifier = "music.search.discovery"
        table.keyboardDismissMode = .onDrag
        table.separatorStyle = .none
        table.sectionHeaderTopPadding = 0
        table.contentInset.top = PageLayoutMetrics.contentGap
        table.estimatedRowHeight = 100
        loading.accessibilityLabel = "搜索内容加载中"
        table.backgroundView = loading
        dataSource = UITableViewDiffableDataSource(tableView: table) { [weak self] _, _, id in
            guard let self else { return nil }
            switch id {
            case .history: return self.historyCell
            case .suggestions: return self.suggestionsCell
            case .charts: return self.chartsCell
            }
        }
        view.addSubview(table)
        table.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.topAnchor.constraint(equalTo: contentTopAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        observeDistinct(history.$entries.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(queue.$queueState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderPlaybackState() }
        observeDistinct(playback.$phase.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderPlaybackState() }
        if let discoveryPage {
            observeDistinct(discoveryPage.$hot.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
            observeDistinct(discoveryPage.$charts.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
            observeDistinct(discoveryPage.$chartContent.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
                self?.render()
                self?.showDiscoveryError()
            }
            observeDistinct(discoveryPage.$hotCanPlay.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
            observeDistinct(discoveryPage.$loadedComponents.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
            observeDistinct(discoveryPage.$suggestionOffset.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
            observeDistinct(discoveryPage.$loadingComponents.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
            observeDistinct(discoveryPage.$componentFailures.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render(); self?.showDiscoveryError() }
        }
        observeDistinct(accounts.$snapshots.eraseToAnyPublisher()) { [weak self] _ in self?.discoveryPage?.reconcileAccess() }
        observeDistinct(history.$persistenceError.eraseToAnyPublisher(), whenVisible: true) { [weak self] message in
            self?.syncErrorSource("history", message: message)
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (page: MusicSearchViewController, _: UITraitCollection) in page.render()
        }
        render()
    }

    public override func pageDidBecomeActive() {
        reconcileAccess()
        render()
    }
    public override func pageDidBecomeVisible() {
        if isMusicTarget {
            discoveryPage?.appear()
        } else {
            discoveryPage?.disappear()
        }
        render()
        if isMusicTarget {
            measureMemberDemand()
            showDiscoveryError()
        }
    }
    public override func pageDidFinishAppearing() {
        if isMusicTarget {
            discoveryPage?.appear()
            measureMemberDemand()
        } else {
            discoveryPage?.disappear()
        }
    }
    public override func pageDidBecomeHidden() {
        discoveryPage?.disappear()
        loading.setDisplayVisible(false)
    }

    private func reconcileTarget() {
        if isMusicTarget {
            if isPageVisible {
                discoveryPage?.appear()
            }
            render()
            if isPageVisible {
                measureMemberDemand()
                showDiscoveryError()
            }
        } else {
            discoveryPage?.disappear()
            loading.setDisplayVisible(false)
            render()
        }
    }


    public override func pageDidBecomeInactive() {
        loading.setDisplayVisible(false)
        discoveryPage?.close()
    }

    public override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded, dataSource != nil else { return }
        render()
    }

    public func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        switch dataSource.itemIdentifier(for: indexPath) {
        case .history: return historyCell.height(for: tableView.bounds.width)
        case .suggestions: return suggestionsCell.height(for: tableView.bounds.width)
        case .charts: return chartsCell.height(for: tableView.bounds.width)
        case nil: return 0
        }
    }
    public override func viewDidLayoutSubviews() {
        isLayingOut = true
        defer { isLayingOut = false }
        super.viewDidLayoutSubviews()
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) { if !isLayingOut { measureMemberDemand() } }
    public func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        if !isLayingOut { measureMemberDemand() }
        if cell === chartsCell { chartsCell.onScrollChanged = { [weak self] in self?.measureMemberDemand() } }
    }


    func submit(_ keyword: String, animated: Bool = true) {
        let additional = additionalCategories.first { $0.target.id == searchTargetID }
        guard additional != nil || !playback.isClosed else { return }
        Task { await history.record(keyword) }
        query = keyword
        searchField.resignFirstResponder()
        navigationController?.pushViewController(MusicSearchResultsViewController(
            catalog: catalog, songs: songs, matcher: matcher, accounts: accounts, library: library,
            queue: queue, playback: playback, resolver: resolver, exclusions: exclusions,
            sourceSession: sourceSession, artworkImages: artworkImages, preferences: preferences, cache: cache,
            query: keyword, appearance: appearance, themeProvider: themeProvider, router: router, history: history,
            primaryTarget: primaryTarget, additionalCategories: additionalCategories,
            initialTargetID: additional?.target.id ?? primaryTarget.id
        ), animated: animated)
    }

    private func reconcileAccess() {
        if playback.isClosed { discoveryPage?.close() }
        else { discoveryPage?.reconcileAccess() }
        if discoveryPage?.failures.isEmpty != false {
            clearErrorSource("discovery")
        }
        render()
        if isPageVisible && isMusicTarget { measureMemberDemand() }
    }

    private func showDiscoveryError() {
        guard isMusicTarget, let discoveryPage else {
            clearErrorSource("discovery")
            return
        }
        let failures = discoveryPage.failures
        guard !failures.isEmpty else {
            clearErrorSource("discovery")
            return
        }
        let message = failures.map { failure -> String in
            let operation = failure.target == .hot ? "热搜榜读取" : "音乐榜单读取"
            return failure.error.message(operation: operation, platform: MusicPlatformID.netease.title)
        }.joined(separator: "；")
        syncErrorSource("discovery", message: message)
    }

    private func render() {
        guard dataSource != nil else { return }
        guard !applyingSnapshot else { needsRender = true; return }
        if history.entries.isEmpty { historyExpanded = false }
        let showsMusicDiscovery = isMusicTarget
        let historyIDs = history.entries.map(\.id)
        let themeChanged = renderedTheme != theme
        if themeChanged || historyIDs != renderedHistory || renderedExpanded != historyExpanded {
            historyCell.configure(entries: history.entries, expanded: historyExpanded, theme: theme,
            onKeyword: { [weak self] in self?.submit($0) },
            onToggle: { [weak self] in
                guard let self else { return }
                self.historyExpanded.toggle()
                self.render()
            }, onClear: { [weak self] in Task { await self?.history.clear() } })
            renderedHistory = historyIDs
            renderedExpanded = historyExpanded
        }
        let cards: [MusicSearchChartCardViewData]
        if showsMusicDiscovery {
            let suggestions = discoveryPage?.suggestions ?? []
            let suggestionIDs = suggestions.map { Data($0.utf8).base64EncodedString() }
            if themeChanged || suggestionIDs != renderedSuggestions {
                suggestionsCell.configure(keywords: suggestions, theme: theme,
                    onKeyword: { [weak self] in self?.submit($0) },
                    onRotate: { [weak self] in self?.discoveryPage?.rotateSuggestions() })
                renderedSuggestions = suggestionIDs
            }
            cards = chartCards()
            if themeChanged || cards != renderedCards {
                chartsCell.configure(cards: cards, theme: theme,
                onRow: { [weak self] chartID, rowID in
                    guard let self else { return }
                    if chartID == "search.hot" {
                        if let hot = self.discoveryPage?.hot.first(where: { $0.id == rowID }) { self.submit(hot.keyword) }
                    } else if self.queue.current?.songID == rowID {
                        self.togglePlayback()
                    } else { self.play(chartID: chartID, nativeID: rowID) }
                }, onPlay: { [weak self] chartID in
                    if chartID == "search.hot" { self?.playHot() }
                    else { self?.play(chartID: chartID, nativeID: nil) }
                })
                renderedCards = cards
            }
        } else {
            cards = []
        }
        renderedTheme = theme
        var rowIDs: [RowID] = []
        if !history.entries.isEmpty { rowIDs.append(.history) }
        if showsMusicDiscovery {
            if discoveryPage?.loadedComponents.contains(.hot) == true { rowIDs.append(.suggestions) }
            if !cards.isEmpty { rowIDs.append(.charts) }
        }
        let update = projection.update(section: 0, items: rowIDs, id: { $0 })
        let snapshot = update.snapshot
        loading.configure(
            loading: showsMusicDiscovery && snapshot.itemIdentifiers.isEmpty && discoveryPage?.loadingComponents.isEmpty == false,
            visible: isPageVisible && showsMusicDiscovery,
            theme: theme
        )
        let previous = dataSource.snapshot()
        if previous.sectionIdentifiers != snapshot.sectionIdentifiers ||
            previous.itemIdentifiers != snapshot.itemIdentifiers {
            applyingSnapshot = true
            dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
                guard let self else { return }
                self.applyingSnapshot = false
                if self.needsRender {
                    self.needsRender = false
                    self.render()
                } else { self.updateRowHeights(); self.measureMemberDemand() }
            }
        } else { updateRowHeights() }
    }

    private func chartCards() -> [MusicSearchChartCardViewData] {
        guard let discoveryPage else { return [] }
        var cards: [MusicSearchChartCardViewData] = []
        if discoveryPage.loadedComponents.contains(.hot) {
            cards.append(.init(id: "search.hot", title: "热搜榜",
                rows: discoveryPage.hot.map {
                    .init(id: $0.id, rank: $0.rank, title: $0.keyword, isCurrent: false)
                }, rowsAreMusic: false, showsPlayButton: discoveryPage.hotCanPlay, isPlaying: MusicPlaybackMatch.matchesHotSearch(queue: queue) && MusicPlaybackMatch.isActivelyPlaying(playback.phase), state: .loaded))
        }
        for chart in discoveryPage.charts {
            let state: MusicSearchChartCardViewData.State
            switch discoveryPage.chartContent[chart.id] ?? .idle {
            case .idle: state = .idle
            case .loading: state = .loading
            case .loaded: state = .loaded
            case .failed: state = .failed
            }
            cards.append(.init(id: chart.id, title: chart.title,
                rows: discoveryPage.members(of: chart.id).map {
                    .init(id: $0.songID, rank: $0.sourcePosition.map { $0 + 1 }, title: $0.title, isCurrent: queue.current?.songID == $0.songID)
                }, rowsAreMusic: true, showsPlayButton: true, isPlaying: MusicPlaybackMatch.matchesCollection(chart, queue: queue) && MusicPlaybackMatch.isActivelyPlaying(playback.phase), state: state))
        }
        return cards
    }

    private func updateRowHeights() {
        guard dataSource != nil, !applyingSnapshot else { return }
        table.performBatchUpdates(nil)
    }

    private func measureMemberDemand() {
        guard isMusicTarget, isPageActive, isPageVisible, view.window != nil, chartsCell.superview != nil,
              navigationController == nil || navigationController?.topViewController === self else { return }
        let viewport = table.convert(table.bounds.inset(by: table.adjustedContentInset), to: view)
            .intersection(view.safeAreaLayoutGuide.layoutFrame)
        let ids = chartsCell.visibleMusicChartIDs(in: view.convert(viewport, to: chartsCell))
        discoveryPage?.setVisibleCharts(ids)
    }

    private func play(chartID: String, nativeID: String?) {
        guard let chart = discoveryPage?.charts.first(where: { $0.id == chartID }) else { return }
        if nativeID == nil, MusicPlaybackMatch.matchesCollection(chart, queue: queue) {
            togglePlayback()
            return
        }
        playDiscovery(reference: .init(platform: chart.platform, remoteID: chart.nativeID), title: chart.title, sourceType: "playlist") { try await $0.preparePlayback(chartID: chartID, nativeID: nativeID) }
    }

    private func playHot() {
        if MusicPlaybackMatch.matchesHotSearch(queue: queue) {
            togglePlayback()
            return
        }
        playDiscovery(reference: .init(platform: .netease, remoteID: "search.hot"), title: "热搜榜", sourceType: "search-hot") { try await $0.prepareHotPlayback() }
    }

    private func playDiscovery(reference: MusicNetworkPlaylistReference, title: String, sourceType: String, _ prepare: @escaping @MainActor (MusicSearchDiscoveryModel) async throws -> MusicSearchDiscoveryModel.Playback) {
        guard let discoveryPage, !discoveryPage.isPreparingPlayback, isPageVisible else { return }
        runPageTask { [weak self] in
            do {
                let value = try await prepare(discoveryPage)
                guard let self, !Task.isCancelled, self.isPageVisible, !self.playback.isClosed else { return }
                try await self.queue.playRemoteSongs(value.tracks, title: title, reference: reference, index: value.index, sourceType: sourceType)
            } catch {
                let failure = MusicServiceError.sanitized(error)
                guard let self, !Task.isCancelled, self.isPageVisible, failure != .cancelled else { return }
                self.enqueueError(failure.localizedDescription)
            }
        }
    }

    private func renderPlaybackState() {
        guard isPageVisible, isMusicTarget, dataSource != nil else { return }
        let cards = chartCards()
        guard cards != renderedCards else { return }
        chartsCell.configure(cards: cards, theme: theme, onRow: { [weak self] chartID, rowID in
            guard let self else { return }
            if chartID == "search.hot" { if let hot = self.discoveryPage?.hot.first(where: { $0.id == rowID }) { self.submit(hot.keyword) } }
            else if self.queue.current?.songID == rowID { self.togglePlayback() }
            else { self.play(chartID: chartID, nativeID: rowID) }
        }, onPlay: { [weak self] chartID in
            if chartID == "search.hot" { self?.playHot() } else { self?.play(chartID: chartID, nativeID: nil) }
        })
        renderedCards = cards
    }

    private func togglePlayback() {
        guard isPageVisible else { return }
        runPageTask { [weak self] in
            guard let self else { return }
            do { try await self.playback.togglePlayback() }
            catch {
                let failure = MusicServiceError.sanitized(error)
                if failure != .cancelled { self.enqueueError(failure.localizedDescription) }
            }
        }
    }

    nonisolated deinit {
        MainActor.assumeIsolated {
            discoveryPage?.close()
        }
    }
}
#endif
