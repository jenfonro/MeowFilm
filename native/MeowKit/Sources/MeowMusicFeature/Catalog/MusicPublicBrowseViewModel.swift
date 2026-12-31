#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import MeowUI
import Foundation
import Combine
import MeowDebug

/// Page content and request lifetime; playback, accounts and storage have separate owners.
@MainActor
public final class MusicPublicBrowseViewModel: ObservableObject {
    @Published public private(set) var sections: [MusicPublicBrowseSection] = []
    @Published public private(set) var filters: [MusicPublicBrowseFilter] = []
    @Published public private(set) var collection: MusicPublicBrowseCollection?
    @Published public private(set) var total: Int?
    @Published public private(set) var selectedFilter = ""
    @Published public private(set) var requiresExplicitNext = false
    @Published public private(set) var usesPageNavigation = false
    @Published public private(set) var pageNumber = 1
    @Published public private(set) var nextCursor: MusicBrowseCursor?
    @Published public private(set) var dailyStyle: MusicDailyStyleSelection?
    @Published public private(set) var request: MusicPublicBrowseRequest
    let previewReset = PassthroughSubject<Void, Never>()
    @Published public private(set) var isLoading = false
    @Published public private(set) var isActing = false
    @Published public private(set) var loaded = false
    @Published public private(set) var contentIsCurrent = false
    @Published public private(set) var error: MusicServiceError?
    @Published public private(set) var errorDiagnosticID: String?
    @Published public private(set) var sectionDiagnosticIDs: [String: String] = [:]
    @Published public private(set) var notice: String?
    @Published public private(set) var actionError: MusicServiceError?
    @Published public private(set) var actionDiagnosticID: String?
    @Published public private(set) var actionOperation = "歌单操作"
    public private(set) var trackOffset = 0
    let catalog: MusicCatalogService
    let songs: MusicSongService
    let accounts: MusicAccountAccessStore
    let preferences: MusicPreferencesService
    var closed = false
    var visible = false
    var displayVisible = false
    var homeNeedsRefresh = true
    var playlistNeedsRefresh = true
    var displayedHomeSource: MusicHomeSourceSelection?
    var contentDay: Date?
    var contentLoadedAt: Date?
    static let discoveryCacheTTL: TimeInterval = 3600
    var currentCursor: MusicBrowseCursor?
    var back: [MusicBrowseCursor?] = []
    var loadedPages: [MusicBrowseCursor?: Loaded] = [:]
    var cursorOffsets: [MusicBrowseCursor?: Int] = [nil: 0]
    var failedPage: (cursor: MusicBrowseCursor?, direction: Int)?
    var failedRequest: MusicPublicBrowseRequest?
    var homeTask: Task<Void, Never>?
    var task: Task<Loaded, Error>?
    var actionTask: Task<Void, Error>?
    private var songObserver: MusicSongProjectionObserver?
    enum ArtworkReadState {
        case loading, settled(URL?), failed(MusicServiceError)
    }
    var artworkReads: [MusicPublicBrowseItem.CoverReference: ArtworkReadState] = [:]
    var artworkDemand: Set<MusicPublicBrowseItem.CoverReference> = []
    var artworkTask: Task<Void, Never>?

    struct Loaded: Sendable {
        var page: MusicPublicBrowsePage
        var collection: MusicPublicBrowseCollection?
        var total: Int?
        var dailyStyle: MusicDailyStyleSelection?
        var consumed: Int?
        var homeSource: MusicHomeSourceSelection?
    }

    public init(catalog: MusicCatalogService, songs: MusicSongService,
                accounts: MusicAccountAccessStore, preferences: MusicPreferencesService,
                request: MusicPublicBrowseRequest) {
        self.catalog = catalog
        self.songs = songs
        self.accounts = accounts
        self.preferences = preferences
        self.request = request
    }

