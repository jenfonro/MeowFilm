import Foundation
import MeowMusicPlatform

public enum MusicHomeChange: Sendable, Equatable { case updated, invalidated }

public actor MusicCatalogService {
    public nonisolated let searchStore: MusicSearchStore
    private let songs: MusicSongService
    private let preferences: MusicPreferencesService
    private let matcher: MusicSongMatcher
    private let platformCatalog: MusicPlatformCatalog
    private let accountSessions: MusicAccountSessionService
    private let homeSnapshot: MusicHomeSnapshotStore
    private var home: (selection: MusicHomeSourceSelection, account: MusicAccountSnapshot, expires: Date, page: MusicPublicBrowsePage)?
    private struct BrowseRequest: Hashable {
        let destination: MusicPublicBrowseDestination
        let platform: MusicPlatformID
        let cursor: MusicBrowseCursor?
        let accountScope: String?
        let accountGeneration: Int
    }
    private var pending: [BrowseRequest: Task<MusicPublicBrowsePage, Error>] = [:]
    private var observers: [UUID: AsyncStream<MusicHomeChange>.Continuation] = [:]
    private var observationOrder: UInt64 = 0
    private var closed = false

    public init(songs: MusicSongService, preferences: MusicPreferencesService, matcher: MusicSongMatcher,
                platformCatalog: MusicPlatformCatalog, accountSessions: MusicAccountSessionService,
                homeSnapshot: MusicHomeSnapshotStore, searchStore: MusicSearchStore) {
        self.searchStore = searchStore
        self.songs = songs
        self.preferences = preferences
        self.matcher = matcher
        self.platformCatalog = platformCatalog
        self.accountSessions = accountSessions
        self.homeSnapshot = homeSnapshot
    }

    public func restoredHome() async throws -> MusicPublicBrowsePage? {
        let selection = try preferences.homeSourceSelectionSync()
        guard let saved = try await homeSnapshot.read(), saved.source == selection.selected else { return nil }
        return try restore(saved.page)
    }
    private func restore(_ page: MusicPublicBrowsePage) throws -> MusicPublicBrowsePage {
        var ids = Set<String>()
        func collect(_ values: [MusicPublicBrowseItem]) {
            for value in values {
                if case .track(let reference) = value.content {
                    ids.insert(reference.songID)
                }
                for preview in value.previewSongs where !preview.songID.isEmpty {
                    ids.insert(preview.songID)
                }
            }
        }
        for section in page.sections {
            collect(section.items)
            for tab in section.tabs { collect(tab.items) }
        }
        let resolved = ids.isEmpty ? [:] : try songs.readSongsSync(ids)
        func items(_ values: [MusicPublicBrowseItem]) -> [MusicPublicBrowseItem] {
            values.map { value in
                let content: MusicPublicBrowseContent
                if case .track(let reference) = value.content {
                    content = resolved[reference.songID].map(MusicPublicBrowseContent.track) ?? .unavailable
                } else { content = value.content }
                let previews = value.previewSongs.map { preview in
                    guard !preview.songID.isEmpty else { return preview }
                    return resolved[preview.songID] ?? preview
                }
                return .init(id: value.id, title: value.title, subtitle: value.subtitle, artwork: value.artwork,
                    content: content, ranking: value.ranking, previewSongs: previews, coverLabel: value.coverLabel,
                    requiresAccount: value.requiresAccount, kind: value.kind, label: value.label,
                    presentation: value.presentation, coverRef: value.coverRef, contextText: value.contextText,
                    playCount: value.playCount)
            }
        }
        return .init(sections: page.sections.map { section in
            .init(id: section.id, title: section.title, items: items(section.items), layout: section.layout,
                avatars: section.avatars, channel: section.channel, filters: section.filters,
                selectedFilter: section.selectedFilter, error: section.error,
                tabs: section.tabs.map { .init(id: $0.id, title: $0.title, items: items($0.items)) },
                selectedTab: section.selectedTab)
        })
    }
    public func homeChanges() -> AsyncStream<MusicHomeChange> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            if closed { continuation.finish(); return }
            observers[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }
    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    public func clearCachedHome() async throws {
        try await homeSnapshot.clear()
        home = nil
        for continuation in observers.values { continuation.yield(.invalidated) }
    }
    public func clearCachedHome(platform: MusicAccountPlatform) async throws {
        try await homeSnapshot.clear(platform: platform)
        if home?.selection.selected.accountPlatform == platform { home = nil }
        for (key, task) in Array(pending) where key.platform.accountPlatform == platform {
            task.cancel(); pending.removeValue(forKey: key)
        }
        for continuation in observers.values { continuation.yield(.invalidated) }
    }

    public func homePage(cursor: MusicBrowseCursor? = nil, refresh: Bool = false) async throws -> MusicPublicBrowsePage {
        guard !closed else { throw MusicServiceError.closed }
        let selection = try preferences.homeSourceSelectionSync()
        guard let platform = selection.selected.accountPlatform else { throw MusicServiceError.unsupported }
        let account = try await accountSessions.acquireSession(platform: platform, authenticated: false)
        if !refresh, cursor == nil, let home, home.selection == selection, home.account == account, home.expires > Date() { return home.page }
        let page = try await browse(.home, platform: selection.selected, cursor: cursor, refresh: refresh)
        guard try preferences.homeSourceSelectionSync() == selection else { throw MusicServiceError.staleResult }
        try await accountSessions.check(account)
        if cursor == nil {
            home = (selection, account, Date().addingTimeInterval(3600), page)
            try await homeSnapshot.write(page, source: selection.selected)
            for observer in observers.values { observer.yield(.updated) }
        }
        return page
    }

    public func publicDiscovery(_ destination: MusicPublicBrowseDestination, cursor: MusicBrowseCursor? = nil) async throws -> MusicPublicBrowsePage {
        if destination == .home { return try await homePage(cursor: cursor) }
        if case .daily(let platform) = destination {
            let rows = try await recommendationTracks(platform: platform, kind: "daily")
            return .init(sections: [.init(id: "daily:" + platform.rawValue, title: "每日推荐", items: rows.map {
                .init(id: $0.songID, title: $0.title, subtitle: $0.artistText, artwork: $0.coverURL, content: .track($0))
            })])
        }
        let platform: MusicPlatformID
        if case .channel(let channel, _) = destination { platform = channel.platform }
        else { platform = try preferences.homeSourceSelectionSync().selected }
        return try await browse(destination, platform: platform, cursor: cursor)
    }

    private func browse(_ destination: MusicPublicBrowseDestination, platform: MusicPlatformID,
                        cursor: MusicBrowseCursor?, refresh: Bool = false) async throws -> MusicPublicBrowsePage {
        guard !closed else { throw MusicServiceError.closed }
        let account = platform.accountPlatform
        var accountScope: String?
        var accountGeneration = 0
        if let account {
            let snapshot = try await accountSessions.snapshot(platform: account)
            accountScope = snapshot.scope
            accountGeneration = snapshot.generation
        }
        let fingerprint = (accountScope, accountGeneration)
        let key = BrowseRequest(destination: destination, platform: platform, cursor: cursor,
            accountScope: fingerprint.0, accountGeneration: fingerprint.1)
        if !refresh, let task = pending[key] { return try await task.value }
        let catalog = platformCatalog
        let sessions = accountSessions
        let task = Task {
            if let account {
                let snapshot = try await sessions.acquireSession(platform: account, authenticated: false)
                return try await sessions.perform(account: snapshot) {
                    try await catalog.browse(destination, platform: platform, continuation: cursor, refresh: refresh)
                }
            }
            return try await catalog.browse(destination, platform: platform, continuation: cursor, refresh: refresh)
        }
        if !refresh { pending[key] = task }
        defer { if !refresh { pending.removeValue(forKey: key) } }
        let page = try await task.value
        return try adopt(page)
    }

    private func adopt(_ page: MusicPublicBrowsePage) throws -> MusicPublicBrowsePage {
        var collected: [MusicSong] = []
        func collect(_ rows: [MusicPublicBrowseItem]) {
            for row in rows {
                if case .track(let song) = row.content {
                    collected.append(song)
                }
                collected.append(contentsOf: row.previewSongs)
            }
        }
        for section in page.sections {
            collect(section.items)
            for tab in section.tabs { collect(tab.items) }
        }
        guard !collected.isEmpty else { return page }
        let policy = try preferences.metadataPreferencesSync()
        let adopted = try songs.adoptSongsSync(collected, authoritative: true, metadataPolicy: policy)
        var offset = 0
        func items(_ rows: [MusicPublicBrowseItem]) -> [MusicPublicBrowseItem] {
            rows.map { row in
                let content: MusicPublicBrowseContent
                if case .track = row.content {
                    content = .track(adopted[offset])
                    offset += 1
                } else { content = row.content }
                let previewCount = row.previewSongs.count
                let preview = previewCount > 0 ? Array(adopted[offset..<(offset + previewCount)]) : []
                offset += previewCount
                return .init(id: row.id, title: row.title, subtitle: row.subtitle, artwork: row.artwork, content: content,
                    ranking: row.ranking, previewSongs: preview, coverLabel: row.coverLabel, requiresAccount: row.requiresAccount,
                    kind: row.kind, label: row.label, presentation: row.presentation, coverRef: row.coverRef,
                    contextText: row.contextText, playCount: row.playCount)
            }
        }
        return .init(sections: page.sections.map { section in
            .init(id: section.id, title: section.title, items: items(section.items), layout: section.layout,
                avatars: section.avatars, channel: section.channel, filters: section.filters, selectedFilter: section.selectedFilter,
                error: section.error, tabs: section.tabs.map { .init(id: $0.id, title: $0.title, items: items($0.items)) },
                selectedTab: section.selectedTab)
        }, continuation: page.continuation, filters: page.filters, selectedFilter: page.selectedFilter,
            notice: page.notice, consumed: page.consumed)
    }

    public func publicDetail(_ collection: MusicPublicBrowseCollection, cursor: MusicBrowseCursor? = nil,
                             refresh: Bool = false) async throws -> MusicPublicBrowseDetail {
        let result = try await platformCatalog.detail(collection, continuation: cursor, refresh: refresh)
        var page = result.songs
        page.items = try songs.adoptSongsSync(page.items, authoritative: true, metadataPolicy: preferences.metadataPreferencesSync())
        return .init(collection: result.collection, songs: page, notice: result.notice, consumed: result.consumed)
    }
    public func publicPlaylistSummaries(platform: MusicPlatformID, ids: [String]) async throws -> [MusicPublicBrowseCollection] {
        try await platformCatalog.playlistSummaries(platform: platform, ids: ids)
    }
    public func collectionTracks(_ collection: MusicPublicBrowseCollection) async throws -> [MusicSong] {
        var result = try await platformCatalog.detail(collection, complete: true)
        var rows = result.songs.items
        var cursors = Set<MusicBrowseCursor>()
        while collection.kind == .album, let cursor = result.songs.continuation {
            guard cursors.insert(cursor).inserted else { throw MusicServiceError.upstreamInvalid }
            result = try await platformCatalog.detail(collection, continuation: cursor, complete: true)
            rows += result.songs.items
        }
        return try songs.adoptSongsSync(rows, authoritative: true, metadataPolicy: preferences.metadataPreferencesSync())
    }
    public func recommendationTracks(platform: MusicAccountPlatform, kind: String) async throws -> [MusicSong] {
        let account = try await accountSessions.acquireSession(platform: platform)
        let catalog = platformCatalog
        var result = try await accountSessions.perform(account: account) { try await catalog.recommendations(platform: platform, kind: kind) }
        var rows = result.items
        var pages = Set<Int>()
        while let next = result.nextPage {
            guard pages.insert(next).inserted else { throw MusicServiceError.upstreamInvalid }
            result = try await accountSessions.perform(account: account) { try await catalog.recommendations(platform: platform, kind: kind, page: next) }
            rows += result.items
        }
        return try songs.adoptSongsSync(rows, authoritative: true, metadataPolicy: preferences.metadataPreferencesSync())
    }
    public func actionTracks(_ action: MusicHomeAction) async throws -> [MusicSong] {
        try await actionPage(action).items
    }

    public func actionPage(_ action: MusicHomeAction) async throws -> MusicSongPage {
        if case .songCollection(let ids) = action {
            let rows = try await platformCatalog.songs(platform: .netease, ids: ids)
            return .init(items: try songs.adoptSongsSync(rows, authoritative: true,
                metadataPolicy: preferences.metadataPreferencesSync()))
        }
        let authenticated: Bool
        switch action {
        case .daily, .heartbeat, .heartbeatSong, .fm, .ruleFM: authenticated = true
        default: authenticated = false
        }
        let account = try await accountSessions.acquireSession(platform: .netease, authenticated: authenticated)
        let catalog = platformCatalog
        var result = try await accountSessions.perform(account: account) { try await catalog.fm(action) }
        result.items = try songs.adoptSongsSync(result.items, authoritative: true,
            metadataPolicy: preferences.metadataPreferencesSync())
        return result
    }

    public func dailyStyleCategories(platform: MusicAccountPlatform) async throws -> [MusicDailyStyleCategory] {
        let account = try await accountSessions.acquireSession(platform: platform)
        let catalog = platformCatalog
        return try await accountSessions.perform(account: account) { try await catalog.dailyStyle(platform: platform) }
    }
    public func saveDailyStyle(platform: MusicAccountPlatform, selection: MusicDailyStyleSelection) async throws -> MusicDailyStyleSave {
        let account = try await accountSessions.acquireSession(platform: platform)
        let catalog = platformCatalog
        return try await accountSessions.perform(account: account) { try await catalog.saveDailyStyle(selection, authorization: .init()) }
    }
    public func search(platform: MusicPlatformID, query: String, page: Int = 1, limit: Int = 30) async throws -> MusicSongPage {
        observationOrder += 1
        let observation = MusicSearchObservation(startedAt: Date().timeIntervalSince1970 * 1000,
            order: observationOrder, checkedAt: Date().timeIntervalSince1970 * 1000,
            platform: platform.rawValue, query: query, page: page, limit: limit, scope: .page, outcome: .incomplete)
        var result = try await platformCatalog.search(platform: platform, query: query, page: page, limit: limit)
        result.items = try await matcher.recordSearchPage(result, observation: observation)
        result.observation = observation
        return result
    }
    public func searchPublicPlaylists(platform: MusicPlatformID, query: String, page: Int, limit: Int) async throws -> MusicCollectionPage {
        try await platformCatalog.searchCollections(platform: platform, query: query, page: page, limit: limit)
    }
    public func searchDiscovery(components: Set<MusicSearchDiscoveryFailure.Component> = Set(MusicSearchDiscoveryFailure.Component.allCases)) async throws -> MusicSearchDiscoverySnapshot {
        try await platformCatalog.searchDiscovery(components: components)
    }
    public func hotPlayback(keywords: [String]) async throws -> [MusicSong] {
        let rows = try await platformCatalog.hotPlayback(keywords: keywords)
        return try songs.adoptSongsSync(rows, authoritative: true, metadataPolicy: preferences.metadataPreferencesSync())
    }
    public func search(platforms: [MusicPlatformID], query: String, page: Int = 1, limit: Int = 30) async throws -> [MusicPlatformID: MusicSongPage] {
        try await withThrowingTaskGroup(of: (MusicPlatformID, MusicSongPage).self) { group in
            for platform in platforms {
                group.addTask { (platform, try await self.search(platform: platform, query: query, page: page, limit: limit)) }
            }
            var results: [MusicPlatformID: MusicSongPage] = [:]
            for try await (platform, result) in group { results[platform] = result }
            return results
        }
    }
    public func platforms() -> [MusicPlatformID] { MusicPlatformID.allCases }
    public func close() async {
        closed = true
        for task in Array(pending.values) { _ = await task.result }
        for observer in observers.values { observer.finish() }
        observers.removeAll()
    }
}
