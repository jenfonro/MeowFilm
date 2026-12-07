#if os(iOS) || os(macOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import MeowUI
import Foundation
import Combine
import MeowDebug

/// Page-owned projections and admission. Native caches, credentials and queue
/// transactions remain with their existing owners.
@MainActor
final class MusicSearchDiscoveryModel: ObservableObject {
    public struct ContentState: Equatable {
        public var hot: [MusicSearchHotKeyword] = []
        public var charts: [MusicSearchDiscoveryChart] = []
        public var chartContent: [String: ChartContent] = [:]
        public var loadedComponents: Set<MusicSearchDiscoveryFailure.Component> = []
        public var componentFailures: [MusicSearchDiscoveryFailure.Component: MusicServiceError] = [:]
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.hot == rhs.hot) &&
            (lhs.charts.map(\.collection) == rhs.charts.map(\.collection)) &&
            (lhs.chartContent == rhs.chartContent) &&
            (lhs.loadedComponents == rhs.loadedComponents) &&
            (lhs.componentFailures == rhs.componentFailures)
        }
    }
    @Published private(set) var contentState = ContentState()
    public struct ActivityState: Equatable {
        public var loadingComponents: Set<MusicSearchDiscoveryFailure.Component> = []
        public var hotCanPlay: Bool = false
        public var isPreparingPlayback: Bool = false
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.loadingComponents == rhs.loadingComponents) &&
            (lhs.hotCanPlay == rhs.hotCanPlay) &&
            (lhs.isPreparingPlayback == rhs.isPreparingPlayback)
        }
    }
    @Published private(set) var activityState = ActivityState()
    public struct SelectionState: Equatable {
        public var suggestionOffset: Int = 0
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.suggestionOffset == rhs.suggestionOffset)
        }
    }
    @Published private(set) var selectionState = SelectionState()

    public enum ChartContent: Equatable {
        public static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle), (.loading, .loading): return true
            case (.failed(let a), .failed(let b)): return a == b
            case (.loaded(let a), .loaded(let b)):
                return a.collection == b.collection && a.members.count == b.members.count && zip(a.members, b.members).allSatisfy { $0.nativeID == $1.nativeID && $0.sourcePosition == $1.sourcePosition && $0.track == $1.track } && a.total == b.total &&
                    a.cursor == b.cursor && a.notice == b.notice && a.consumed == b.consumed
            default: return false
            }
        }
        case idle, loading, loaded(MusicPublicBrowseDetail), failed(MusicServiceError)
    }
    enum Target: Hashable {
        case hot, charts, members(String)
    }
    struct Failure {
        let target: Target
        let error: MusicServiceError
    }
    struct Playback {
        let tracks: [MusicRemoteTrack]
        let index: Int
    }

    private(set) var hot: [MusicSearchHotKeyword] {
        get { contentState.hot }
        set { contentState.hot = newValue }
    }
    private(set) var charts: [MusicSearchDiscoveryChart] {
        get { contentState.charts }
        set { contentState.charts = newValue }
    }
    private(set) var chartContent: [String: ChartContent] {
        get { contentState.chartContent }
        set { contentState.chartContent = newValue }
    }
    private(set) var loadedComponents: Set<MusicSearchDiscoveryFailure.Component> {
        get { contentState.loadedComponents }
        set { contentState.loadedComponents = newValue }
    }
    private(set) var componentFailures: [MusicSearchDiscoveryFailure.Component: MusicServiceError] {
        get { contentState.componentFailures }
        set { contentState.componentFailures = newValue }
    }
    private(set) var loadingComponents: Set<MusicSearchDiscoveryFailure.Component> {
        get { activityState.loadingComponents }
        set { activityState.loadingComponents = newValue }
    }
    private(set) var suggestionOffset: Int {
        get { selectionState.suggestionOffset }
        set { selectionState.suggestionOffset = newValue }
    }
    private(set) var hotCanPlay: Bool {
        get { activityState.hotCanPlay }
        set { activityState.hotCanPlay = newValue }
    }
    private(set) var isPreparingPlayback: Bool {
        get { activityState.isPreparingPlayback }
        set { activityState.isPreparingPlayback = newValue }
    }
    private let service: MusicHomeCatalogService
    private var visible = false, closed = false
    private var visibleCharts: Set<String> = []
    private var discoveryTask: Task<Void, Never>?
    private var memberTask: Task<Void, Never>?
    private var hotPlaybackTask: Task<[MusicRemoteTrack], Error>?
    private var songObservation: Task<Void, Never>?
    private var songProjectionRead: Task<[String: MusicRemoteTrack], Error>?

    init(service: MusicHomeCatalogService) {
        self.service = service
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
        observeSongs()
        loadMissingDiscovery()
        loadVisibleMembers()
    }

    func disappear() {
        visible = false; visibleCharts = []
        songObservation?.cancel(); songObservation = nil
        cancelPlaybackAction()
        isPreparingPlayback = false
        // Already admitted display reads remain valid while this retained page
        // is covered; visibility only stops new member requests.
    }

    func close() {
        guard !closed else { return }
        closed = true; visible = false
        invalidate()
    }

    func setVisibleCharts(_ ids: Set<String>) {
        guard visible, !closed else { return }
        let current = ids.intersection(Set(charts.map(\.id)))
        guard current != visibleCharts else { return }
        visibleCharts = current
        loadVisibleMembers()
    }

    func members(of chartID: String) -> [MusicPublicBrowseMember] {
        guard case .loaded(let detail) = chartContent[chartID] else { return [] }
        return Array(detail.members.prefix(20))
    }
    private func observeSongs() {
        songObservation?.cancel(); songObservation = nil
        guard visible, !closed else { return }
        let repository = service.songs
        songObservation = Task { [weak self] in
            do {
                let changes = try await repository.songChanges()
                await self?.refreshSongProjections(repository)
                for await changed in changes {
                    guard !Task.isCancelled else { return }
                    await self?.refreshSongProjections(repository, changed: changed)
                }
            } catch {
                DebugRuntime.logError(.search, sub: "music.songs", event: "observe.error", error: error)
            }
        }
    }
    private func refreshSongProjections(_ repository: MusicSongRepositoryService, changed: Set<String>? = nil) async {
        guard !Task.isCancelled, visible, !closed else { return }
        let expected = charts.map(\.collection)
        let referenced = Set(chartContent.values.flatMap { value -> [String] in
            guard case .loaded(let detail) = value else { return [] }
            return detail.members.map { $0.track.songId }
        })
        let ids = changed.map { referenced.intersection($0) } ?? referenced
        guard !ids.isEmpty else { return }
        let work = Task { try await repository.repositoryTracks(songIDs: ids) }
        songProjectionRead = work
        defer { if songProjectionRead == work { songProjectionRead = nil } }
        do {
            let songs = try await work.value
            guard !closed, visible, charts.map(\.collection) == expected, songProjectionRead == work else { return }
            for key in Array(chartContent.keys) {
                guard case .loaded(let detail) = chartContent[key],
                      detail.members.contains(where: { songs[$0.track.songId] != nil }) else { continue }
                chartContent[key] = .loaded(.init(collection: detail.collection, members: detail.members.map {
                    guard songs[$0.track.songId] != nil else { return $0 }
                    return .init(nativeID: $0.nativeID, sourcePosition: $0.sourcePosition, track: $0.track.projected(songs))
                }, total: detail.total, cursor: detail.cursor, notice: detail.notice, consumed: detail.consumed))
            }
        } catch {
            if MusicServiceError.sanitized(error) != .cancelled {
                DebugRuntime.logError(.search, sub: "music.discovery", event: "refreshSongProjections.error", error: error)
            }
        }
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

    /// Existing chart members already reference the permanent repository.
    func preparePlayback(chartID: String, nativeID: String?) async throws -> Playback {
        try Task.checkCancellation()
        guard visible, !closed else { throw MusicServiceError.staleAccess }
        let rows = members(of: chartID)
        guard !rows.isEmpty else { throw MusicServiceError.contentUnavailable }
        let index: Int
        if let nativeID {
            guard let selected = rows.firstIndex(where: { $0.nativeID == nativeID }) else { throw MusicServiceError.notFound }
            index = selected
        } else { index = 0 }
        return .init(tracks: rows.map(\.track), index: index)
    }

    /// Resolve the currently displayed ordered keywords with the provider's
    /// dedicated one-shot batch endpoint. Consume the provider's actual ordered
    /// result without comparing its count with the requested keywords.
    func prepareHotPlayback() async throws -> Playback {
        try Task.checkCancellation()
        guard visible, !closed, hotCanPlay else {
            throw MusicServiceError.unsupported
        }
        guard !isPreparingPlayback else { throw MusicServiceError.busy }
        let keywords = hot.map(\.keyword)
        guard !keywords.isEmpty else {
            throw MusicServiceError.contentUnavailable
        }
        let service = service
        isPreparingPlayback = true
        let trace = MusicRequestTrace(.playback, platform: .netease)
        let task = Task {
            try await MusicRequestTrace.$current.withValue(trace) {
                try await service.searchHotPlayback(keywords: keywords)
            }
        }
        hotPlaybackTask = task
        defer {
            if hotPlaybackTask == task { hotPlaybackTask = nil; isPreparingPlayback = false }
        }
        let tracks = try await task.value
        try Task.checkCancellation()
        guard visible, !closed, hot.map(\.keyword) == keywords, hotPlaybackTask == task else {
            throw MusicServiceError.cancelled
        }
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
        discoveryTask = Task { [weak self] in
            defer {
                if let self, !self.closed {
                    self.discoveryTask = nil; self.loadingComponents = []
                }
            }
            do {
                let result = try await service.searchDiscovery(components: components)
                guard let self, !self.closed && !Task.isCancelled else { return }
                let failed = Set(result.failures.map(\.component))
                for failure in result.failures { self.componentFailures[failure.component] = failure.error }
                if components.contains(.hot), !failed.contains(.hot) {
                    self.hot = result.hot
                    self.hotCanPlay = result.hotCanPlay && !result.hot.isEmpty
                    self.suggestionOffset = 0; self.loadedComponents.insert(.hot)
                }
                if components.contains(.charts), !failed.contains(.charts) {
                    var seenCharts = Set<String>()
                    let uniqueCharts = result.charts.filter { seenCharts.insert($0.id).inserted }
                    self.charts = uniqueCharts; self.loadedComponents.insert(.charts)
                    self.chartContent = self.chartContent.filter { seenCharts.contains($0.key) }
                    self.visibleCharts.formIntersection(seenCharts)
                }
                self.loadVisibleMembers()
            } catch {
                guard let self, !self.closed && !Task.isCancelled else { return }
                let failure = MusicServiceError.sanitized(error)
                for component in components { self.componentFailures[component] = failure }
            }
        }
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
        memberTask = Task { [weak self] in
            defer {
                if let self, !self.closed {
                    self.memberTask = nil
                    self.loadVisibleMembers()
                }
            }
            do {
                let trace = MusicRequestTrace(.playlist, platform: .netease)
                let result = try await MusicRequestTrace.$current.withValue(trace) {
                    try await service.publicDetail(chart.collection, cursor: nil)
                }
                guard let self, !self.closed && !Task.isCancelled else { return }
                var seenMembers = Set<String>()
                let uniqueMembers = result.members.filter { seenMembers.insert($0.nativeID).inserted }
                let normalized = MusicPublicBrowseDetail(
                    collection: result.collection, members: uniqueMembers, total: result.total,
                    cursor: result.cursor, notice: result.notice, consumed: result.consumed
                )
                self.chartContent[chart.id] = .loaded(normalized)
                await self.refreshSongProjections(service.songs)
            } catch {
                guard let self, !self.closed && !Task.isCancelled else { return }
                self.chartContent[chart.id] = .failed(MusicServiceError.sanitized(error))
            }
        }
    }


    private func invalidate() {
        songObservation?.cancel(); songObservation = nil
        discoveryTask = nil
        memberTask = nil
        hotPlaybackTask = nil
        hot = []; charts = []; chartContent = [:]; visibleCharts = []
        loadedComponents = []; componentFailures = [:]; loadingComponents = []
        suggestionOffset = 0; hotCanPlay = false; isPreparingPlayback = false
    }

    private func cancelPlaybackAction() {
        hotPlaybackTask = nil
    }

    deinit {
        songObservation?.cancel()
    }
}
#endif