    public var tracks: [MusicSong] {
        sections.flatMap(\.items).compactMap {
            if case .track(let song) = $0.content { return song }
            return nil
        }
    }
    public var canPrevious: Bool { !isHome && !back.isEmpty && !isLoading }
    public var networkSaveCollection: MusicPublicBrowseCollection? {
        guard case .detail(let value) = request, value.kind == .playlist else { return nil }
        return collection ?? value
    }
    public var canSaveCollection: Bool { networkSaveCollection != nil }
    public var needsDateRefresh: Bool {
        guard request.dailyPlatform != nil, let contentDay else { return false }
        return !Calendar.current.isDate(contentDay, inSameDayAs: Date())
    }
    public var errorContext: String {
        (requestPlatform.map { $0.title + " · " } ?? "") + "音乐内容读取"
    }
    var requestPlatform: MusicPlatformID? {
        switch request {
        case .detail(let value): return value.platform
        case .accountRecommendation(let value, _, _), .discovery(.daily(let value)):
            return .init(accountPlatform: value)
        case .discovery(.channel(let channel, _)): return channel.platform
        case .homeAction: return .netease
        default: return nil
        }
    }
    var isHome: Bool { request == .discovery(.home) }
    var canLoadDisplayPreviews: Bool { !isHome || (!homeNeedsRefresh && !isLoading) }
    var actionPageID: MusicPublicBrowseRequest { request }

    public func appear() {
        guard !closed else { return }
        if !visible, case .detail(let value) = request, value.kind == .playlist {
            playlistNeedsRefresh = true
        }
        visible = true
        setDisplayVisible(true)
        refreshSongProjections()
    }
    public func disappear() {
        visible = false
        displayVisible = false
        songObserver?.close()
        songObserver = nil
    }
    public func close() {
        closed = true
        disappear()
        invalidate(clear: true)
    }
    public func setDisplayVisible(_ value: Bool) {
        displayVisible = value && !closed
        if displayVisible {
            publishArtwork()
            loadArtworkDemand()
        } else { artworkDemand = [] }
    }
    @discardableResult
    public func invalidateAccount(_ platform: MusicAccountPlatform) -> Bool {
        if artworkReads.keys.contains(where: { $0.platform.accountPlatform == platform }) {
            retireArtwork()
        }
        let dependency: MusicAccountPlatform?
        switch request {
        case .accountRecommendation(let value, _, _), .discovery(.daily(let value)): dependency = value
        case .discovery(.home), .discovery(.channels):
            let selectedPlatform = (displayedHomeSource ?? preferences.cachedHomeSourceSelection)?.selected ?? .netease
            dependency = MusicAccountPlatform(rawValue: selectedPlatform.rawValue)
        case .discovery(.channel(let channel, _)): dependency = MusicAccountPlatform(rawValue: channel.platform.rawValue)
        case .homeAction(.songCollection, _): dependency = nil
        case .homeAction: dependency = .netease
        default: dependency = nil
        }
        guard dependency == platform else { return false }
        invalidate(clear: true)
        return true
    }
    func invalidateCachedDiscovery() {
        retireArtwork()
        if isHome { homeNeedsRefresh = true }
        if loaded { contentLoadedAt = .distantPast }
    }
    func invalidate(clear: Bool) {
        retireArtwork()
        previewReset.send()
        task = nil
        homeTask = nil
        actionTask = nil
        isLoading = false
        isActing = false
        error = nil
        actionError = nil
        errorDiagnosticID = nil
        actionDiagnosticID = nil
        sectionDiagnosticIDs = [:]
        notice = nil
        failedPage = nil
        failedRequest = nil
        loadedPages = [:]
        currentCursor = nil
        nextCursor = nil
        back = []
        cursorOffsets = [nil: 0]
        pageNumber = 1
        trackOffset = 0
        requiresExplicitNext = false
        usesPageNavigation = false
        if clear {
            sections = []
            filters = []
            selectedFilter = ""
            collection = nil
            total = nil
            dailyStyle = nil
            loaded = false
            contentIsCurrent = false
            contentDay = nil
            contentLoadedAt = nil
            homeNeedsRefresh = true
            displayedHomeSource = nil
            songObserver?.observe([])
        }
    }

