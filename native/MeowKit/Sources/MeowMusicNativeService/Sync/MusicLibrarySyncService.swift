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
    private var active: Task<MusicLibrarySyncState, Error>?
    private var activeID: UUID?
    private var authorization: MusicQueueAuthorization?
    private var platforms = Set<MusicAccountPlatform>()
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
        try dataDatabase.transactionSync { db in
            var ledger = try MusicSyncStore.read(db, scope: scope)
            guard ledger.automatic.revision == preferences.revision else { throw MusicServiceError.revisionConflict }
            ledger.automatic = .init(revision: preferences.revision + 1, selections: preferences.selections)
            ledger.bindings = bindings
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
        }
        let saved = try automaticLibrarySyncPreferences()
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
        guard active == nil else { throw MusicServiceError.busy }
        guard Set(request.selections.map(\.platform)).count == request.selections.count,
              request.selections.allSatisfy({ !$0.kinds.isEmpty }) else { throw MusicServiceError.invalidRequest }
        try authorization.check()
        let lease = MusicQueueAuthorization(parent: authorization)
        let engine = self.engine
        let id = UUID()
        let task = Task {
            try await MusicDomainWork.run(id) { try await engine.sync(request, authorization: lease) }
        }
        activeID = id
        self.authorization = lease
        platforms = Set(request.selections.map(\.platform))
        active = task
        defer {
            active = nil
            activeID = nil
            self.authorization = nil
            platforms.removeAll()
        }
        do {
            let result = try await task.value
            for observer in events.values { observer.yield(.refreshed) }
            return result
        } catch {
            let failure = MusicServiceError.sanitized(error)
            try dataDatabase.transactionSync { db in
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
        let preferences = try automaticLibrarySyncPreferences()
        if let revision = request.preferenceRevision, revision != preferences.revision { throw MusicServiceError.staleRevision }
        let bindings = try dataDatabase.readSync { try MusicSyncStore.read($0, scope: scope).bindings }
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
                try dataDatabase.transactionSync { db in
                    var ledger = try MusicSyncStore.read(db, scope: scope)
                    ledger.selections = preferences.selections
                    ledger.phase = .blocked
                    ledger.issues = skippedIssues
                    try MusicSyncStore.save(db, scope: scope, ledger: ledger)
                }
                for observer in events.values { observer.yield(.refreshed) }
            }
            return try librarySyncState()
        }
        let result = try await synchronizeLibrary(.init(id: request.id, selections: runnable), authorization: request.authorization)
        if !skippedIssues.isEmpty {
            let combined = result.issues + skippedIssues
            let nextPhase: MusicLibrarySyncState.Phase = result.phase == .blocked ? .blocked : .partial
            try dataDatabase.transactionSync { db in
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
            if let account = try? await accountSessions.snapshot(platform: selection.platform),
               let userID = account.userID, let accountScope = account.scope {
                resolvedBindings[selection.platform.rawValue] = (userID, accountScope)
            }
        }
        try dataDatabase.transactionSync { db in
            var ledger = try MusicSyncStore.read(db, scope: scope)
            ledger.automatic = .init(revision: ledger.automatic.revision + 1, selections: filtered)
            ledger.bindings = ledger.bindings.filter { key, _ in filtered.contains { $0.platform.rawValue == key } }
            for (key, value) in resolvedBindings {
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
        guard platforms.contains(platform), let active else { return }
        authorization?.revoke()
        active.cancel()
        if let activeID, !MusicDomainWork.runIDs.contains(activeID) { _ = await active.result }
    }

    public func resetSyncAccount(platform: MusicAccountPlatform) async throws {
        await revoke(platform: platform)
        try dataDatabase.transactionSync { db in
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
        authorization?.revoke()
        if let active {
            active.cancel()
            if let activeID, !MusicDomainWork.runIDs.contains(activeID) { _ = await active.result }
        }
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
        let selections = MusicAccountPlatform.allCases.compactMap { platform -> MusicLibrarySyncSelection? in
            guard let value = MeowJSON.JSONObject.dict(fields[platform.rawValue]) else { return nil }
            let favorites = value.bool("favorites") ?? false
            let playlists = value.bool("playlists") ?? false
            return favorites || playlists ? .init(platform: platform, favorites: favorites, playlists: playlists) : nil
        }
        try await replaceOfflineSyncPreferences(selections)
    }
}
