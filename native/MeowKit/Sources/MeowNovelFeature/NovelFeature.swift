import Foundation
import Combine
import MeowStorage

@MainActor
public final class NovelFeature: ObservableObject {
    public let library: NovelLibrary
    public let sourcesConfig: NovelSourceConfiguration
    public let discovery: NovelDiscoverySession
    public let rules: NovelRuleProcessor
    public let sourcesClient: NovelSourceClient
    public let web: NovelWebBroker
    #if os(iOS)
    public lazy var images = NovelImageStore(sourcesClient: sourcesClient)
    #endif
    @Published public private(set) var local = NovelLibrarySnapshot()
    @Published public private(set) var sources: [NovelSource] = []
    @Published public var error: String?
    public private(set) var closed = false
    private var startup: Task<Void, Never>?
    private var sessions: [UUID: NovelReadingSession] = [:]
    private var searchSessions: [String: NovelSearchSession] = [:]
    private var searchSessionLRU: [String] = []
    private var progressSave: Task<Void, Never>?
    private var progressSaveToken: UUID?
    private var closing: Task<Void, Never>?
    let searchStore: NovelSearchStore
    public init(library: NovelLibrary, sources: NovelSourceConfiguration, rules: NovelRuleProcessor, runtime: NovelRuntime, cacheDatabase: SQLiteDatabase) {
        searchStore = NovelSearchStore(database: cacheDatabase)
        self.library = library; self.sourcesConfig = sources; self.rules = rules
        discovery = NovelDiscoverySession()
        sourcesClient = NovelSourceClient(runtime: runtime)
        web = NovelWebBroker(runtime: runtime)
        discovery.attach(feature: self)
        web.onError = { [weak self] in self?.error = $0 }
    }
    public func preloadLocal() async {
        do { try await searchStore.purge() } catch { self.error = error.localizedDescription }
        do { try await reloadLocal() } catch { self.error = error.localizedDescription }
        do { try await refreshSources() } catch { self.error = error.localizedDescription }
    }
    public func start() {
        guard startup == nil, !closed else { return }
        startup = Task { [weak self] in
            guard let self else { return }
            await web.start()
        }
    }
    public func reloadLocal() async throws {
        let pending = progressSave
        let before = local.entries
        await pending?.value
        var value = try await library.snapshot()
        guard !closed, !Task.isCancelled else { return }
        // A reader may have advanced while the SQLite snapshot was in flight.
        if pending != progressSave {
            let previous = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
            for entry in local.entries where entry.readAt != previous[entry.id]?.readAt {
                value.updateProgress(entry)
            }
        }
        local = value
    }
    public func refreshSources() async throws {
        let value = try await sourcesConfig.resolvedSources()
        try Task.checkCancellation(); guard !closed else { throw NovelError.closed }
        let next = value.sorted { $0.order == $1.order ? $0.id < $1.id : $0.order < $1.order }
        guard next != sources else { return }
        sources = next
        #if os(iOS)
        images.invalidate(activeSources: sources)
        #endif
        for session in sessions.values { session.sourcesChanged() }
    }
    public func source(for book: NovelBook) throws -> NovelSource {
        guard !closed else { throw NovelError.closed }
        guard let source = sources.first(where: { $0.id == book.installationId && $0.enabled }) else { throw NovelError.noSource }
        return source
    }
    func accepts(_ source: NovelSource) -> Bool {
        !closed && sources.contains { $0.id == source.id && $0.revision == source.revision && $0.enabled }
    }
    public func setShelf(_ book: NovelBook, present: Bool) async throws {
        await progressSave?.value
        try Task.checkCancellation(); guard !closed else { throw NovelError.closed }
        if let existing = NovelLibrary.find(in: local.entries, book: book, identity: "") {
            let outcome = try await library.setShelfEntry(existing.id, present: present)
            guard !closed else { return }
            local.applyShelf(existing.id, present: present, pruned: outcome.pruned, addedAt: outcome.addedAt)
            return
        }
        let key = try await rules.identity(book)
        try Task.checkCancellation(); guard !closed else { throw NovelError.closed }
        if let existing = NovelLibrary.find(in: local.entries, book: book, identity: key) {
            let outcome = try await library.setShelfEntry(existing.id, present: present)
            guard !closed else { return }
            local.applyShelf(existing.id, present: present, pruned: outcome.pruned, addedAt: outcome.addedAt)
        } else if present {
            let retained = try await library.retainEntry(book, identity: key, shelf: true)
            guard !closed else { return }
            local.applyRetained(retained.entry, removedConflictIDs: retained.removedConflictIDs)
        }
    }
    public func clearHistory() async throws {
        for session in sessions.values { session.cancelPendingPositionSave() }
        await progressSave?.value
        try await library.clearHistory()
        guard !closed else { return }
        local.applyClearHistory()
    }
    public func updateSettings(_ update: @escaping @Sendable (inout NovelReadingSettings) throws -> Void) async throws {
        let next = try await library.updateSettingsReturning(update)
        guard !closed else { return }
        local.settings = next
        for session in sessions.values { session.reprocess() }
    }
    public func saveSettings(_ settings: NovelReadingSettings) async throws {
        try await library.saveSettings(settings)
        guard !closed else { return }
        local.settings = settings
        for session in sessions.values { session.reprocess() }
    }
    public func saveRules(_ value: [NovelRule]) async throws {
        try await library.saveRules(value)
        guard !closed else { return }
        local.rules = value
        for session in sessions.values { session.reprocess() }
    }
    public var preferences: NovelPreferences { local.preferences }
    public var searchPurifyRules: [NovelSearchPurifyRule] { local.searchPurifyRules }