    public func selectFilter(_ id: String) async {
        DebugRuntime.log(.musicCatalog, sub: "browse", event: "filter.select", data: .object([
            "filterId": .string(id)
        ]))
        guard !closed, visible, !isActing, selectedFilter != id,
              filters.contains(where: { $0.id == id }), case .discovery(.channel(let channel, _)) = request else { return }
        request = .discovery(.channel(channel, tag: id))
        // Keep the directory and previous pixels while revoking all old actions.
        // Only the completed new response can make its content actionable.
        invalidate(clear: false)
        loadedPages = [:]
        contentIsCurrent = false
        selectedFilter = id
        nextCursor = nil; currentCursor = nil; back = []; cursorOffsets = [nil: 0]
        await load(cursor: nil, direction: 0, refresh: true)
    }

    public func selectSectionFilter(_ id: String, sectionID: String) async {
        guard !closed, visible, contentIsCurrent, !isLoading, !isActing,
              let section = sections.first(where: { $0.id == sectionID }),
              section.filters.contains(where: { $0.id == id }), section.selectedFilter != id,
              case .discovery(.channel(let channel, _)) = request else { return }
        let candidate = MusicPublicBrowseRequest.discovery(.channel(channel, tag: id))
        invalidate(clear: false)
        loadedPages = [:]
        await load(cursor: nil, direction: 0, refresh: true, requestOverride: candidate)
    }

    public func selectSectionTab(_ id: String, sectionID: String) async {
        guard !closed, visible, contentIsCurrent, !isLoading, !isActing,
              let index = sections.firstIndex(where: { $0.id == sectionID }),
              let tab = sections[index].tabs.first(where: { $0.id == id }),
              sections[index].selectedTab != id else { return }
        let old = sections[index]
        sections[index] = .init(id: old.id, title: old.title, items: tab.items, layout: old.layout,
            avatars: old.avatars, channel: old.channel, filters: old.filters,
            selectedFilter: old.selectedFilter, tabs: old.tabs, selectedTab: id)
        if var cached = loadedPages[currentCursor] {
            cached.page = .init(sections: sections, continuation: cached.page.continuation,
                filters: cached.page.filters, selectedFilter: cached.page.selectedFilter,
                notice: cached.page.notice, consumed: cached.page.consumed)
            loadedPages[currentCursor] = cached
        }
        sectionDiagnosticIDs[sectionID] = nil
        publishArtwork()
        refreshSongProjections()
    }

    public func selectDailyBranch(_ branch: MusicHomeAction.DailyBranch) async {
        guard !closed, visible, !isActing, request.dailyPlatform == .netease,
              request.dailyBranch != branch else { return }
        let title = branch == .style ? "风格推荐" : "每日推荐"
        request = .homeAction(.daily(branch: branch), title: title)
        sections = []
        dailyStyle = nil
        total = nil
        loaded = false
        await refresh()
    }


    var actionErrorID: String? { actionError == nil ? nil : actionDiagnosticID }

    func dismissActionError(id: String) {
        guard actionErrorID == id else { return }
        actionError = nil; actionDiagnosticID = nil
    }

    public func perform(operation: String = "歌单操作",
                        kind: MusicRequestTrace.Operation = .library,
                        _ body: @escaping @MainActor () async throws -> Void) async {
        guard !closed, visible, contentIsCurrent, isHome || !isLoading else { return }
        let own = request, account = accounts.snapshots
        let trace = MusicRequestTrace(kind, platform: requestPlatform)
        trace.record(.started)
        actionError = nil; actionDiagnosticID = nil; actionOperation = operation
        let newTask = Task { @MainActor in
            try await MusicRequestTrace.$current.withValue(trace) {
                try Task.checkCancellation()
                guard !self.closed, self.visible, self.request == own && self.accounts.snapshots == account else { throw MusicServiceError.staleAccess }
                try await body()
            }
        }
        do {
            try await newTask.value
            trace.record(.completed)
        } catch {
            trace.failed(error)
            if !closed, visible, request == own, accounts.snapshots == account, !Task.isCancelled {
                let safe = MusicServiceError.sanitized(error)
                if !safe.isCancellationError { actionError = safe; actionDiagnosticID = trace.logicalID }
            }
        }
    }
    /// UIKit reports actual visible cards. Retained pages/tabs share the same
    /// content snapshot, but configuring a cell alone never starts a read.
    func setVisibleArtworkItems(_ items: [MusicPublicBrowseItem]) {
        let current = sections.flatMap(\.items)
        artworkDemand = Set(items.compactMap { item in
            guard displayVisible, item.artwork == nil, let ref = item.coverRef,
                  current.contains(where: { $0.id == item.id && $0.coverRef == ref && $0.artwork == nil }) else { return nil }
            return ref
        })
        let unresolved = artworkDemand.filter { artworkReads[$0] == nil }
        if !unresolved.isEmpty {
            let known = (sections + loadedPages.values.flatMap { $0.page.sections }).flatMap {
                $0.items + $0.tabs.flatMap(\.items)
            }.compactMap { item -> MusicPublicBrowseCollection? in
                if case .collection(let value) = item.content { return value }; return nil
            } + loadedPages.values.compactMap(\.collection)
            for ref in unresolved {
                if let cover = known.first(where: {
                    $0.platform == ref.platform && $0.kind == ref.kind && $0.nativeID == ref.id && $0.artwork != nil
                })?.artwork { artworkReads[ref] = .settled(cover) }
            }
        }
        publishArtwork()
        loadArtworkDemand()
    }

