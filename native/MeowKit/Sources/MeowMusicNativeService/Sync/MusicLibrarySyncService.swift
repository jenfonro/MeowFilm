// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowMusicPlatform
import MeowStorage
import MeowJSON

public actor MusicLibrarySyncService {
    private let dataDatabase: SQLiteDatabase
    private let engine: MusicLibrarySyncEngine
    private let accountSessions: MusicAccountSessionService
    private let scope: String
    private var events: [UUID: AsyncStream<MusicAutomaticLibrarySyncEvent>.Continuation] = [:]
    private struct ActiveRun {
        let id: UUID
        let task: Task<MusicLibrarySyncState, Error>
        let authorization: MusicQueueAuthorization
        let platforms: Set<MusicAccountPlatform>
    }
    private var activeRun: ActiveRun?
    private var closed = false
    public init(dataDatabase: SQLiteDatabase, songs: MusicSongService, accountSessions: MusicAccountSessionService,
                platformClient: MusicPlatformClient, matcher: MusicSongMatcher, scope: String = "device") {
        self.dataDatabase = dataDatabase
        self.accountSessions = accountSessions
        self.engine = .init(dataDatabase: dataDatabase, songs: songs, accountSessions: accountSessions, platformClient: platformClient, matcher: matcher, scope: scope)
        self.scope = scope
    }

    public func librarySyncState() throws -> MusicLibrarySyncState {
        try dataDatabase.readSync { db in
            let ledger = try MusicSyncStore.read(db, scope: scope)
            let intents = try db.queryOne("SELECT count(*) FROM music_collection_intents WHERE scope=? AND pending=1", [.text(scope)]) { try $0.integer(0) }!
            let references = try db.queryOne("SELECT count(*) FROM ios_music_network_references WHERE scope=? AND pending=1", [.text(scope)]) { try $0.integer(0) }!
            return .init(selections: ledger.selections, phase: ledger.phase, pending: intents + references + ledger.fences.count, unresolvedFences: ledger.fences.count, issues: ledger.issues)
        }
    }

    public func automaticLibrarySyncPreferences() throws -> MusicAutomaticLibrarySyncPreferences {
        try dataDatabase.readSync { try MusicSyncStore.read($0, scope: scope).automatic }
    }

    public func hasLocalContent(for kind: MusicLibrarySyncKind) throws -> Bool {
        try dataDatabase.readSync { db in
            switch kind {
            case .favorites:
                return try db.queryOne("SELECT EXISTS(SELECT 1 FROM music_collection_songs WHERE scope=? AND collection_id='favorites')", [.text(scope)]) { try $0.bool(0) } ?? false
            case .playlist:
                return try db.queryOne("SELECT EXISTS(SELECT 1 FROM music_collections WHERE scope=? AND kind='playlist' AND deleted=0) OR EXISTS(SELECT 1 FROM ios_music_network_references WHERE scope=? AND present=1)", [.text(scope), .text(scope)]) { try $0.bool(0) } ?? false
            }
        }
    }

    public func downloadLibrary(platform: MusicAccountPlatform) async throws -> MusicLibrarySyncState {
        guard !closed else { throw MusicServiceError.closed }
        let authorization = MusicQueueAuthorization()
        defer { authorization.revoke() }
        return try await engine.download(platform, authorization: authorization)
    }

    /// Pulls playlists and favourites into the local library without creating
    /// any remote mutation intent.
    public func downloadPlatformPlaylists(platform: MusicAccountPlatform) async throws {
        guard !closed else { throw MusicServiceError.closed }
        await cancelLibrarySync()
        guard activeRun == nil else { throw MusicServiceError.busy }
        let lease = MusicQueueAuthorization()
        let engine = self.engine
        let id = UUID()
        let task = Task {
            try await MusicDomainWork.run(id) { try await engine.downloadPlaylists(platform: platform, authorization: lease) }
        }
        activeRun = ActiveRun(id: id, task: task, authorization: lease, platforms: [platform])
        defer {
            lease.revoke()
            if activeRun?.id == id { activeRun = nil }
        }
        _ = try await task.value
        for observer in events.values { observer.yield(.refreshed) }
    }

    public func saveAutomaticLibrarySync(_ preferences: MusicAutomaticLibrarySyncPreferences, requestID: UUID,
                                         authorization: MusicQueueAuthorization) async throws -> MusicAutomaticLibrarySyncSaveResult {
        guard !closed else { throw MusicServiceError.closed }
        try authorization.check()
        guard Set(preferences.selections.map(\.platform)).count == preferences.selections.count,
              preferences.selections.allSatisfy({ !$0.kinds.isEmpty }) else { throw MusicServiceError.invalidRequest }
        await cancelLibrarySync()
        var bindings: [String: (accountID: String, scope: String)] = [:]
        for selection in preferences.selections {
            let account = try await accountSessions.acquireSession(platform: selection.platform)
            try authorization.check()
            guard let id = account.userID, let scope = account.scope else { throw MusicServiceError.authRequired }
            bindings[selection.platform.rawValue] = (id, scope)
        }
        let scope = self.scope
        let resolvedBindings = bindings
        let saved = try await dataDatabase.transaction { db in
            var ledger = try MusicSyncStore.read(db, scope: scope)
            guard ledger.automatic.revision == preferences.revision else { throw MusicServiceError.revisionConflict }
            ledger.automatic = .init(revision: preferences.revision + 1, selections: preferences.selections)
            ledger.bindings = resolvedBindings
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
            return ledger.automatic
        }
        if saved.selections.isEmpty {
            for observer in events.values { observer.yield(.refreshed) }
            return .init(preferences: saved, synchronization: Task {
                do { return .success(try self.librarySyncState()) }
                catch { return .failure(MusicServiceError.sanitized(error)) }
            })
        }
        let task = Task<Result<MusicLibrarySyncState, MusicServiceError>, Never> {
            do { return .success(try await self.synchronizeLibrary(.init(id: requestID, selections: saved.selections), authorization: authorization)) }
            catch { return .failure(MusicServiceError.sanitized(error)) }
        }
        return .init(preferences: saved, synchronization: task)
    }

    public func synchronizeLibrary(_ request: MusicLibrarySyncRequest, authorization: MusicQueueAuthorization = .init()) async throws -> MusicLibrarySyncState {
        guard !closed else { throw MusicServiceError.closed }
        if request.selections.isEmpty { return try librarySyncState() }
        guard activeRun == nil else { throw MusicServiceError.busy }
        guard Set(request.selections.map(\.platform)).count == request.selections.count,
              request.selections.allSatisfy({ !$0.kinds.isEmpty }) else { throw MusicServiceError.invalidRequest }
        try authorization.check()
        let lease = MusicQueueAuthorization(parent: authorization)
        let engine = self.engine
        let id = UUID()
        let task = Task {
            try await MusicDomainWork.run(id) { try await engine.sync(request, authorization: lease) }
        }
        activeRun = ActiveRun(id: id, task: task, authorization: lease, platforms: Set(request.selections.map(\.platform)))
        defer {
            if activeRun?.id == id { activeRun = nil }
        }
        let scope = self.scope
        do {
            let result = try await task.value
            for observer in events.values { observer.yield(.refreshed) }
            return result
        } catch {
            let failure = MusicServiceError.sanitized(error)
            try await dataDatabase.transaction { db in
                var ledger = try MusicSyncStore.read(db, scope: scope)
                ledger.phase = failure == .cancelled ? .cancelled : .blocked
                let code = failure.isAuthenticationFailure ? "authRequired" : failure == .targetChanged ? "accountChanged" : failure == .cancelled ? "cancelled" : "failed"
                ledger.issues.append(.init(code: code))
                try MusicSyncStore.save(db, scope: scope, ledger: ledger)
            }
            for observer in events.values { observer.yield(.refreshed) }
            throw error
        }
    }

    public func synchronizeAutomaticLibrary(_ request: MusicAutomaticLibrarySyncRequest) async throws -> MusicLibrarySyncState {
        let scope = self.scope
        let preferences = try await dataDatabase.read { try MusicSyncStore.read($0, scope: scope).automatic }
        if let revision = request.preferenceRevision, revision != preferences.revision { throw MusicServiceError.staleRevision }
        let bindings = try await dataDatabase.read { try MusicSyncStore.read($0, scope: scope).bindings }
        var runnable: [MusicLibrarySyncSelection] = []
        var skippedIssues: [MusicLibrarySyncIssue] = []
        for selection in preferences.selections {
            guard let binding = bindings[selection.platform.rawValue] else {
                skippedIssues.append(.init(platform: selection.platform, code: "verificationRequired"))
                continue
            }
            do {
                let account = try await accountSessions.acquireSession(platform: selection.platform)
                guard account.userID == binding.accountID, account.scope == binding.scope else {
                    skippedIssues.append(.init(platform: selection.platform, code: "accountChanged"))
                    continue
                }
                runnable.append(selection)
            } catch {
                let failure = MusicServiceError.sanitized(error)
                if failure == .cancelled || failure == .closed { throw error }
                let code = failure.isAuthenticationFailure ? "authRequired" : failure == .targetChanged ? "accountChanged" : "failed"
                skippedIssues.append(.init(platform: selection.platform, code: code))
            }
        }
        guard !runnable.isEmpty else {
            if !skippedIssues.isEmpty {
                let issuesToSave = skippedIssues
                try await dataDatabase.transaction { db in
                    var ledger = try MusicSyncStore.read(db, scope: scope)
                    ledger.selections = preferences.selections
                    ledger.phase = .blocked
                    ledger.issues = issuesToSave
                    try MusicSyncStore.save(db, scope: scope, ledger: ledger)
                }
                for observer in events.values { observer.yield(.refreshed) }
            }
            return try librarySyncState()
        }
        let result = try await synchronizeLibrary(.init(id: request.id, selections: runnable), authorization: request.authorization)
        if result.phase == .synced {
            try await dataDatabase.transaction { db in
                var ledger = try MusicSyncStore.read(db, scope: scope)
                let selections = ledger.automatic.selections.map {
                    var value = $0; value.overwriteFavorites = false; value.overwritePlaylists = false; return value
                }
                ledger.automatic = MusicAutomaticLibrarySyncPreferences(revision: ledger.automatic.revision, selections: selections)
                try MusicSyncStore.save(db, scope: scope, ledger: ledger)
            }
        }
        if !skippedIssues.isEmpty {
            let combined = result.issues + skippedIssues
            let nextPhase: MusicLibrarySyncState.Phase = result.phase == .blocked ? .blocked : .partial
            try await dataDatabase.transaction { db in
                var ledger = try MusicSyncStore.read(db, scope: scope)
                ledger.selections = preferences.selections
                ledger.phase = nextPhase
                ledger.issues = combined
                try MusicSyncStore.save(db, scope: scope, ledger: ledger)
            }
            for observer in events.values { observer.yield(.refreshed) }
            return .init(selections: preferences.selections, phase: nextPhase, pending: result.pending,
                unresolvedFences: result.unresolvedFences, issues: combined)
        }
        return result
    }

    public func replaceOfflineSyncPreferences(_ selections: [MusicLibrarySyncSelection]) async throws {
        await cancelLibrarySync()
        guard Set(selections.map(\.platform)).count == selections.count else { throw MusicServiceError.invalidRequest }
        let filtered = selections.filter { !$0.kinds.isEmpty }
        var resolvedBindings: [String: (accountID: String, scope: String)] = [:]
        for selection in filtered {
            do {
                let account = try await accountSessions.snapshot(platform: selection.platform)
                if let userID = account.userID, let accountScope = account.scope { resolvedBindings[selection.platform.rawValue] = (userID, accountScope) }
            } catch { }
        }
        let scope = self.scope
        let bindingsToSave = resolvedBindings
        try await dataDatabase.transaction { db in
            var ledger = try MusicSyncStore.read(db, scope: scope)
            ledger.automatic = .init(revision: ledger.automatic.revision + 1, selections: filtered)
            ledger.bindings = ledger.bindings.filter { key, _ in filtered.contains { $0.platform.rawValue == key } }
            for (key, value) in bindingsToSave {
                ledger.bindings[key] = value
            }
            ledger.phase = ledger.fences.isEmpty ? .idle : .blocked
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
        }
        for observer in events.values { observer.yield(.refreshed) }
    }

    public func automaticLibrarySyncEvents() -> AsyncStream<MusicAutomaticLibrarySyncEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            events[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }

    public func notifyLocalMutation() {
        for event in events.values { event.yield(.localMutation) }
    }

    private func removeObserver(_ id: UUID) { events.removeValue(forKey: id) }

    public func revoke(platform: MusicAccountPlatform) async {
        guard let run = activeRun, run.platforms.contains(platform) else { return }
        run.authorization.revoke()
        run.task.cancel()
        if !MusicDomainWork.runIDs.contains(run.id) { _ = await run.task.result }
        if activeRun?.id == run.id { activeRun = nil }
    }

    public func resetSyncAccount(platform: MusicAccountPlatform) async throws {
        await revoke(platform: platform)
        let scope = self.scope
        try await dataDatabase.transaction { db in
            var ledger = try MusicSyncStore.read(db, scope: scope)
            ledger.scopes.removeValue(forKey: platform.rawValue)
            ledger.bindings.removeValue(forKey: platform.rawValue)
            ledger.issues.removeAll { $0.platform == platform }
            ledger.phase = ledger.fences.contains { $0.platform != platform } ? .blocked : .idle
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
            try db.execute("DELETE FROM ios_music_sync_fences WHERE scope=? AND platform=?", [.text(scope), .text(platform.rawValue)])
            try db.execute("DELETE FROM music_collection_bindings WHERE scope=? AND platform=?", [.text(scope), .text(platform.rawValue)])
            try db.execute("DELETE FROM music_library_accounts WHERE scope=? AND platform=?", [.text(scope), .text(platform.rawValue)])
            try db.execute("UPDATE ios_music_network_references SET rel_account_id=NULL,rel_baseline=NULL,rel_relation_id=NULL,rel_locator=NULL WHERE scope=? AND platform=?", [.text(scope), .text(platform.rawValue)])
        }
    }

    public func cancelLibrarySync() async {
        guard let run = activeRun else { return }
        run.authorization.revoke()
        run.task.cancel()
        if !MusicDomainWork.runIDs.contains(run.id) { _ = await run.task.result }
        if activeRun?.id == run.id { activeRun = nil }
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        await cancelLibrarySync()
        for observer in events.values { observer.finish() }
        events.removeAll()
    }

    public func exportTransferFields() throws -> [String: Any] {
        let value = try automaticLibrarySyncPreferences()
        return Dictionary(uniqueKeysWithValues: MusicAccountPlatform.allCases.map { platform in
            let selection = value.selections.first { $0.platform == platform }
            return (platform.rawValue, ["favorites": selection?.favorites ?? false, "playlists": selection?.playlists ?? false])
        })
    }

    public func importTransferFields(_ fields: MeowJSON.JSONObject.Fields) async throws {
        guard !closed else { throw MusicServiceError.closed }
        let current = try automaticLibrarySyncPreferences()
        var selections = Dictionary(uniqueKeysWithValues: current.selections.map { ($0.platform, $0) })
        for platform in MusicAccountPlatform.allCases where fields[platform.rawValue] != nil {
            guard let value = fields[platform.rawValue] else { continue }
            if value is NSNull {
                selections.removeValue(forKey: platform)
                continue
            }
            guard let object = MeowJSON.JSONObject.dict(value),
                  let favorites = object.bool("favorites"), let playlists = object.bool("playlists") else {
                throw MusicServiceError.invalidRequest
            }
            if favorites || playlists {
                selections[platform] = .init(platform: platform, favorites: favorites, playlists: playlists)
            } else {
                selections.removeValue(forKey: platform)
            }
        }
        try await replaceOfflineSyncPreferences(MusicAccountPlatform.allCases.compactMap { selections[$0] })
    }
}
