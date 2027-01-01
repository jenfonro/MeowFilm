// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import Combine
import Foundation
import MeowDebug
import MeowMusicNativeService
import MeowMusicPlatform
import MeowUI

public enum MusicSearchSection: Hashable, Sendable { case songs, playlists }

public struct MusicSearchPlatformFailure: Equatable, Sendable, Identifiable {
    public let platform: MusicPlatformID
    public let error: MusicServiceError
    public let diagnosticID: String?
    public var id: String { platform.rawValue }
}

/// Owns search rounds and cursors; account, song, library and queue facts have separate owners.
@MainActor
public final class MusicSearchResultsModel: ObservableObject {
    @Published public private(set) var query = ""
    @Published public private(set) var preferences = MusicSearchPreferences()
    @Published public private(set) var songs: [MusicSearchSong] = []
    @Published public private(set) var playlists: [MusicPublicBrowseCollection] = []
    @Published public private(set) var songsLoading = false
    @Published public private(set) var playlistsLoading = false
    @Published public private(set) var songsCancelled = false
    @Published public private(set) var playlistsCancelled = false
    @Published public private(set) var songsLoaded = false
    @Published public private(set) var playlistsLoaded = false
    @Published public private(set) var songFailures: [MusicSearchPlatformFailure] = []
    @Published public private(set) var playlistFailures: [MusicSearchPlatformFailure] = []
    @Published public private(set) var automaticPaginationHeld = false

    private struct PlatformPage {
        var songs: [MusicSearchStore.SongItem] = []
        var playlists: [MusicPublicBrowseCollection] = []
        var ranks: [String: Double] = [:]
        var pages: [MusicSongPage] = []
        var lastPage = 0
        var remainingPagesInRound = 0
        var next: Int? = 1
        var failure: MusicSearchPlatformFailure?
    }

    // A dispatched round keeps its own query's providers and display order even
    // after the page switches queries. Only the current round publishes to UIKit.
    @MainActor private final class SectionResults {
        let order: [MusicPlatformID]
        var providers: [MusicPlatformID: PlatformPage]
        var songs: [MusicSearchSong] = []
        var playlists: [MusicPublicBrowseCollection] = []
        var pendingWrite: Task<Void, Never>?

        init(order: [MusicPlatformID]) {
            self.order = order
            providers = Dictionary(uniqueKeysWithValues: order.map { ($0, PlatformPage()) })
        }

        func restore(_ pages: [MusicPlatformID: MusicSearchStore.Page], section: MusicSearchSection) {
            var positions: [String: Int] = [:]
            for platform in order {
                guard let page = pages[platform] else { continue }
                var state = PlatformPage(songs: page.songs, playlists: page.playlists,
                    lastPage: max(1, (page.next ?? 2) - 1), next: page.next)
                for (index, item) in page.songs.enumerated() {
                    state.ranks[item.key] = Double(index + 1)
                    let rank = page.fusedRanks[item.key]!
                    let id = item.track.songID
                    positions[id] = min(positions[id] ?? rank, rank)
                }
                for (index, item) in page.playlists.enumerated() {
                    state.ranks[item.id] = Double(index + 1)
                    positions[item.id] = page.fusedRanks[item.id]
                }
                providers[platform] = state
            }
            if section == .songs {
                // Adoption can merge recordings. Use the normal variant/platform
                // grouping, but take the first stored position of each adopted ID.
                songs = MusicSearchFusion.songs(songBatches, platformOrder: order)
                    .sorted { positions[$0.id]! < positions[$1.id]! }
            } else {
                playlists = order.flatMap { providers[$0]?.playlists ?? [] }
                    .sorted { positions[$0.id]! < positions[$1.id]! }
            }
        }

        private var songBatches: [MusicSearchFusion.SongBatch] {
            order.map { platform in
                let page = providers[platform]!
                return .init(platform: platform, items: page.songs.map { $0.track }, ranks: page.ranks)
            }
        }

        func merge(_ section: MusicSearchSection, first: Bool) {
            if section == .songs {
                songs = MusicSearchFusion.appendSongs(displayed: first ? [] : songs,
                    adding: songBatches, platformOrder: order)
            } else {
                let batches = order.map { platform in
                    let page = providers[platform]!
                    return MusicSearchFusion.PlaylistBatch(platform: platform, items: page.playlists, ranks: page.ranks)
                }
                playlists = MusicSearchFusion.appendPlaylists(displayed: first ? [] : playlists,
                    adding: batches, platformOrder: order)
            }
        }

