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
        var songs: [MusicSong] = []
        var playlists: [MusicPublicBrowseCollection] = []
        var ranks: [String: Double] = [:]
        var pages: [MusicSongPage] = []
        var lastPage = 0
        var next: Int? = 1
        var failure: MusicSearchPlatformFailure?
        var cooldownUntil: Date?
    }
    private enum ReadMode { case initial, more, retry }
    private let catalog: MusicCatalogService
    private let repository: MusicSongService
    private let matcher: MusicSongMatcher
    private let accounts: MusicAccountAccessStore
    private let cache: MusicSearchResultsCache.Storage
    private var states: [MusicSearchSection: [MusicPlatformID: PlatformPage]] = [:]
    private var tasks: [MusicSearchSection: Task<Void, Never>] = [:]
    private var rounds: [MusicSearchSection: Int] = [:]
    private var platformCooldowns: [MusicPlatformID: Date] = [:]
    private var accountSnapshot: [MusicAccountPlatform: MusicAccountSnapshot]
    private var visible = false
    private lazy var projection = MusicSongProjectionObserver(songs: repository, apply: { [weak self] in
        self?.project($0)
    }, failed: { error in
        DebugRuntime.logError(.search, sub: "music.results", event: "projection.failed", error: error)
    })

    init(catalog: MusicCatalogService, songs: MusicSongService, matcher: MusicSongMatcher,
         accounts: MusicAccountAccessStore, cache: MusicSearchResultsCache.Storage) {
        self.catalog = catalog
        repository = songs
        self.matcher = matcher
        self.accounts = accounts
        self.cache = cache
        accountSnapshot = accounts.snapshots
    }

    public var moreSongs: Bool { states[.songs]?.values.contains { $0.next != nil } == true }
    public var morePlaylists: Bool { states[.playlists]?.values.contains { $0.next != nil } == true }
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
        observeSongs()
        if !songsCancelled { load(.songs, mode: .initial) }
        if !playlistsCancelled { load(.playlists, mode: .initial) }
    }

    public func disappear() {
        visible = false
        holdPagination()
    }

    public func holdPagination() { automaticPaginationHeld = true }
    public func resumePagination() { if visible { automaticPaginationHeld = false } }

    public func submit(_ keyword: String, preferences: MusicSearchPreferences) {
        clear()
        query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        self.preferences = preferences
        accountSnapshot = accounts.snapshots
        states[.songs] = Dictionary(uniqueKeysWithValues: preferences.songPlatforms.map { ($0, PlatformPage()) })
        states[.playlists] = Dictionary(uniqueKeysWithValues: preferences.effectivePlaylistPlatforms.map { ($0, PlatformPage()) })
        if visible { appear() }
    }

    public func clear() {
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
    }

    public func cancel(_ section: MusicSearchSection, byUser: Bool = true) {
        tasks[section] = nil
        if section == .songs {
            songsLoading = false
            songsCancelled = byUser
        } else {
            playlistsLoading = false
            playlistsCancelled = byUser
        }
    }

    public func more(_ section: MusicSearchSection, automatic: Bool = false) {
        guard !automatic || !automaticPaginationHeld else { return }
        guard !(section == .songs ? songsCancelled : playlistsCancelled) else { return }
        holdPagination()
        load(section, mode: .more)
    }

    public func retry(_ section: MusicSearchSection) { load(section, mode: .retry) }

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
        guard visible, isCurrentQuery(query), tasks[section] == nil else { return }
        let order = section == .songs ? preferences.songPlatforms : preferences.effectivePlaylistPlatforms
        let platforms = order.filter { platform in
            guard let state = states[section]?[platform], state.next != nil else { return false }
            if let until = platformCooldowns[platform], until > Date(), mode != .retry { return false }
            if mode == .more, let until = state.cooldownUntil, until > Date() { return false }
            switch mode {
            case .initial: return state.lastPage == 0 && state.failure == nil
            case .more: return true
            case .retry: return state.failure != nil || state.lastPage == 0 || (section == .songs ? songsCancelled : playlistsCancelled)
            }
        }
        guard !platforms.isEmpty else {
            if order.isEmpty {
                if section == .songs { songsLoaded = true } else { playlistsLoaded = true }
            }
            return
        }
        if mode != .initial || rounds[section] == nil { rounds[section, default: 0] += 1 }
        let first = rounds[section] == 1
        let request = query
        let access = accountSnapshot
        let settings = section == .songs ? preferences.songs : preferences.playlists
        if section == .songs { songsLoading = true; songsCancelled = false }
        else { playlistsLoading = true; playlistsCancelled = false }
        var work: Task<Void, Never>?
        work = Task { [weak self] in
            guard let self else { return }
            let active = work
            await withTaskGroup(of: Void.self) { group in
                for platform in platforms {
                    group.addTask { @MainActor in
                        await self.read(section, platform: platform, settings: settings, first: first,
                            request: request, access: access, work: active)
                    }
                }
            }
            guard self.accepts(section, request: request, access: access, work: active) else { return }
            if section == .songs {
                do {
                    let pages = order.flatMap { self.states[section]?[$0]?.pages ?? [] }
                    try await self.matcher.observeSearchPages(pages, references: order.flatMap { self.states[section]?[$0]?.songs.map(\.ref) ?? [] })
                } catch {
                    DebugRuntime.logError(.search, sub: "music.results", event: "observations.failed", error: error)
                }
            }
            guard self.accepts(section, request: request, access: access, work: active) else { return }
            self.publish(section, first: first)
            self.tasks[section] = nil
            if section == .songs { self.songsLoading = false } else { self.playlistsLoading = false }
        }
        tasks[section] = work
    }

    private func accepts(_ section: MusicSearchSection, request: String,
                         access: [MusicAccountPlatform: MusicAccountSnapshot], work: Task<Void, Never>?) -> Bool {
        isCurrentQuery(request) && accountSnapshot == access && tasks[section] == work
    }

    private func read(_ section: MusicSearchSection, platform: MusicPlatformID, settings: MusicSearchPreferences.Kind,
                      first: Bool, request: String, access: [MusicAccountPlatform: MusicAccountSnapshot],
                      work: Task<Void, Never>?) async {
        guard let start = states[section]?[platform]?.next else { return }
        let trace = MusicRequestTrace(section == .songs ? .search : .playlist, platform: platform)
        trace.record(.started)
        states[section]?[platform]?.failure = nil
        let catalog = catalog
        let cache = cache
        let account = MusicAccountPlatform(rawValue: platform.rawValue)
        let cacheAccess = MusicWireCodec.canonicalStrings([platform.rawValue, String(account.flatMap { access[$0]?.generation } ?? 0)])
        do {
            try await MusicSearchRoundReader.read(platform: platform, start: start, pages: settings.pages,
                concurrency: settings.concurrency, load: { range in
                    guard self.visible, self.accepts(section, request: request, access: access, work: work) else {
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
                    guard self.accepts(section, request: request, access: access, work: work),
                          var state = self.states[section]?[platform] else { throw MusicServiceError.cancelled }
                    let offset = max(Double(range.page - 1) * Double(range.limit), state.ranks.values.max() ?? 0)
                    switch value {
                    case .songs(let page):
                        for (index, song) in page.items.enumerated() {
                            let key = MusicSearchFusion.sourceIdentity(song, platform: platform)
                            if state.ranks[key] == nil { state.ranks[key] = offset + Double(index + 1) }
                            if !state.songs.contains(song) { state.songs.append(song) }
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
                    state.cooldownUntil = nil
                    self.states[section]?[platform] = state
                    if section == .songs { self.songsLoaded = true } else { self.playlistsLoaded = true }
                    if first { self.publish(section, first: true) }
                    return state.next
                })
            trace.record(.completed)
        } catch {
            trace.failed(error)
            guard accepts(section, request: request, access: access, work: work) else { return }
            let failure = MusicServiceError.sanitized(error)
            if failure != .cancelled {
                states[section]?[platform]?.failure = .init(platform: platform, error: failure, diagnosticID: trace.logicalID)
                if failure == .rateLimited {
                    platformCooldowns[platform] = Date().addingTimeInterval(30)
                    states[section]?[platform]?.next = nil
                    states[section]?[platform]?.cooldownUntil = Date().addingTimeInterval(30)
                }
            }
        }
    }

    private func publish(_ section: MusicSearchSection, first: Bool) {
        if section == .songs {
            let batches = preferences.songPlatforms.map {
                MusicSearchFusion.SongBatch(platform: $0, items: states[section]?[$0]?.songs ?? [], ranks: states[section]?[$0]?.ranks ?? [:])
            }
            songs = first ? MusicSearchFusion.songs(batches, platformOrder: preferences.songPlatforms)
                : MusicSearchFusion.appendSongs(displayed: songs, adding: batches, platformOrder: preferences.songPlatforms)
            songsLoaded = true
            songFailures = preferences.songPlatforms.compactMap { states[section]?[$0]?.failure }
            observeSongs()
        } else {
            let order = preferences.effectivePlaylistPlatforms
            let batches = order.map {
                MusicSearchFusion.PlaylistBatch(platform: $0, items: states[section]?[$0]?.playlists ?? [], ranks: states[section]?[$0]?.ranks ?? [:])
            }
            playlists = first ? MusicSearchFusion.playlists(batches, platformOrder: order)
                : MusicSearchFusion.appendPlaylists(displayed: playlists, adding: batches, platformOrder: order)
            playlistsLoaded = true
            playlistFailures = order.compactMap { states[section]?[$0]?.failure }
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
        for platform in preferences.songPlatforms {
            let rows = states[.songs]?[platform]?.songs.map { current[$0.songID] ?? $0 }
            states[.songs]?[platform]?.songs = rows ?? []
        }
        songs = songs.map { row in
            .init(id: row.id, track: current[row.track.songID] ?? row.track,
                variants: row.variants.map { current[$0.songID] ?? $0 }, matchedPlatforms: row.matchedPlatforms, score: row.score)
        }
    }
}
#endif