    func loadArtworkDemand() {
        guard !closed, visible, displayVisible, contentIsCurrent, canLoadDisplayPreviews, !isLoading,
              artworkTask == nil else { return }
        let missing = artworkDemand.filter { artworkReads[$0] == nil }
            .sorted { ($0.platform.rawValue, $0.id) < ($1.platform.rawValue, $1.id) }
        guard let first = missing.first else { return }
        let batch = Array(missing.filter { $0.platform == first.platform }.prefix(30))
        let service = catalog, account = accounts.snapshots, own = request
        for ref in batch { artworkReads[ref] = .loading }
        artworkTask = Task { [weak self] in
            let result: Result<[MusicPublicBrowseCollection], Error>
            do { result = .success(try await service.publicPlaylistSummaries(platform: first.platform, ids: batch.map(\.id))) }
            catch { result = .failure(error) }
            guard let self else { return }
            defer { self.artworkTask = nil; self.loadArtworkDemand() }
            guard !Task.isCancelled, !self.closed, self.accounts.snapshots == account, self.request == own else { return }
            for ref in batch {
                switch result {
                case .success(let rows):
                    self.artworkReads[ref] = .settled(rows.first {
                        $0.platform == ref.platform && $0.kind == ref.kind && $0.nativeID == ref.id && $0.artwork != nil
                    }?.artwork)
                case .failure(let error): self.artworkReads[ref] = .failed(MusicServiceError.sanitized(error))
                }
            }
            self.publishArtwork()
        }
    }

    func publishArtwork() {
        guard displayVisible else { return }
        let covers = artworkReads.compactMapValues { state -> URL? in
            if case .settled(let url) = state { return url }; return nil
        }
        guard !covers.isEmpty else { return }
        let needsFill: (MusicPublicBrowseSection) -> Bool = { section in
            (section.items + section.tabs.flatMap(\.items)).contains {
                $0.artwork == nil && $0.coverRef.flatMap { covers[$0] } != nil
            }
        }
        if sections.contains(where: needsFill) { sections = sections.map { $0.fillingArtwork(covers) } }
        for key in Array(loadedPages.keys) {
            guard var value = loadedPages[key], value.page.sections.contains(where: needsFill) else { continue }
            value.page = .init(sections: value.page.sections.map { $0.fillingArtwork(covers) },
                continuation: value.page.continuation, filters: value.page.filters, selectedFilter: value.page.selectedFilter,
                notice: value.page.notice, consumed: value.page.consumed)
            loadedPages[key] = value
        }
    }

    func retireArtwork() {
        artworkDemand = []; artworkReads = [:]
    }


    public func observeHomeChanges() async {
        guard case .discovery = request else { return }
        let changes = await catalog.homeChanges()
        for await change in changes {
            guard !closed, !Task.isCancelled else { return }
            do {
                let source = try await preferences.homeSourceSelection()
                if change == .updated, isHome, displayedHomeSource == source {
                    // A home read publishes its own cache receipt. It is already current.
                    continue
                }
                invalidate(clear: true)
                if isHome { displayedHomeSource = source }
                if visible, displayVisible { await loadIfNeeded() }
            } catch { self.error = MusicServiceError.notification(error) }
        }
    }