        func fusedRanks(_ section: MusicSearchSection) -> [String: Int] {
            if section == .playlists {
                return Dictionary(uniqueKeysWithValues: playlists.enumerated().map { ($0.element.id, $0.offset) })
            }
            let positions = Dictionary(uniqueKeysWithValues: songs.enumerated().map { ($0.element.id, $0.offset) })
            var ranks: [String: Int] = [:]
            for page in providers.values {
                for item in page.songs { ranks[item.key] = positions[item.track.songID] }
            }
            return ranks
        }
    }

    private enum ReadMode { case initial, more, retry, resumeBackground }
    private let catalog: MusicCatalogService
    private let repository: MusicSongService
    private let matcher: MusicSongMatcher
    private let accounts: MusicAccountAccessStore
    private let cache: MusicSearchResultsCache.Storage
    private let activity: MusicSearchActivityTracker?
    private var pausedForBackgroundExpiration = false
    private var pendingBackgroundResumeSections: Set<MusicSearchSection> = []
    private var states: [MusicSearchSection: SectionResults] = [:]
    private var tasks: [MusicSearchSection: Task<Void, Never>] = [:]
    private var rounds: [MusicSearchSection: Int] = [:]
    private var accountSnapshot: [MusicAccountPlatform: MusicAccountSnapshot]
    private var visible = false
    private lazy var projection = MusicSongProjectionObserver(songs: repository, apply: { [weak self] in
        self?.project($0)
    }, failed: { error in
        DebugRuntime.logError(.search, sub: "music.results", event: "projection.failed", error: error)
    })

    init(catalog: MusicCatalogService, songs: MusicSongService, matcher: MusicSongMatcher,
         accounts: MusicAccountAccessStore, cache: MusicSearchResultsCache.Storage, activity: MusicSearchActivityTracker? = nil) {
        self.catalog = catalog
        repository = songs
        self.matcher = matcher
        self.accounts = accounts
        self.cache = cache
        self.activity = activity
        accountSnapshot = accounts.snapshots
        activity?.register(self)
    }

    public var isActivelyLoading: Bool { !pausedForBackgroundExpiration && visible && (songsLoading || playlistsLoading) }
    public var moreSongs: Bool { states[.songs]?.providers.values.contains { $0.next != nil } == true }
    public var morePlaylists: Bool { states[.playlists]?.providers.values.contains { $0.next != nil } == true }
    public var songPlatformsEmpty: Bool { preferences.songPlatforms.isEmpty }
    public var playlistPlatformsEmpty: Bool { preferences.effectivePlaylistPlatforms.isEmpty }
    public func isCurrentQuery(_ expected: String) -> Bool {
        !query.isEmpty && query == expected && accounts.snapshots == accountSnapshot
    }

    @discardableResult
    public func syncAccess(accountChanged: Bool = false) -> Bool {
        guard accountChanged || accountSnapshot != accounts.snapshots else { return false }
        clear()
        accountSnapshot = accounts.snapshots
        return true
    }

    public func appear() {
        visible = true
        activity?.changed()
        observeSongs()
        if !songsCancelled { load(.songs, mode: .initial) }
        if !playlistsCancelled { load(.playlists, mode: .initial) }
    }

    public func disappear() {
        visible = false
        pausedForBackgroundExpiration = false
        pendingBackgroundResumeSections.removeAll()
        holdPagination()
        activity?.changed()
    }

    public func holdPagination() { automaticPaginationHeld = true }
    public func resumePagination() { if visible { automaticPaginationHeld = false } }

    public func submit(_ keyword: String, preferences: MusicSearchPreferences) {
        let term = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isCurrentQuery(term) || self.preferences != preferences else { return }
        clear()
        query = term
        self.preferences = preferences
        accountSnapshot = accounts.snapshots
        states[.songs] = SectionResults(order: preferences.songPlatforms)
        states[.playlists] = SectionResults(order: preferences.effectivePlaylistPlatforms)
        if visible { appear() }
    }

