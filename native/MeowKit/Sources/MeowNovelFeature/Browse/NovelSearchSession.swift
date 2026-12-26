import Foundation
import Combine
import MeowDebug

public struct NovelSearchSourceState: Equatable, Sendable {
    public enum Status: Equatable, Sendable { case idle, loading, loaded, exhausted, failed(String), cancelled }
    public var source: NovelSource
    public var page: Int = 0
    public var status: Status = .idle
}

@MainActor
public final class NovelSearchSession: ObservableObject {
    private static let mergeBatchThreshold = 4
    private static let maxConcurrency = 6

    public let feature: NovelFeature
    @Published public private(set) var cards: [NovelSearchCard] = []
    @Published public private(set) var rawMode = false
    private var lockedPosters: [String: String] = [:]
    var consumerCount = 0
    private var displayedRules: [NovelSearchPurifyRule] = []
    @Published public private(set) var states: [NovelSearchSourceState] = []
    @Published public private(set) var loading = false
    @Published public var error: String?
    public private(set) var query = ""
    private var seenKeys: Set<String> = []
    private var stateIndexByID: [String: Int] = [:]
    private var raw: [NovelBook] = []
    private var activeWaveID: UUID?
    private var waveKeyword = ""
    private var pendingSources: [NovelSource] = []
    private var nextIndex = 0
    private var inFlight = 0
    private var mergeDebounceTask: Task<Void, Never>?
    private var activeMergeID: UUID?
    private var finishingWaveID: UUID?
    private var mergeDirty = false
    private var mergePendingSources = 0
    private var running: [UUID: Task<Void, Never>] = [:]
    private var closed = false
    private var active = false
    private let webOwner = UUID()
    private var sourceObservation: AnyCancellable?
    public init(feature: NovelFeature) {
        self.feature = feature
        sourceObservation = feature.$sources.dropFirst().sink { [weak self] sources in
            guard let self, !closed, !query.isEmpty else { return }
            let available = sources.filter { $0.enabled && $0.actions.contains("search") }
            guard states.map(\.source) != available else { return }
            configure(query, sources: available, start: active)
        }
    }
    public var canLoadMore: Bool { states.contains {
        switch $0.status {
        case .idle, .loading, .loaded: return true
        case .exhausted, .failed, .cancelled: return false
        }
    } }
    public var allSourcesFailed: Bool {
        !states.isEmpty && states.allSatisfy { if case .failed = $0.status { return true }; return false }
    }
    public var allSourcesCancelled: Bool {
        !states.isEmpty && states.contains { $0.status == .cancelled } && states.allSatisfy {
            switch $0.status { case .cancelled, .failed, .idle: return true; default: return false }
        }
    }
    public func submit(_ keyword: String, force: Bool = false) {
        guard !closed else { return }
        active = true
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard force || keyword != query || states.isEmpty else {
            if !loading, states.contains(where: { $0.status == .idle || $0.status == .cancelled }) { startWave(onlyPending: true) }
            if mergeDirty || displayedRules != feature.searchPurifyRules { refreshProjection() }
            return
        }
        configure(keyword, sources: feature.sources.filter { $0.enabled && $0.actions.contains("search") }, start: true)
    }
    private func configure(_ keyword: String, sources: [NovelSource], start: Bool) {
        cancel(); query = keyword; cards = []; lockedPosters = [:]; raw = []; mergeDirty = false; error = nil
        seenKeys = []
        stateIndexByID = Dictionary(uniqueKeysWithValues: sources.enumerated().map { ($0.element.id, $0.offset) })
        states = sources.map { .init(source: $0) }
        active = start
        if start { startWave(onlyPending: true) }
    }
    func attach() { consumerCount += 1 }
    func detach() {
        consumerCount -= 1
        if consumerCount == 0 { cancel() }
    }
    func candidates(for book: NovelBook) async throws -> [NovelBook] {
        let groups = cards.map { NovelSearchBook(book: $0.primaryBook, candidates: $0.candidates, groupKey: $0.id) }
        return try await feature.rules.sourceCandidates(groups, for: book).map(\.book)
    }
    func waitForResults() async {
        if loading {
            for await value in $loading.values where !value { break }
        }
    }
    func setRawMode(_ value: Bool) {
        guard rawMode != value else { return }
        rawMode = value
        refreshProjection()
    }
    private func refreshProjection() {
        guard !raw.isEmpty else { return }
        mergeDirty = true
        if activeWaveID != nil { if finishingWaveID == nil { scheduleMerge(immediate: true) } }
        else {
            let id = UUID()
            activeWaveID = id; finishingWaveID = id
            Task { await finishWave(id) }
        }
    }
    public func loadMore() {
        startWave(onlyPending: false)
    }
    private func startWave(onlyPending: Bool) {
        guard !closed, activeWaveID == nil, !loading, !query.isEmpty else { return }
        active = true
        error = nil
        let requested = states.filter { state in
            if onlyPending { return state.status == .idle || state.status == .cancelled }
            if case .exhausted = state.status { return false }; return true
        }
        guard !requested.isEmpty else { return }
        feature.web.setActive(true, owner: webOwner, installationIDs: Set(requested.map { $0.source.id }))
        let taskID = UUID()
        activeWaveID = taskID; waveKeyword = query; pendingSources = requested.map(\.source); nextIndex = 0; inFlight = 0
        loading = true
        DebugRuntime.log(.search, sub: "novel", event: "wave.start", level: .info, data: .object([
            "query": .string(waveKeyword),
            "sourceCount": .int(requested.count)
        ]))
        dispatchNextSources(for: taskID)
    }
    private func dispatchNextSources(for waveID: UUID) {
        while !closed, activeWaveID == waveID, nextIndex < pendingSources.count, inFlight < Self.maxConcurrency {
            let candidate = pendingSources[nextIndex]; nextIndex += 1
            guard let stateIndex = stateIndexByID[candidate.id], states.indices.contains(stateIndex),
                  states[stateIndex].source.id == candidate.id else { continue }
            guard feature.accepts(states[stateIndex].source) else { states[stateIndex].status = .cancelled; continue }
            states[stateIndex].status = .loading
            let source = states[stateIndex].source, page = states[stateIndex].page + 1
            let keyword = waveKeyword, client = feature.sourcesClient, requestID = UUID()
            inFlight += 1
            let request = Task { [weak self] in
                let result: Result<[NovelBook], Error>
                do { result = .success(try await client.search(source, keyword: keyword, page: page)) }
                catch { result = .failure(error) }
                guard let self else { return }
                running[requestID] = nil
                guard !closed, activeWaveID == waveID else { return }
                inFlight -= 1
                guard let index = stateIndexByID[source.id], states.indices.contains(index),
                      states[index].source.id == source.id else { dispatchNextSources(for: waveID); return }
                if !feature.accepts(states[index].source) { states[index].status = .cancelled }
                else {
                    switch result {
                    case .success(let incoming):
                        let added = incoming.filter { self.seenKeys.insert($0.installationId + "\n" + $0.bookUrl).inserted }
                        raw.append(contentsOf: added); states[index].page = page; states[index].status = added.isEmpty ? .exhausted : .loaded
                        if !added.isEmpty { mergeDirty = true; mergePendingSources += 1; scheduleMerge(immediate: mergePendingSources >= Self.mergeBatchThreshold) }
                    case .failure(let failure): states[index].status = .failed(failure.localizedDescription)
                    }
                }
                dispatchNextSources(for: waveID)
            }
            running[requestID] = request
        }
        if inFlight == 0, nextIndex >= pendingSources.count, finishingWaveID != waveID {
            finishingWaveID = waveID
            Task { await finishWave(waveID) }
        }
    }
    private func finishWave(_ waveID: UUID) async {
        guard !closed, activeWaveID == waveID else { return }
        mergeDebounceTask?.cancel(); mergeDebounceTask = nil
        if let mergeID = activeMergeID, let mergeTask = running[mergeID] { await mergeTask.value }
        if mergeDirty, !closed, activeWaveID == waveID { await flushMerge(for: waveID) }
        guard !closed, activeWaveID == waveID else { return }
        let failed = states.filter { if case .failed = $0.status { return true }; return false }.count
        let exhausted = states.filter { $0.status == .exhausted }.count
        DebugRuntime.log(.search, sub: "novel", event: "wave.end", level: .info, data: .object(["query": .string(waveKeyword), "rawCount": .int(raw.count), "booksCount": .int(cards.count), "failedCount": .int(failed), "exhaustedCount": .int(exhausted)]))
        activeWaveID = nil; activeMergeID = nil; finishingWaveID = nil; loading = false
    }
    private func scheduleMerge(immediate: Bool) {
        guard activeMergeID == nil, let waveID = activeWaveID else { return }
        mergeDebounceTask?.cancel()
        if immediate {
            mergeDebounceTask = nil
            startMerge(for: waveID)
        } else {
            mergeDebounceTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, !closed, activeWaveID == waveID else { return }
                mergeDebounceTask = nil
                startMerge(for: waveID)
            }
        }
    }
    private func startMerge(for waveID: UUID) {
        guard activeMergeID == nil else { return }
        let mergeID = UUID(); activeMergeID = mergeID
        let next = Task { [weak self] in
            guard let self else { return }
            await flushMerge(for: waveID)
            running[mergeID] = nil
            if activeMergeID == mergeID { activeMergeID = nil }
            if !closed, activeWaveID == waveID, mergeDirty { scheduleMerge(immediate: false) }
        }
        running[mergeID] = next
    }
    private func flushMerge(for waveID: UUID) async {
        while mergeDirty, !closed, activeWaveID == waveID {
            mergeDirty = false
            mergePendingSources = 0
            let snapshot = raw
            let activeSources = feature.sources
            do {
                let mode = rawMode, rules = feature.searchPurifyRules
                let result = try await feature.rules.searchDisplay(query: query, books: snapshot,
                    sources: activeSources, cleanRules: rules, rawMode: mode,
                    previousPosters: lockedPosters)
                guard !closed, activeWaveID == waveID else { return }
                lockedPosters = result.lockedPosters
                if mode != rawMode { continue }
                displayedRules = rules; cards = result.cards
                DebugRuntime.log(.search, sub: "novel", event: "merge.flush", level: .debug, data: .object([
                    "rawCount": .int(snapshot.count),
                    "mergedCount": .int(cards.count)
                ]))
            } catch {
                if !closed, activeWaveID == waveID {
                    self.error = error.localizedDescription
                }
                return
            }
        }
    }
    public func cancel() {
        feature.web.setActive(false, owner: webOwner)
        mergeDirty = mergeDirty || activeMergeID != nil || finishingWaveID != nil
        activeWaveID = nil; activeMergeID = nil; finishingWaveID = nil; loading = false; active = false
        mergePendingSources = 0
        mergeDebounceTask?.cancel(); mergeDebounceTask = nil
        for index in states.indices { if states[index].status == .loading { states[index].status = .cancelled } }
    }
    public func close() async {
        closed = true; sourceObservation = nil; cancel()
        for task in Array(running.values) { await task.value }; running.removeAll()
    }
}
