// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import Foundation
import Combine
import MeowDebug

/// Page-owned projections and admission. Native caches, credentials and queue
/// transactions remain with their existing owners.
@MainActor
final class MusicSearchDiscoveryModel: ObservableObject {
    @Published private(set) var hot: [MusicSearchHotKeyword] = []
    @Published private(set) var charts: [MusicPublicBrowseCollection] = []
    @Published private(set) var chartContent: [String: ChartContent] = [:]
    @Published private(set) var loadedComponents: Set<MusicSearchDiscoveryFailure.Component> = []
    @Published private(set) var componentFailures: [MusicSearchDiscoveryFailure.Component: MusicServiceError] = [:]
    @Published private(set) var loadingComponents: Set<MusicSearchDiscoveryFailure.Component> = []
    @Published private(set) var suggestionOffset = 0
    @Published private(set) var hotCanPlay = false
    @Published private(set) var isPreparingPlayback = false

    enum ChartContent: Equatable {
        case idle, loading, loaded([MusicSong]), failed(MusicServiceError)
    }
    enum Target: Hashable {
        case hot, charts, members(String)
    }
    struct Failure {
        let target: Target
        let error: MusicServiceError
    }
    struct Playback {
        let tracks: [MusicSong]
        let index: Int
    }

    private let service: MusicCatalogService
    private let songs: MusicSongService
    private let accounts: MusicAccountAccessStore
    private var access: [MusicAccountPlatform: MusicAccountSnapshot]
    private var visible = false, closed = false
    private var visibleCharts: Set<String> = []
    private var discoveryTask: Task<Void, Never>?
    private var memberTask: Task<Void, Never>?
    private var hotPlaybackTask: Task<[MusicSong], Error>?
    private lazy var projection = MusicSongProjectionObserver(songs: songs, apply: { [weak self] current in
        guard let self else { return }
        for (id, content) in self.chartContent {
            guard case .loaded(let rows) = content else { continue }
            let projected = rows.map { current[$0.songID] ?? $0 }
            if projected != rows { self.chartContent[id] = .loaded(projected) }
        }
    }, failed: { error in
        DebugRuntime.logError(.search, sub: "music.discovery", event: "projection.failed", error: error)
    })

    init(catalog: MusicCatalogService, songs: MusicSongService, accounts: MusicAccountAccessStore) {
        service = catalog
        self.songs = songs
        self.accounts = accounts
        access = accounts.snapshots
    }

    var suggestions: [String] {
        guard !hot.isEmpty else { return [] }
        return (0..<min(6, hot.count)).map { hot[(suggestionOffset + $0) % hot.count].keyword }
    }

    var failures: [Failure] {
        let primary = MusicSearchDiscoveryFailure.Component.allCases.compactMap { component -> Failure? in
            guard let error = componentFailures[component] else { return nil }
            return .init(target: component == .hot ? .hot : .charts, error: error)
        }
        return primary + charts.compactMap { chart in
            guard case .failed(let error) = chartContent[chart.id] else { return nil }
            return .init(target: .members(chart.id), error: error)
        }
    }

    func rotateSuggestions() {
        guard hot.count > 6 else { return }
        suggestionOffset = (suggestionOffset + 6) % hot.count
    }

    func appear() {
        guard !closed else { return }
        visible = true
        reconcileAccess()
        observeSongs()
        loadMissingDiscovery()
        loadVisibleMembers()
    }

    func disappear() {
        visible = false
        visibleCharts = []
        hotPlaybackTask = nil
        isPreparingPlayback = false
        // Already admitted display reads remain valid while this retained page
        // is covered; visibility only stops new member requests.
    }

    func close() {
        guard !closed else { return }
        closed = true
        visible = false
        invalidate()
    }

    func setVisibleCharts(_ ids: Set<String>) {
        guard visible, !closed else { return }
        let current = ids.intersection(Set(charts.map(\.id)))
        guard current != visibleCharts else { return }
        visibleCharts = current
        loadVisibleMembers()
    }

    func members(of chartID: String) -> [MusicSong] {
        guard case .loaded(let rows) = chartContent[chartID] else { return [] }
        return Array(rows.prefix(20))
    }

    func reconcileAccess() {
        guard access != accounts.snapshots else { return }
        invalidate()
        access = accounts.snapshots
        if visible { loadMissingDiscovery() }
    }

    private func observeSongs() {
        let ids = chartContent.values.flatMap { value -> [String] in
            guard case .loaded(let rows) = value else { return [] }
            return rows.map(\.songID)
        }
        projection.observe(Set(ids))
    }

    func retry(_ targets: Set<Target>) {
        guard visible, !closed else { return }
        var components: Set<MusicSearchDiscoveryFailure.Component> = []
        if targets.contains(.hot), componentFailures[.hot] != nil { components.insert(.hot) }
        if targets.contains(.charts), componentFailures[.charts] != nil { components.insert(.charts) }
        loadDiscovery(components)
        for chart in charts where targets.contains(.members(chart.id)) {
            if case .failed = chartContent[chart.id] { chartContent[chart.id] = .idle }
        }
        loadVisibleMembers()
    }