    public func restoreHomeIfNeeded() async {
        guard isHome, !closed, visible, displayVisible, !loaded, !isLoading else { return }
        let own = request
        let access = accounts.snapshots
        do {
            let source = try await preferences.homeSourceSelection()
            guard let page = try await catalog.restoredHome(), page.continuation == nil,
                  !closed, visible, request == own, accounts.snapshots == access,
                  !loaded, !isLoading, !Task.isCancelled else { return }
            displayedHomeSource = source
            sections = page.sections
            notice = page.notice
            loaded = true
            contentIsCurrent = true
            refreshSongProjections()
        } catch { self.error = MusicServiceError.notification(error) }
    }

    public func refresh() async {
        if isHome, let homeTask { await homeTask.value; return }
        invalidate(clear: false)
        contentIsCurrent = false
        homeNeedsRefresh = false
        if case .detail(let value) = request {
            playlistNeedsRefresh = false
            let own = request
            do { try await catalog.refreshPublicCollection(value) }
            catch { self.error = MusicServiceError.notification(error); return }
            guard !closed, visible, request == own, !Task.isCancelled else { return }
        }
        await load(cursor: nil, direction: 0, refresh: true)
    }

    public func loadIfNeeded() async {
        guard !closed, visible, displayVisible, !isLoading else { return }
        if isHome {
            do {
                let source = try await preferences.homeSourceSelection()
                if let displayedHomeSource, displayedHomeSource != source { invalidate(clear: true) }
            } catch { self.error = MusicServiceError.notification(error); return }
        }
        let expired = contentLoadedAt.map { Date().timeIntervalSince($0) >= Self.discoveryCacheTTL } == true
        if needsDateRefresh || expired || isHome && homeNeedsRefresh || {
            if case .detail(let value) = request { return value.kind == .playlist && playlistNeedsRefresh }
            return false
        }() {
            await refresh()
        } else if !loaded, error == nil {
            await load(cursor: nil, direction: 0)
        }
    }

    public func refreshForDateIfNeeded() async {
        if visible, displayVisible, needsDateRefresh { await refresh() }
    }

    public func retry() async {
        guard !isActing else { return }
        if let failedPage {
            await load(cursor: failedPage.cursor, direction: failedPage.direction, requestOverride: failedRequest)
        } else { await refresh() }
    }
    public func next() async {
        guard !isHome, let nextCursor, !isLoading else { return }
        await load(cursor: nextCursor, direction: 1)
    }
    public func appendNext() async {
        guard !isHome, let nextCursor, !isLoading, sections.allSatisfy({ $0.error == nil }) else { return }
        await load(cursor: nextCursor, direction: usesPageNavigation ? 1 : 2)
    }
    public func previous() async {
        guard canPrevious else { return }
        await load(cursor: back[back.count - 1], direction: -1)
    }

    func load(cursor: MusicBrowseCursor?, direction: Int, refresh: Bool = false,
              requestOverride: MusicPublicBrowseRequest? = nil) async {
        guard isHome else {
            _ = await loadPage(cursor: cursor, direction: direction, refresh: refresh, requestOverride: requestOverride)
            return
        }
        if let homeTask { await homeTask.value; return }
        let own = request
        var work: Task<Void, Never>?
        work = Task {
            var cursor = cursor
            var direction = direction
            var refresh = refresh
            var access = accounts.snapshots
            while !closed, visible, displayVisible, !Task.isCancelled, homeTask == work,
                  request == own {
                if accounts.snapshots != access {
                    access = accounts.snapshots
                }
                let ok = await loadPage(cursor: cursor, direction: direction, refresh: refresh)
                if !ok {
                    if accounts.snapshots != access {
                        access = accounts.snapshots
                        continue
                    }
                    return
                }
                if accounts.snapshots != access {
                    access = accounts.snapshots
                    continue
                }
                guard error == nil, sections.allSatisfy({ $0.error == nil }), let nextCursor else { return }
                cursor = nextCursor
                direction = 2
                refresh = false
            }
        }
        homeTask = work
        defer { if homeTask == work { homeTask = nil } }
        await work?.value
    }