    public func clear() {
        pausedForBackgroundExpiration = false
        pendingBackgroundResumeSections.removeAll()
        tasks = [:]
        states = [:]
        rounds = [:]
        query = ""
        songs = []
        playlists = []
        songFailures = []
        playlistFailures = []
        songsLoading = false
        playlistsLoading = false
        songsCancelled = false
        playlistsCancelled = false
        songsLoaded = false
        playlistsLoaded = false
        automaticPaginationHeld = false
        projection.close()
        activity?.changed()
    }

    public func cancel(_ section: MusicSearchSection, byUser: Bool = true) {
        pendingBackgroundResumeSections.remove(section)
        tasks[section] = nil
        if let active = states[section] {
            let retained = SectionResults(order: active.order)
            retained.providers = active.providers
            retained.songs = active.songs
            retained.playlists = active.playlists
            states[section] = retained
        }
        if let state = states[section] {
            for platform in state.order { state.providers[platform]?.remainingPagesInRound = 0 }
        }
        if section == .songs {
            songsLoading = false
            songsCancelled = byUser
        } else {
            playlistsLoading = false
            playlistsCancelled = byUser
        }
        activity?.changed()
    }

    public func more(_ section: MusicSearchSection, automatic: Bool = false) {
        guard !automatic || !automaticPaginationHeld else { return }
        guard !(section == .songs ? songsCancelled : playlistsCancelled) else { return }
        holdPagination()
        load(section, mode: .more)
    }

    public func retry(_ section: MusicSearchSection) { load(section, mode: .retry) }

    public func pauseForBackgroundExpiration() {
        guard isActivelyLoading else { return }
        pausedForBackgroundExpiration = true
        for section in tasks.keys { pendingBackgroundResumeSections.insert(section) }
        activity?.changed()
    }

    public func resumeFromBackgroundExpiration() {
        guard pausedForBackgroundExpiration else { return }
        pausedForBackgroundExpiration = false
        for section in Array(pendingBackgroundResumeSections) where tasks[section] == nil {
            pendingBackgroundResumeSections.remove(section)
            load(section, mode: .resumeBackground)
        }
        activity?.changed()
    }

    public func refreshTrack(_ row: MusicSearchSong, variant: MusicSong? = nil) async throws -> MusicSong {
        guard isCurrentQuery(query), songs.contains(where: { $0.id == row.id }) else {
            throw MusicServiceError.staleResult
        }
        return try await repository.readSong((variant ?? row.track).songID)
    }

    public func batchSongs() async throws -> [MusicSong] {
        var values: [MusicSong] = []
        for song in songs { values.append(try await refreshTrack(song)) }
        return values
    }