    func preparePlayback(chartID: String, nativeID: String?) async throws -> Playback {
        guard visible, !closed, accounts.snapshots == access else { throw MusicServiceError.staleAccess }
        let rows = members(of: chartID)
        guard !rows.isEmpty else { throw MusicServiceError.contentUnavailable }
        let index = nativeID.flatMap { id in rows.firstIndex { $0.songID == id } }
        if nativeID != nil, index == nil { throw MusicServiceError.notFound }
        return .init(tracks: rows, index: index ?? 0)
    }

    func prepareHotPlayback() async throws -> Playback {
        guard visible, !closed, hotCanPlay else { throw MusicServiceError.unsupported }
        guard !isPreparingPlayback else { throw MusicServiceError.busy }
        let keywords = hot.map(\.keyword)
        let access = access
        let service = service
        isPreparingPlayback = true
        let task = Task { try await service.hotPlayback(keywords: keywords) }
        hotPlaybackTask = task
        defer {
            if hotPlaybackTask == task {
                hotPlaybackTask = nil
                isPreparingPlayback = false
            }
        }
        let tracks = try await task.value
        guard visible, !closed, accounts.snapshots == access, hotPlaybackTask == task else { throw MusicServiceError.cancelled }
        return .init(tracks: tracks, index: 0)
    }

    private func loadMissingDiscovery() {
        let missing = Set(MusicSearchDiscoveryFailure.Component.allCases).subtracting(loadedComponents)
            .subtracting(Set(componentFailures.keys))
        loadDiscovery(missing)
    }

    private func loadDiscovery(_ components: Set<MusicSearchDiscoveryFailure.Component>) {
        guard visible, !closed, discoveryTask == nil, !components.isEmpty else { return }
        let service = service
        loadingComponents = components
        for component in components { componentFailures.removeValue(forKey: component) }
        let access = access
        var work: Task<Void, Never>?
        work = Task { [weak self] in
            defer {
                if let self, !self.closed {
                    if self.discoveryTask == work { self.discoveryTask = nil; self.loadingComponents = [] }
                }
            }
            do {
                let result = try await service.searchDiscovery(components: components)
                guard let self, !self.closed, self.access == access, self.accounts.snapshots == access, self.discoveryTask == work else { return }
                let failed = Set(result.failures.map(\.component))
                for failure in result.failures { self.componentFailures[failure.component] = failure.error }
                if components.contains(.hot), !failed.contains(.hot) {
                    self.hot = result.hot
                    self.hotCanPlay = result.hotCanPlay && !result.hot.isEmpty
                    self.suggestionOffset = 0
                    self.loadedComponents.insert(.hot)
                }
                if components.contains(.charts), !failed.contains(.charts) {
                    var seenCharts = Set<String>()
                    let uniqueCharts = result.charts.filter { seenCharts.insert($0.id).inserted }
                    self.charts = uniqueCharts
                    self.loadedComponents.insert(.charts)
                    self.chartContent = self.chartContent.filter { seenCharts.contains($0.key) }
                    self.visibleCharts.formIntersection(seenCharts)
                }
                self.loadVisibleMembers()
            } catch {
                guard let self, !self.closed, self.access == access, self.accounts.snapshots == access, self.discoveryTask == work else { return }
                let failure = MusicServiceError.sanitized(error)
                for component in components { self.componentFailures[component] = failure }
            }
        }
        discoveryTask = work
    }

    private func loadVisibleMembers() {
        guard visible, !closed, memberTask == nil,
              let chart = charts.first(where: {
                  guard visibleCharts.contains($0.id) else { return false }
                  if case .idle = chartContent[$0.id] ?? .idle { return true }
                  return false
              }) else { return }
        let service = service
        chartContent[chart.id] = .loading
        let access = access
        var work: Task<Void, Never>?
        work = Task { [weak self] in
            defer {
                if let self, !self.closed, self.memberTask == work {
                    self.memberTask = nil
                    self.loadVisibleMembers()
                }
            }
            do {
                let trace = MusicRequestTrace(.playlist, platform: .netease)
                let result = try await MusicRequestTrace.$current.withValue(trace) {
                    try await service.publicDetail(chart, cursor: nil)
                }
                guard let self, !self.closed, self.access == access, self.accounts.snapshots == access, self.memberTask == work else { return }
                var seen = Set<String>()
                self.chartContent[chart.id] = .loaded(result.songs.items.filter { seen.insert($0.songID).inserted })
                self.observeSongs()
            } catch {
                guard let self, !self.closed, self.access == access, self.accounts.snapshots == access, self.memberTask == work else { return }
                self.chartContent[chart.id] = .failed(MusicServiceError.sanitized(error))
            }
        }
        memberTask = work
    }

    private func invalidate() {
        discoveryTask = nil
        memberTask = nil
        hotPlaybackTask = nil
        projection.close()
        hot = []
        charts = []
        chartContent = [:]
        visibleCharts = []
        loadedComponents = []
        componentFailures = [:]
        loadingComponents = []
        suggestionOffset = 0
        hotCanPlay = false
        isPreparingPlayback = false
    }

}
#endif