    public func savePreferences(_ value: NovelPreferences) async throws {
        try await library.savePreferences(value)
        local.preferences = value
    }
    public func saveSearchPurifyRules(_ rules: [NovelSearchPurifyRule]) async throws {
        try await library.saveSearchPurifyRules(rules)
        local.searchPurifyRules = rules
    }

    public func acceptsForSearch(_ source: NovelSource) -> Bool {
        !closed && sources.contains { $0.id == source.id && $0.revision == source.revision && $0.enabled && $0.enabledSearch }
    }
    public func probeSource(_ source: NovelSource) async throws -> NovelSourceDetection {
        guard !closed, sources.contains(where: { $0.id == source.id && $0.revision == source.revision && $0.errorCode != "CORRUPT_STORAGE" }) else { throw NovelError.noSource }
        let detection = try await sourcesClient.probe(source)
        let result = try await sourcesConfig.recordDetection(source, detection: detection)
        guard !closed else { return result.source.detection ?? detection }
        if let index = sources.firstIndex(where: { $0.id == result.source.id }) {
            if sources[index] != result.source {
                var next = sources
                next[index] = result.source
                sources = next
                if result.switchesChanged {
                    #if os(iOS)
                    images.invalidate(activeSources: sources)
                    #endif
                    for session in sessions.values { session.sourcesChanged() }
                }
            }
        } else {
            try await refreshSources()
        }
        return result.source.detection ?? detection
    }

    public func searchSession(forQuery query: String) async throws -> NovelSearchSession {
        let key = try await rules.cleanSearch(text: query, rules: searchPurifyRules)
        try Task.checkCancellation()
        guard !closed else { throw NovelError.closed }
        let session = searchSessions[key] ?? NovelSearchSession(feature: self)
        searchSessions[key] = session
        searchSessionLRU.removeAll { $0 == key }
        searchSessionLRU.append(key)
        session.prepare(key)
        await evictIdleSearchSessions()
        return session
    }
    public func clearSearchSession(_ session: NovelSearchSession) async {
        guard let key = searchSessions.first(where: { $0.value === session })?.key else { return }
        searchSessions[key] = nil
        searchSessionLRU.removeAll { $0 == key }
        await session.close()
    }

    private func evictIdleSearchSessions() async {
        var idle = searchSessionLRU.filter { searchSessions[$0]?.hasConsumers == false }
        while idle.count > 4 {
            let key = idle.removeFirst()
            guard let session = searchSessions.removeValue(forKey: key) else { continue }
            searchSessionLRU.removeAll { $0 == key }
            await session.close()
        }
    }

    public var hasPendingFlush: Bool { progressSave != nil || sessions.values.contains { $0.hasPendingFlush } }
    public var hasActiveBackgroundWork: Bool { searchSessions.values.contains { $0.isActivelyLoading } || sessions.values.contains { $0.hasActiveWork } || discovery.isActivelyLoading }
    public func waitForBackgroundWorkSettlement() async {
        await withTaskGroup(of: Void.self) { group in
            for session in searchSessions.values where session.isActivelyLoading { group.addTask { await session.waitForBackgroundWorkSettlement() } }
            for session in sessions.values where session.hasActiveWork { group.addTask { await session.waitForBackgroundWorkSettlement() } }
            let discovery = discovery
            if discovery.isActivelyLoading { group.addTask { await discovery.waitForBackgroundWorkSettlement() } }
        }
    }
    public func pauseForBackgroundExpiration() { for session in searchSessions.values where session.isActivelyLoading { session.pauseForBackgroundExpiration() } }
    public func resumeFromBackgroundExpiration() { for session in searchSessions.values { session.resumeFromBackgroundExpiration() } }
    public func pauseAutomaticReading() { for session in sessions.values { session.pauseAutomatic() } }
    func enqueueProgressSave(_ book: NovelBook, identity: String, anchor: NovelAnchor) -> Task<String, Error> {
        let previous = progressSave
        let write = Task { [library] in
            await previous?.value
            do {
                let recorded = try await library.record(book, identity: identity, anchor: anchor)
                local.updateProgress(recorded.entry, removedConflictIDs: recorded.removedConflictIDs)
                return recorded.entry.id
            } catch {
                self.error = "阅读进度保存失败：" + error.localizedDescription
                throw error
            }
        }
        let token = UUID()
        let save = Task { _ = await write.result }
        progressSave = save; progressSaveToken = token
        Task { [weak self] in
            await save.value
            guard self?.progressSaveToken == token else { return }
            self?.progressSave = nil; self?.progressSaveToken = nil
        }
        return write
    }

    public func makeReader(book: NovelBook, fallbackCover: NovelBook? = nil) -> NovelReadingSession {
        let session = NovelReadingSession(feature: self, book: book, fallbackCoverBook: fallbackCover)
        sessions[session.id] = session; return session
    }
    func releaseReader(_ session: NovelReadingSession) { sessions[session.id] = nil }
    public func flush() async {
        for session in sessions.values { await session.flush() }
        await progressSave?.value
    }
    public func close() async {
        if let closing { await closing.value; return }
        closed = true; startup?.cancel()
        let readers = Array(sessions.values), startup = startup, web = web, client = sourcesClient, rules = rules, library = library
        #if os(iOS)
        let imageStore = images
        #endif
        let task = Task {
            await web.close()
            await self.discovery.close()
            for session in readers { await session.close() }
            await self.progressSave?.value
            for session in self.searchSessions.values { await session.close() }
            self.searchSessions.removeAll(); self.searchSessionLRU.removeAll()
            await startup?.value
            #if os(iOS)
            await imageStore.close()
            #endif
            await rules.close()
            do { try await client.runtime.close() }
            catch { self.error = error.localizedDescription }
            await library.close()
        }
        closing = task; await task.value; sessions.removeAll()
    }
}