    private func loadPage(cursor: MusicBrowseCursor?, direction: Int, refresh: Bool,
                          requestOverride: MusicPublicBrowseRequest? = nil) async -> Bool {
        guard !closed, visible, displayVisible, !isLoading else { return false }
        let own = request
        let access = accounts.snapshots
        let requested = requestOverride ?? request
        let day = Calendar.current.startOfDay(for: Date())
        let trace = MusicRequestTrace(.browse, platform: requestPlatform)
        trace.record(.started)
        isLoading = true
        error = nil
        errorDiagnosticID = nil
        let work = Task {
            try await MusicRequestTrace.$current.withValue(trace) {
                let key = cursor
                if direction != 0, requestOverride == nil, let saved = loadedPages[key] { return saved }
                return try await read(requested, cursor: cursor, refresh: refresh)
            }
        }
        task = work
        defer {
            if task == work {
                task = nil
                isLoading = false
                publishArtwork()
                loadArtworkDemand()
            }
        }
        do {
            let value = try await work.value
            guard !closed, visible, task == work, request == own,
                  accounts.snapshots == access, !Task.isCancelled else { return false }
            if requested.dailyPlatform != nil, !Calendar.current.isDate(day, inSameDayAs: Date()) {
                throw MusicServiceError.staleResult
            }
            let key = cursor
            let offset = cursorOffsets[key] ?? 0
            let page = value.page
            if let next = page.continuation,
               next == cursor || back.contains(where: { $0 == next }) || direction > 0 && next == currentCursor {
                throw MusicServiceError.invalidResponse
            }
            sectionDiagnosticIDs = Dictionary(page.sections.compactMap { section in
                section.error.map { failure in
                    trace.record(.failed, failure: failure)
                    return (section.id, trace.logicalID)
                }
            }, uniquingKeysWith: { _, newest in newest })
            if direction == 0, page.sections.contains(where: { $0.error != nil }) {
                sections = page.sections.map { section in
                    guard let failure = section.error,
                          let old = sections.first(where: { $0.id == section.id && $0.layout == section.layout }) else { return section }
                    return .init(id: old.id, title: old.title, items: old.items, layout: old.layout,
                        avatars: old.avatars, channel: old.channel, filters: old.filters,
                        selectedFilter: old.selectedFilter, error: failure, tabs: old.tabs, selectedTab: old.selectedTab)
                }
                filters = page.filters
                selectedFilter = page.selectedFilter
                loaded = true
                failedPage = (cursor, direction)
                failedRequest = requestOverride
                return false
            }
            if direction == 2, let failure = page.sections.compactMap(\.error).first { throw failure }
            var merged = direction == 2 ? sections : []
            for section in page.sections {
                if let index = merged.firstIndex(where: { $0.id == section.id && $0.layout == section.layout }) {
                    var ids = Set(merged[index].items.map(\.id))
                    let items = merged[index].items + section.items.filter { ids.insert($0.id).inserted }
                    merged[index] = .init(id: section.id, title: section.title, items: items, layout: section.layout,
                        avatars: section.avatars, channel: section.channel, filters: section.filters,
                        selectedFilter: section.selectedFilter, tabs: section.tabs, selectedTab: section.selectedTab)
                } else { merged.append(section) }
            }
            if direction == 0, cursor == nil {
                back = []
                pageNumber = 1
                cursorOffsets = [nil: 0]
            } else if direction > 0 {
                back.append(currentCursor)
                pageNumber += 1
            } else if direction == -1 {
                back.removeLast()
                pageNumber -= 1
            }
            if direction != 2 { trackOffset = offset }
            if let next = page.continuation {
                cursorOffsets[next] = offset + (value.consumed ?? page.sections.flatMap(\.items).count)
            }
            if requestOverride != nil { loadedPages = [:] }
            loadedPages[key] = value
            request = requested
            currentCursor = cursor
            nextCursor = page.continuation
            sections = merged
            filters = page.filters
            selectedFilter = page.selectedFilter
            collection = value.collection
            total = value.total
            notice = page.notice
            dailyStyle = value.dailyStyle
            displayedHomeSource = value.homeSource ?? displayedHomeSource
            loaded = true
            contentIsCurrent = true
            if cursor == nil {
                contentLoadedAt = Date()
                if requested.dailyPlatform != nil { contentDay = day }
            }
            requiresExplicitNext = page.sections.allSatisfy { $0.items.isEmpty } && nextCursor != nil
            if direction == 1 { usesPageNavigation = true }
            failedPage = nil
            failedRequest = nil
            refreshSongProjections()
            trace.record(.completed)
            return true
        } catch {
            trace.failed(error)
            guard !closed, visible, task == work, request == own,
                  accounts.snapshots == access, !Task.isCancelled else { return false }
            let failure = MusicServiceError.sanitized(error)
            if !failure.isCancellationError {
                self.error = failure
                errorDiagnosticID = trace.logicalID
                failedPage = (cursor, direction)
                failedRequest = requestOverride
            }
            return false
        }
    }