    private func load(_ section: MusicSearchSection, mode: ReadMode) {
        guard visible, isCurrentQuery(query) else { return }
        guard tasks[section] == nil else {
            if mode == .resumeBackground { pendingBackgroundResumeSections.insert(section) }
            return
        }
        guard let results = states[section] else { return }
        let order = results.order
        let platforms = order.filter { platform in
            guard let state = results.providers[platform], state.next != nil else { return false }
            switch mode {
            case .initial: return state.lastPage == 0 && state.failure == nil
            case .more: return true
            case .retry: return state.failure != nil || state.lastPage == 0 || (section == .songs ? songsCancelled : playlistsCancelled)
            case .resumeBackground: return state.next != nil && state.remainingPagesInRound > 0 && state.failure == nil
            }
        }
        guard !platforms.isEmpty else {
            if order.isEmpty {
                if section == .songs { songsLoaded = true } else { playlistsLoaded = true }
            }
            return
        }
        let initial = mode == .initial && rounds[section] == nil
        if (mode != .initial && mode != .resumeBackground) || initial { rounds[section, default: 0] += 1 }
        let request = query
        let access = accountSnapshot
        let settings = section == .songs ? preferences.songs : preferences.playlists
        if mode != .resumeBackground { for platform in platforms { results.providers[platform]?.remainingPagesInRound = settings.pages } }
        if section == .songs { songsLoading = true; songsCancelled = false }
        else { playlistsLoading = true; playlistsCancelled = false }
        activity?.changed()
        var work: Task<Void, Never>?
        work = Task { [weak self] in
            guard let self else { return }
            let active = work
            let policy = MusicWireCodec.canonicalStrings(order.map(\.rawValue) +
                [String(settings.pages), String(settings.concurrency), String(settings.cacheMinutes)])
            let scope = MusicWireCodec.canonicalStrings(order.map { platform in
                let account = platform.accountPlatform.flatMap { access[$0] }
                return MusicWireCodec.canonicalStrings([platform.rawValue, account?.scope ?? "", String(account?.generation ?? 0)])
            })
            let key = MusicSearchStore.Key(scope: scope, songs: section == .songs, query: request,
                policy: policy, minutes: settings.cacheMinutes)
            var remaining = platforms
            if initial {
                do {
                    let saved = try await catalog.searchStore.read(key)
                    guard accepts(section, request: request, access: access, work: active) else { return }
                    if !saved.pages.isEmpty {
                        rounds[section] = max(1, saved.round)
                        results.restore(saved.pages, section: section)
                        remaining.removeAll { saved.pages[$0] != nil }
                        publish(section, results: results)
                    }
                } catch {
                    DebugRuntime.logError(.search, sub: "music", event: "cache.read", error: error)
                }
            }
            guard accepts(section, request: request, access: access, work: active) else { return }
            let round = rounds[section]!
            let first = mode == .resumeBackground ? false : initial && remaining.count == platforms.count
            await withTaskGroup(of: Void.self) { group in
                for platform in remaining {
                    group.addTask { @MainActor in
                        await self.read(section, platform: platform, settings: settings, first: first, results: results,
                            request: request, access: access, work: active, key: key, round: round, pages: mode == .resumeBackground ? (results.providers[platform]?.remainingPagesInRound ?? 0) : settings.pages)
                    }
                }
            }
            guard self.accepts(section, request: request, access: access, work: active) else { return }
            if section == .songs {
                do {
                    let pages = order.flatMap { results.providers[$0]?.pages ?? [] }
                    let references: [MusicReference] = order.flatMap { results.providers[$0]?.songs.map { $0.track.ref } ?? [] }
                    try await self.matcher.observeSearchPages(pages, references: references)
                } catch {
                    DebugRuntime.logError(.search, sub: "music.results", event: "observations.failed", error: error)
                }
            }
            guard self.accepts(section, request: request, access: access, work: active) else { return }
            self.publish(section, results: results)
            self.tasks[section] = nil
            if section == .songs { self.songsLoading = false } else { self.playlistsLoading = false }
            self.activity?.changed()
            if !self.pausedForBackgroundExpiration, self.pendingBackgroundResumeSections.remove(section) != nil {
                self.load(section, mode: .resumeBackground)
            }
        }
        tasks[section] = work
    }

    private func accepts(_ section: MusicSearchSection, request: String,
                         access: [MusicAccountPlatform: MusicAccountSnapshot], work: Task<Void, Never>?) -> Bool {
        isCurrentQuery(request) && accountSnapshot == access && tasks[section] == work
    }

