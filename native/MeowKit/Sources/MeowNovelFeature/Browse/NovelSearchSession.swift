import Foundation
import Combine
import MeowDebug
import MeowRuntime

public struct NovelSearchSourceState: Equatable, Sendable {
    public enum Status: Equatable, Sendable { case idle, loading, loaded, exhausted, failed(String), cancelled }
    public var source: NovelSource
    public var page: Int = 0
    public var status: Status = .idle
}

@MainActor
public final class NovelSearchSession: ObservableObject {
    private static let mergeBatchThreshold = 4

    public let feature: NovelFeature
    @Published public private(set) var cards: [NovelSearchCard] = []
    @Published public private(set) var rawMode = false
    private var lockedPosters: [String: String] = [:]
    private var consumers = Set<ObjectIdentifier>()
    private var activeConsumers = Set<ObjectIdentifier>()
    public var hasConsumers: Bool { !consumers.isEmpty }
    public var isWaveExhausted: Bool {
        activeWaveID == nil && activeMergeID == nil && !mergeDirty &&
            !preparing && inFlight == 0 && pendingSources.isEmpty &&
            !states.contains { $0.status == .idle || $0.status == .loading }
    }
    private(set) var displayedRawMode = false
    private var displayedRules: [NovelSearchPurifyRule] = []
    @Published public private(set) var states: [NovelSearchSourceState] = []
    @Published public private(set) var loading = false
    @Published public var error: String?
    public private(set) var query = ""
    private var stateIndexByID: [String: Int] = [:]
    private var raw: [NovelBook] = []
    private var activeWaveID: UUID?
    private var waveKeyword = ""
    private var cacheKey: NovelSearchStore.Key?
    private var readCache = false
    private var refreshFirstPage = false
    private var preparing = false
    private var inFlight = 0
    private var searchConcurrency = 64
    private var pendingSources: [NovelSearchSourceState] = []
    private var mergeDebounceTask: Task<Void, Never>?
    private var activeMergeID: UUID?
    private var finishingWaveID: UUID?
    private var mergeDirty = false
    private var mergePendingSources = 0
    private var running: [UUID: Task<Void, Never>] = [:]
    private var closed = false
    private var active = false
    private var pausedForBackgroundExpiration = false
    private var settlementWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    public var isActivelyLoading: Bool { !closed && loading && active && !pausedForBackgroundExpiration }
    private var sourceObservation: AnyCancellable?
    public init(feature: NovelFeature) {
        self.feature = feature
        sourceObservation = feature.$sources.dropFirst().sink { [weak self] sources in
            guard let self, !closed, !query.isEmpty else { return }
            let available = sources.filter(\.isSearchable)
            let revisions = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0.revision) })
            guard states.count != available.count || states.contains(where: { revisions[$0.source.id] != $0.source.revision }) else { return }
            readCache = true
            refreshFirstPage = false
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
    public func prepare(_ keyword: String) {
        guard !closed else { return }
        if query != keyword || states.isEmpty {
            readCache = true
            refreshFirstPage = false
            configure(keyword, sources: feature.sources.filter(\.isSearchable), start: false)
        }
    }
    public func submit(_ keyword: String, force: Bool = false) {
        guard !closed else { return }
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if force || keyword != query || states.isEmpty {
            readCache = !force
            refreshFirstPage = force
            configure(keyword, sources: feature.sources.filter(\.isSearchable), start: !activeConsumers.isEmpty)
            return
        }
        if !activeConsumers.isEmpty { resume() }
        if mergeDirty || displayedRules != feature.searchPurifyRules { refreshProjection() }
        return
    }
    private func suspend() {
        guard active || loading else { return }
        active = false
        loading = false
        if let activeWaveID { feature.web.setActive(false, owner: activeWaveID) }
        wakeSettlementWaiters()
    }
    private func resume() {
        guard !closed, !query.isEmpty else { return }
        active = true
        pausedForBackgroundExpiration = false
        if let waveID = activeWaveID {
            if preparing || inFlight > 0 || !pendingSources.isEmpty {
                feature.web.setActive(true, owner: waveID, installationIDs: Set(states.map { $0.source.id }), allowInteractive: false)
                loading = true
                launchPending(waveID)
            } else { finishIfIdle(waveID) }
        } else if states.contains(where: { $0.status == .cancelled || $0.status == .idle }) {
            startWave(onlyPending: true)
        }
        wakeSettlementWaiters()
    }
    func setConsumerActive(_ active: Bool, owner: AnyObject) {
        let id = ObjectIdentifier(owner)
        consumers.insert(id)
        let wasEmpty = activeConsumers.isEmpty
        if active { activeConsumers.insert(id) } else { activeConsumers.remove(id) }
        if wasEmpty && !activeConsumers.isEmpty { resume() }
        else if activeConsumers.isEmpty { suspend() }
    }
    func detach(_ owner: AnyObject) {
        let id = ObjectIdentifier(owner)
        consumers.remove(id); activeConsumers.remove(id)
        if activeConsumers.isEmpty { suspend() }
    }
    public func refresh() {
        guard !closed, !query.isEmpty, !activeConsumers.isEmpty else { return }
        readCache = false
        refreshFirstPage = true
        configure(query, sources: feature.sources.filter(\.isSearchable), start: true)
    }
    public func pauseForBackgroundExpiration() {
        guard isActivelyLoading else { return }
        pausedForBackgroundExpiration = true
        wakeSettlementWaiters()
    }
    public func resumeFromBackgroundExpiration() {
        guard pausedForBackgroundExpiration else { return }
        pausedForBackgroundExpiration = false
        if let activeWaveID { launchPending(activeWaveID); finishIfIdle(activeWaveID) }
        wakeSettlementWaiters()
    }
    public func waitForBackgroundWorkSettlement() async {
        guard isActivelyLoading else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !isActivelyLoading { continuation.resume(); return }
                settlementWaiters[id] = continuation
            }
        } onCancel: { Task { @MainActor [weak self] in self?.resumeSettlementWaiter(id) } }
    }
    private func resumeSettlementWaiter(_ id: UUID) { settlementWaiters.removeValue(forKey: id)?.resume() }
    private func wakeSettlementWaiters() { guard !isActivelyLoading else { return }; let waiters = settlementWaiters.values; settlementWaiters.removeAll(); for waiter in waiters { waiter.resume() } }
    deinit { for waiter in settlementWaiters.values { waiter.resume() } }
    private func configure(_ keyword: String, sources: [NovelSource], start: Bool) {
        cancel(); query = keyword; displayedRawMode = rawMode; cards = []; lockedPosters = [:]; raw = []; mergeDirty = false; error = nil
        stateIndexByID = Dictionary(uniqueKeysWithValues: sources.enumerated().map { ($0.element.id, $0.offset) })
        states = sources.map { .init(source: $0) }
        active = start
        if start { startWave(onlyPending: true) }
    }
    func waitUntilExhaustedOrPaused() async {
        guard loading else { return }
        for await value in $loading.values where !value { break }
    }
    func candidates(for book: NovelBook) async throws -> [NovelBook] {
        try await candidates(from: cards, for: book)
    }
    func candidates(from cards: [NovelSearchCard], for book: NovelBook) async throws -> [NovelBook] {
        let groups = cards.map { NovelSearchBook(book: $0.primaryBook, candidates: $0.candidates, groupKey: $0.id) }
        return try await feature.rules.sourceCandidates(groups, for: book).map(\.book)
    }
    func observeCards(_ continuation: AsyncStream<[NovelSearchCard]>.Continuation) {
        let task = Task { @MainActor [weak self] in
            guard let self else { continuation.finish(); return }
            for await (cards, loading) in Publishers.CombineLatest($cards, $loading).receive(on: RunLoop.main).values {
                continuation.yield(cards)
                if !loading { break }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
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
        let waveID = UUID()
        activeWaveID = waveID; waveKeyword = query; inFlight = 0
        feature.web.setActive(true, owner: waveID, installationIDs: Set(requested.map { $0.source.id }), allowInteractive: false)
        loading = true
        DebugRuntime.log(.search, sub: "novel", event: "wave.start", level: .info, data: .object([
            "query": .string(waveKeyword),
            "sourceCount": .int(requested.count)
        ]))
        preparing = true
        pendingSources = requested
        let key = NovelSearchStore.Key(query: query, sources: feature.sources, rules: feature.searchPurifyRules)
        let restore = readCache
        readCache = false
        cacheKey = key
        running[waveID] = Task { [weak self, library = feature.library] in
            defer { self?.running[waveID] = nil }
            do {
                let snapshot = try await library.snapshot()
                guard let self, !closed, activeWaveID == waveID else { return }
                if restore {
                    do {
                        let cached = try await feature.searchStore.read(key)
                        guard !closed, activeWaveID == waveID else { return }
                        for (id, page) in cached {
                            guard let index = stateIndexByID[id] else { continue }
                            states[index].status = page.hasMore ? .loaded : .exhausted
                            states[index].page = page.next - 1
                            raw.append(contentsOf: page.books)
                        }
                        pendingSources.removeAll { cached[$0.source.id] != nil }
                        if !raw.isEmpty { mergeDirty = true; scheduleMerge(immediate: true) }
                    } catch { DebugRuntime.logError(.search, sub: "novel", event: "cache.read", error: error) }
                }
                guard !closed, activeWaveID == waveID else { return }
                preparing = false
                searchConcurrency = snapshot.preferences.searchConcurrency
                launchPending(waveID)
            } catch {
                guard let self, activeWaveID == waveID else { return }
                for candidate in pendingSources {
                    if let index = stateIndexByID[candidate.source.id] { states[index].status = .failed(error.localizedDescription) }
                }
                preparing = false
                pendingSources = []
                feature.web.setActive(false, owner: waveID)
                activeWaveID = nil; loading = false
                self.error = error.localizedDescription
                wakeSettlementWaiters()
            }
        }
    }
    private func launchPending(_ waveID: UUID) {
        guard !preparing else { return }
        while active, !pausedForBackgroundExpiration, activeWaveID == waveID, inFlight < searchConcurrency, !pendingSources.isEmpty {
            let candidate = pendingSources.removeFirst()
            guard let stateIndex = stateIndexByID[candidate.source.id] else { continue }
            let source = candidate.source, page = candidate.page + 1
            guard feature.acceptsForSearch(source) else { states[stateIndex].status = .cancelled; continue }
            states[stateIndex].status = .loading
            let keyword = waveKeyword, client = feature.sourcesClient, requestID = UUID()
            let key = cacheKey, refresh = refreshFirstPage && page == 1
            let previous = page == 1 ? [] : raw.filter { $0.installationId == source.id }
            inFlight += 1
            running[requestID] = Task { [weak self] in
                guard let self else { return }
                defer {
                    running[requestID] = nil
                    if activeWaveID == waveID {
                        inFlight -= 1
                        launchPending(waveID)
                    }
                }
                guard !closed, activeWaveID == waveID else { return }
                guard feature.acceptsForSearch(source) else { states[stateIndex].status = .cancelled; return }
                let result: Result<[NovelBook], Error>
                do {
                    result = .success(try await NovelWebBroker.$currentOwner.withValue(waveID) {
                        try await client.search(source, keyword: keyword, page: page)
                    })
                } catch { result = .failure(error) }
                var added: [NovelBook] = []
                if case .success(let incoming) = result, let key, feature.acceptsForSearch(source) {
                    var known = Set(previous.map(\.bookUrl))
                    added = incoming.filter { known.insert($0.bookUrl).inserted }
                    do {
                        try await feature.searchStore.write(key, source: source, page: page,
                            hasMore: !added.isEmpty, books: previous + added, refresh: refresh && activeWaveID == waveID)
                    } catch { DebugRuntime.logError(.search, sub: "novel", event: "cache.write", error: error) }
                }
                guard !closed, activeWaveID == waveID, let index = stateIndexByID[source.id] else { return }
                if case .failure(let error) = result, NovelError.isCancelled(error), feature.acceptsForSearch(source) {
                    states[index].status = .idle
                    if !pendingSources.contains(where: { $0.source.id == source.id }) {
                        pendingSources.insert(.init(source: source, page: page - 1, status: .idle), at: 0)
                    }
                    return
                }
                if pausedForBackgroundExpiration, case .failure(let error) = result,
                   error is URLError || (error as? RuntimeHTTPError)?.disconnected == true {
                    pendingSources.append(.init(source: source, page: page - 1, status: .idle))
                    states[index].status = .idle
                    return
                }
                if !feature.acceptsForSearch(states[index].source) { states[index].status = .cancelled }
                else {
                    switch result {
                    case .success:
                        raw.append(contentsOf: added); states[index].page = page; states[index].status = added.isEmpty ? .exhausted : .loaded
                        if !added.isEmpty { mergeDirty = true; mergePendingSources += 1; scheduleMerge(immediate: mergePendingSources >= Self.mergeBatchThreshold) }
                    case .failure(let failure): states[index].status = NovelError.isCancelled(failure) ? .cancelled : .failed(NovelError.describe(failure))
                    }
                }
            }
        }
        finishIfIdle(waveID)
    }
    private func finishIfIdle(_ waveID: UUID) {
        guard activeWaveID == waveID else { return }
        if !active {
            loading = false
            if inFlight == 0, mergeDirty { startMerge(for: waveID) }
            if !preparing, inFlight == 0, pendingSources.isEmpty, finishingWaveID != waveID {
                finishingWaveID = waveID
                Task { await finishWave(waveID) }
            }
            wakeSettlementWaiters()
            return
        }
        if !preparing, inFlight == 0, pendingSources.isEmpty, finishingWaveID != waveID {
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
        feature.web.setActive(false, owner: waveID)
        activeWaveID = nil; activeMergeID = nil; finishingWaveID = nil; loading = false; wakeSettlementWaiters()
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
                displayedRules = rules; displayedRawMode = mode; cards = result.cards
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
        if let activeWaveID { feature.web.setActive(false, owner: activeWaveID) }
        pausedForBackgroundExpiration = false; wakeSettlementWaiters()
        mergeDirty = mergeDirty || activeMergeID != nil || finishingWaveID != nil
        activeWaveID = nil; activeMergeID = nil; finishingWaveID = nil; loading = false; wakeSettlementWaiters(); active = false
        preparing = false
        pendingSources.removeAll()
        mergePendingSources = 0
        mergeDebounceTask?.cancel(); mergeDebounceTask = nil
        for index in states.indices { if states[index].status == .loading { states[index].status = .cancelled } }
    }
    public func close() async {
        closed = true; sourceObservation = nil; cancel()
        for task in Array(running.values) { await task.value }; running.removeAll()
    }
}