    func refreshSongProjections() {
        guard !closed, visible else { return }
        if songObserver == nil {
            songObserver = MusicSongProjectionObserver(songs: songs, apply: { [weak self] values in
                self?.projectSongs(values)
            }, failed: { [weak self] error in
                self?.error = MusicServiceError.notification(error)
            })
        }
        let ids = (sections + loadedPages.values.flatMap { $0.page.sections })
            .reduce(into: Set<String>()) { $0.formUnion($1.songIDs) }
        songObserver?.observe(ids)
        guard !ids.isEmpty else { return }
        Task { [weak self] in
            guard let self, !self.closed, self.visible else { return }
            do {
                let values = try await self.songs.readSongs(ids)
                self.projectSongs(values)
            } catch { self.error = MusicServiceError.notification(error) }
        }
    }

    private func projectSongs(_ values: [String: MusicSong]) {
        guard !closed, visible else { return }
        if sections.contains(where: { !$0.songIDs.isDisjoint(with: values.keys) }) {
            let next = sections.map { $0.projected(values) }
            if !zip(sections, next).allSatisfy({ old, new in
                old.items == new.items && old.tabs.map(\.items) == new.tabs.map(\.items)
            }) { sections = next }
        }
        for key in Array(loadedPages.keys) {
            guard var value = loadedPages[key] else { continue }
            value.page = .init(sections: value.page.sections.map { $0.projected(values) },
                continuation: value.page.continuation, filters: value.page.filters,
                selectedFilter: value.page.selectedFilter, notice: value.page.notice,
                consumed: value.page.consumed)
            loadedPages[key] = value
        }
    }
}

private extension MusicPublicBrowseSection {
    func fillingArtwork(_ covers: [MusicPublicBrowseItem.CoverReference: URL]) -> Self {
        .init(id: id, title: title, items: items.map { $0.fillingArtwork(covers) }, layout: layout,
            avatars: avatars, channel: channel, filters: filters, selectedFilter: selectedFilter, error: error,
            tabs: tabs.map { .init(id: $0.id, title: $0.title, items: $0.items.map { $0.fillingArtwork(covers) }) }, selectedTab: selectedTab)
    }
}

private extension MusicPublicBrowseItem {
    func fillingArtwork(_ covers: [CoverReference: URL]) -> Self {
        guard artwork == nil, let ref = coverRef, let cover = covers[ref] else { return self }
        let next: MusicPublicBrowseContent
        if case .collection(let value) = content, value.platform == ref.platform,
           value.kind == ref.kind, value.nativeID == ref.id, value.artwork == nil {
            next = .collection(.init(platform: value.platform, nativeID: value.nativeID, kind: value.kind,
                title: value.title, creator: value.creator, artwork: cover, count: value.count, playCount: value.playCount))
        } else { next = content }
        return .init(id: id, title: title, subtitle: subtitle, artwork: cover, content: next,
            ranking: ranking, previewSongs: previewSongs,
            coverLabel: coverLabel, requiresAccount: requiresAccount, kind: kind, label: label,
            presentation: presentation, coverRef: coverRef, contextText: contextText, playCount: playCount)
    }
}
#endif