    private func read(_ section: MusicSearchSection, platform: MusicPlatformID, settings: MusicSearchPreferences.Kind,
                      first: Bool, results: SectionResults, request: String, access: [MusicAccountPlatform: MusicAccountSnapshot],
                      work: Task<Void, Never>?, key: MusicSearchStore.Key, round: Int, pages: Int) async {
        guard accepts(section, request: request, access: access, work: work),
              let start = results.providers[platform]?.next else { return }
        let trace = MusicRequestTrace(section == .songs ? .search : .playlist, platform: platform)
        trace.record(.started)
        results.providers[platform]?.failure = nil
        let catalog = catalog
        let cache = cache
        let account = MusicAccountPlatform(rawValue: platform.rawValue)
        let cacheAccess = MusicWireCodec.canonicalStrings([platform.rawValue, String(account.flatMap { access[$0]?.generation } ?? 0)])
        do {
            try await MusicSearchRoundReader.read(platform: platform, start: start, pages: pages,
                concurrency: settings.concurrency, load: { range in
                    guard self.visible, !self.pausedForBackgroundExpiration, !Task.isCancelled,
                          self.accepts(section, request: request, access: access, work: work) else {
                        throw MusicServiceError.cancelled
                    }
                    return try await cache.value(for: .init(kind: section, platform: platform, query: request, access: cacheAccess, request: range),
                        lifetime: TimeInterval(settings.cacheMinutes) * 60,
                        observe: { trace.record($0 == .hit ? .cacheHit : $0 == .miss ? .cacheMiss : .coalesced) }) {
                        try await MusicRequestTrace.$current.withValue(trace) {
                            if section == .songs {
                                return .songs(try await catalog.search(platform: platform, query: request, page: range.page, limit: range.limit))
                            }
                            return .playlists(try await catalog.searchPublicPlaylists(platform: platform, query: request, page: range.page, limit: range.limit))
                        }
                    }
                }, accept: { range, value in
                    guard !Task.isCancelled, self.accounts.snapshots == access else { throw MusicServiceError.cancelled }
                    var state = results.providers[platform]!
                    let offset = max(Double(range.page - 1) * Double(range.limit), state.ranks.values.max() ?? 0)
                    switch value {
                    case .songs(let page):
                        for (index, song) in page.items.enumerated() {
                            let key = MusicSearchFusion.sourceIdentity(song, platform: platform)
                            guard state.ranks[key] == nil else { continue }
                            state.ranks[key] = offset + Double((song.sourcePosition ?? index) + 1)
                            state.songs.append((key, song))
                        }
                        state.pages.append(page)
                        state.next = page.nextPage
                    case .playlists(let page):
                        for (index, item) in page.items.enumerated() where !state.playlists.contains(where: { $0.id == item.id }) {
                            state.playlists.append(item)
                            state.ranks[item.id] = offset + Double(index + 1)
                        }
                        state.next = page.nextPage
                    }
                    state.lastPage = range.page
                    state.remainingPagesInRound = max(0, state.remainingPagesInRound - 1)
                    if state.next == nil { state.remainingPagesInRound = 0 }
                    results.providers[platform] = state
                    results.merge(section, first: first)
                    if self.accepts(section, request: request, access: access, work: work) {
                        self.publish(section, results: results)
                    }
                    if settings.cacheMinutes > 0 {
                        // Serialize snapshots in display order, not in executor arrival order.
                        let ranks = results.fusedRanks(section)
                        let write = Task<Void, Never> { [previous = results.pendingWrite, state] in
                            await previous?.value
                            do {
                                try await catalog.searchStore.write(key, round: round, platform: platform, number: range.page,
                                    next: state.next, songs: state.songs, playlists: state.playlists, fusedRanks: ranks)
                            } catch { DebugRuntime.logError(.search, sub: "music", event: "cache.write", error: error) }
                        }
                        results.pendingWrite = write
                        await write.value
                    }
                    return state.next
                })
            trace.record(.completed)
        } catch {
            trace.failed(error)
            guard accepts(section, request: request, access: access, work: work) else { return }
            let failure = MusicServiceError.sanitized(error)
            if !failure.isCancellationError {
                results.providers[platform]?.remainingPagesInRound = 0
                results.providers[platform]?.failure = .init(platform: platform, error: failure, diagnosticID: trace.logicalID)
            }
        }
    }

    private func publish(_ section: MusicSearchSection, results: SectionResults) {
        let failures = results.order.compactMap { results.providers[$0]?.failure }
        if section == .songs {
            songs = results.songs
            songsLoaded = true
            songFailures = failures
            observeSongs()
        } else {
            playlists = results.playlists
            playlistsLoaded = true
            playlistFailures = failures
        }
    }

    private func observeSongs() {
        let ids = Set(songs.flatMap(\.variants).map(\.songID))
        projection.observe(ids)
        Task { [weak self] in
            guard let self else { return }
            do { self.project(try await self.repository.readSongs(ids)) }
            catch { DebugRuntime.logError(.search, sub: "music.results", event: "projection.failed", error: error) }
        }
    }

    private func project(_ current: [String: MusicSong]) {
        guard let results = states[.songs] else { return }
        for platform in results.order {
            let rows = results.providers[platform]?.songs.map { (key: $0.key, track: current[$0.track.songID] ?? $0.track) }
            results.providers[platform]?.songs = rows ?? []
        }
        results.songs = results.songs.map { row in
            .init(id: row.id, track: current[row.track.songID] ?? row.track,
                variants: row.variants.map { current[$0.songID] ?? $0 }, matchedPlatforms: row.matchedPlatforms, score: row.score)
        }
        songs = results.songs
    }
}
#endif
