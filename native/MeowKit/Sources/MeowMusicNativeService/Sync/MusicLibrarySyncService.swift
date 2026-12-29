// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowContracts
import MeowMusicPlatform
import MeowStorage
import MeowJSON

public actor MusicLibrarySyncService {
    private let dataDatabase: SQLiteDatabase
    private let engine: MusicLibrarySyncEngine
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
        self.engine = .init(dataDatabase: dataDatabase, songs: songs, accountSessions: accountSessions, platformClient: platformClient, matcher: matcher, scope: scope)
        self.scope = scope
    }


    public func librarySyncState() throws -> MusicLibrarySyncState {
        try dataDatabase.readSync { try MusicSyncStore.state($0, scope: scope) }
    }

    public func automaticLibrarySyncPreferences() throws -> MusicAutomaticLibrarySyncPreferences {
        try dataDatabase.readSync { try MusicSyncStore.read($0, scope: scope).automatic }
    }

    public func hasLocalContent(for kind: MusicLibrarySyncKind, platform: MusicAccountPlatform) throws -> Bool {
        try dataDatabase.readSync { try hasLocalContent($0, kind: kind, platform: platform) }
    }

    private func hasLocalContent(_ db: SQLiteConnection, kind: MusicLibrarySyncKind, platform: MusicAccountPlatform) throws -> Bool {
        switch kind {
        case .favorites:
            return try db.queryOne("SELECT EXISTS(SELECT 1 FROM music_collection_songs WHERE scope=? AND collection_id='favorites')", [.text(scope)]) { try $0.bool(0) }!
        case .playlist:
            return try db.queryOne("SELECT EXISTS(SELECT 1 FROM music_collections WHERE scope=? AND kind='playlist' AND deleted=0) OR EXISTS(SELECT 1 FROM ios_music_network_references WHERE scope=? AND platform=? AND present=1)", [.text(scope), .text(scope), .text(platform.rawValue)]) { try $0.bool(0) }!
        }
    }

    private func requireIdle() throws {
        guard !closed else { throw MusicServiceError.closed }
        guard activeRun == nil, previewRun == nil else { throw MusicServiceError.busy }
    }

    private struct PreviewRun {
        let id: UUID
        let platform: MusicAccountPlatform
        let task: Task<MusicSyncConfirmationPreview, Error>
        let authorization: MusicQueueAuthorization
    }
    private var previewRun: PreviewRun?

    private func preview(platform: MusicAccountPlatform, authorization: MusicQueueAuthorization,
                         operation: @escaping @Sendable (MusicQueueAuthorization) async throws -> MusicSyncConfirmationPreview) async throws -> MusicSyncConfirmationPreview {
        try requireIdle()
        let lease = MusicQueueAuthorization(parent: authorization)
        let id = UUID()
        let task = Task {
            try await MusicDomainWork.run(id) { try await operation(lease) }
        }
        previewRun = .init(id: id, platform: platform, task: task, authorization: lease)
        defer {
            lease.revoke()
            if previewRun?.id == id { previewRun = nil }
        }
        let result = try await task.value
        try lease.check()
        return result
    }

    public func prepareOverwritePreview(platform: MusicAccountPlatform, kind: MusicLibrarySyncKind,
                                        authorization: MusicQueueAuthorization = .init()) async throws -> MusicSyncConfirmationPreview {
        let state = try librarySyncState()
        guard !state.hasUnresolvedFences else { throw MusicServiceError.writeUnconfirmed }
        guard !state.selections.contains(where: { $0.platform == platform && $0.pushKinds.contains(kind) }),
              try hasLocalContent(for: kind, platform: platform) else { throw MusicServiceError.invalidRequest }
        return try await preview(platform: platform, authorization: authorization) { [engine] lease in
            try await engine.prepareOverwritePreview(platform: platform, kind: kind, authorization: lease)
        }
    }

    public func approveAndEnableOverwrite(_ preview: MusicSyncConfirmationPreview, ifRevision: Int,
                                          authorization: MusicQueueAuthorization = .init()) async throws -> MusicAutomaticLibrarySyncSaveResult {
        try requireIdle()
        guard preview.mode == .overwriteRemote, preview.kind != .all else { throw MusicServiceError.invalidRequest }
        let current = try automaticLibrarySyncPreferences()
        guard current.revision == ifRevision else { throw MusicServiceError.revisionConflict }
        let kind: MusicLibrarySyncKind = preview.kind == .favorites ? .favorites : .playlist
        var selections = current.selections.filter { $0.platform != preview.platform }
        var item = current.selections.first { $0.platform == preview.platform } ?? .init(platform: preview.platform)
        guard !item.pushKinds.contains(kind) else { throw MusicServiceError.revisionConflict }
        if kind == .favorites { item.favorites = true } else { item.playlists = true }
        selections.append(item)
        return try save(.init(revision: ifRevision, selections: selections), requestID: UUID(), authorization: authorization, preview: preview)
    }

    public func saveAutomaticLibrarySync(_ preferences: MusicAutomaticLibrarySyncPreferences, requestID: UUID,
                                         authorization: MusicQueueAuthorization) async throws -> MusicAutomaticLibrarySyncSaveResult {
        try authorization.check()
        await cancelLibrarySync()
        return try save(preferences, requestID: requestID, authorization: authorization, preview: nil)
    }

    private func save(_ preferences: MusicAutomaticLibrarySyncPreferences, requestID: UUID, authorization: MusicQueueAuthorization,
                      preview: MusicSyncConfirmationPreview?) throws -> MusicAutomaticLibrarySyncSaveResult {
        try requireIdle()
        try authorization.check()
        guard Set(preferences.selections.map(\.platform)).count == preferences.selections.count,
              preferences.selections.allSatisfy({ $0.hasAnyEnabled }) else { throw MusicServiceError.invalidRequest }
        let saved = try dataDatabase.transactionSync { db in
            var ledger = try MusicSyncStore.read(db, scope: scope)
            guard ledger.automatic.revision == preferences.revision else { throw MusicServiceError.revisionConflict }
            if let preview {
                guard ledger.fences.isEmpty else { throw MusicServiceError.writeUnconfirmed }
                let kind: MusicLibrarySyncKind = preview.kind == .favorites ? .favorites : .playlist
                guard try hasLocalContent(db, kind: kind, platform: preview.platform) else { throw MusicServiceError.confirmationExpired }
            }
            var selections: [MusicLibrarySyncSelection] = []
            for platform in MusicAccountPlatform.allCases {
                let old = ledger.automatic.selections.first { $0.platform == platform }
                guard let proposed = preferences.selections.first(where: { $0.platform == platform }) else {
                    ledger.revoke(platform)
                    ledger.bindings.removeValue(forKey: platform.rawValue)
                    continue
                }
                if let old, proposed.pushKinds == old.pushKinds {
                    selections.append(old)
                    continue
                }
                var row = MusicLibrarySyncSelection(platform: platform, favorites: proposed.favorites, playlists: proposed.playlists,
                                                    accountID: old?.accountID, accountScope: old?.accountScope)
                if ledger.confirmation?.platform == platform { ledger.confirmation = nil }
                if proposed.pushKinds.contains(where: { old?.pushKinds.contains($0) != true }) {
                    let binding = try validatedBinding(db, platform: platform)
                    row.accountID = binding.accountID
                    row.accountScope = binding.scope
                    if let preview, preview.platform == platform {
                        guard preview.accountID == binding.accountID, preview.accountScope == binding.scope else { throw MusicServiceError.confirmationExpired }
                        if preview.kind == .favorites { row.overwriteFavoritesDigest = preview.planDigest }
                        else { row.overwritePlaylistsDigest = preview.planDigest }
                    }
                    try bind(db, ledger: &ledger, platform: platform, binding: binding)
                }
                selections.append(row)
            }
            ledger.automatic = .init(revision: preferences.revision + 1, selections: selections)
            ledger.selections = selections
            if ledger.confirmation == nil && ledger.fences.isEmpty { ledger.phase = .idle; ledger.issues = [] }
            try authorization.check()
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
            return ledger.automatic
        }
        for observer in events.values { observer.yield(.refreshed) }
        // The durable preference, not the presenting page, owns this run.
        let run = start(.init(id: requestID, selections: saved.selections), trigger: .full, authorization: .init())
        return .init(preferences: saved, synchronization: Task {
            do { return .success(try await self.finish(run)) }
            catch { return .failure(MusicServiceError.sanitized(error)) }
        })
    }

    private typealias Binding = (accountID: String, scope: String)

    private func validatedBinding(_ db: SQLiteConnection, platform: MusicAccountPlatform) throws -> Binding {
        let row = try db.queryOne("SELECT profile_user_id,scope,validated_at_ms IS NOT NULL FROM music_accounts WHERE platform=?", [.text(platform.rawValue)]) {
            (try $0.optionalText(0), try $0.optionalText(1), try $0.bool(2))
        }
        guard let row, let id = row.0, let accountScope = row.1 else { throw MusicServiceError.authRequired }
        guard row.2 else { throw MusicServiceError.verificationRequired }
        let bound = try db.queryOne("SELECT account_id FROM music_library_accounts WHERE scope=? AND platform=?", [.text(scope), .text(platform.rawValue)]) { try $0.text(0) }
        guard bound == nil || bound == id else { throw MusicServiceError.accountRebindRequired }
        return (id, accountScope)
    }

    private func bind(_ db: SQLiteConnection, ledger: inout MusicSyncLedger, platform: MusicAccountPlatform, binding: Binding) throws {
        try MusicCollectionsStore.ensureFavorites(db, scope: scope)
        try db.upsert("music_library_accounts", columns: ["scope","platform","account_id"],
                      values: [.text(scope), .text(platform.rawValue), .text(binding.accountID)], key: ["scope","platform"])
        ledger.bindings[platform.rawValue] = binding
        ledger.scopes[platform.rawValue] = binding.scope
    }

    public func loadConfirmationPreview() async throws -> MusicSyncConfirmationPreview? {
        let state = try librarySyncState()
        guard let confirmation = state.confirmation else { return nil }
        let platform = confirmation.platform
        do {
            guard let row = state.selections.first(where: { $0.platform == platform }) else { throw MusicServiceError.confirmationExpired }
            return try await preview(platform: platform, authorization: .init()) { [engine] lease in
                try await engine.prepareDestructivePreview(confirmation, selection: row, authorization: lease)
            }
        } catch {
            let failure = MusicServiceError.sanitized(error)
            guard [.authRequired, .verificationRequired, .confirmationExpired, .accountRebindRequired, .targetChanged].contains(failure) else { throw error }
            try dataDatabase.transactionSync { db in
                var ledger = try MusicSyncStore.read(db, scope: scope)
                guard ledger.confirmation == confirmation else { return }
                ledger.confirmation = nil
                ledger.update(platform) { $0.approvedConfirmationToken = nil }
                ledger.issues = [.init(platform: platform, code: "confirmationExpired")]
                try MusicSyncStore.save(db, scope: scope, ledger: ledger)
            }
            throw MusicServiceError.confirmationExpired
        }
    }

    public func confirmSync(token: String) async throws -> MusicLibrarySyncState {
        try requireIdle()
        let selections = try dataDatabase.transactionSync { db in
            var ledger = try MusicSyncStore.read(db, scope: scope)
            guard let warning = ledger.confirmation, warning.token == token,
                  let row = ledger.automatic.selections.first(where: { $0.platform == warning.platform }),
                  row.accountID == warning.accountID, row.accountScope == warning.accountScope else { throw MusicServiceError.confirmationExpired }
            let binding = try validatedBinding(db, platform: warning.platform)
            guard binding.accountID == warning.accountID, binding.scope == warning.accountScope else { throw MusicServiceError.confirmationExpired }
            ledger.update(warning.platform) { $0.approvedConfirmationToken = token }
            ledger.confirmation = nil
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
            return ledger.automatic.selections
        }
        return try await finish(start(.init(selections: selections), trigger: .full, authorization: .init()))
    }

    private func start(_ request: MusicLibrarySyncRequest, trigger: MusicSyncTriggerScope, authorization: MusicQueueAuthorization) -> ActiveRun {
        let id = request.id
        let lease = MusicQueueAuthorization(parent: authorization)
        let task = Task { [engine] in
            try await MusicDomainWork.run(id) { try await engine.sync(request, trigger: trigger, authorization: lease) }
        }
        let run = ActiveRun(id: id, task: task, authorization: lease, platforms: Set(request.selections.map(\.platform)))
        activeRun = run
        return run
    }

    private func finish(_ run: ActiveRun) async throws -> MusicLibrarySyncState {
        defer {
            run.authorization.revoke()
            if activeRun?.id == run.id { activeRun = nil }
            for observer in events.values { observer.yield(.refreshed) }
        }
        return try await run.task.value
    }

    public func synchronizeLibrary(_ request: MusicLibrarySyncRequest, authorization: MusicQueueAuthorization = .init()) async throws -> MusicLibrarySyncState {
        try requireIdle()
        try authorization.check()
        if request.selections.isEmpty { return try librarySyncState() }
        return try await finish(start(request, trigger: .full, authorization: authorization))
    }

    public func synchronizeAutomaticLibrary(_ request: MusicAutomaticLibrarySyncRequest) async throws -> MusicLibrarySyncState {
        try requireIdle()
        try request.authorization.check()
        let ledger = try dataDatabase.readSync { try MusicSyncStore.read($0, scope: scope) }
        if let revision = request.preferenceRevision, revision != ledger.automatic.revision { throw MusicServiceError.staleRevision }
        if ledger.automatic.selections.isEmpty && ledger.fences.isEmpty { return try librarySyncState() }
        var trigger: MusicSyncTriggerScope = .full
        if request.reason == .localMutation {
            if let id = ledger.orderOnly { trigger = .orderOnly(id) }
            else if !ledger.relationshipPlatforms.isEmpty { trigger = .subscriptionsOnly(Set(ledger.relationshipPlatforms)) }
        }
        let sync = MusicLibrarySyncRequest(id: request.id, selections: ledger.automatic.selections)
        return try await finish(start(sync, trigger: trigger, authorization: request.authorization))
    }

    public func replaceOfflineSyncPreferences(_ selections: [MusicLibrarySyncSelection]) async throws -> Int {
        await cancelLibrarySync()
        try requireIdle()
        guard Set(selections.map(\.platform)).count == selections.count else { throw MusicServiceError.invalidRequest }
        let rejected = try dataDatabase.transactionSync { db -> Int in
            var ledger = try MusicSyncStore.read(db, scope: scope)
            var filtered: [MusicLibrarySyncSelection] = []
            var rejectedCount = 0
            let selectedPlatforms = Set(selections.map(\.platform))
            let selectedKeys = Set(selectedPlatforms.map(\.rawValue))
            for key in Array(ledger.bindings.keys) where !selectedKeys.contains(key) {
                ledger.bindings.removeValue(forKey: key)
            }
            for row in selections where row.hasAnyEnabled {
                let platform = row.platform
                let old = ledger.automatic.selections.first { $0.platform == platform }
                let newKinds = row.pushKinds.filter { old?.pushKinds.contains($0) != true }
                if newKinds.isEmpty, let old { filtered.append(old); continue }
                let binding: Binding
                do {
                    binding = try validatedBinding(db, platform: platform)
                } catch let failure as MusicServiceError where [.authRequired, .verificationRequired, .accountRebindRequired, .confirmationExpired].contains(failure) {
                    NSLog("Music offline sync disabled: %@ %@", platform.rawValue, failure.rawValue)
                    rejectedCount += newKinds.count
                    if let old { filtered.append(old) }
                    continue
                }
                var favorites = row.favorites, playlists = row.playlists
                for kind in newKinds {
                    if try hasLocalContent(db, kind: kind, platform: platform) {
                        if kind == .favorites { favorites = old?.favorites ?? false }
                        else { playlists = old?.playlists ?? false }
                        rejectedCount += 1
                    }
                }
                guard favorites || playlists else { continue }
                try bind(db, ledger: &ledger, platform: platform, binding: binding)
                filtered.append(.init(platform: platform, favorites: favorites, playlists: playlists, accountID: binding.accountID, accountScope: binding.scope))
            }
            ledger.automatic = .init(revision: ledger.automatic.revision + 1, selections: filtered)
            ledger.selections = filtered
            ledger.confirmation = nil
            ledger.issues = ledger.fences.map { .init(platform: $0.platform, collectionID: $0.localID, code: "unconfirmed") }
            ledger.phase = ledger.fences.isEmpty ? .idle : .blocked
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
            return rejectedCount
        }
        for observer in events.values { observer.yield(.refreshed) }
        return rejected
    }

    /// Pulls playlists and favourites into the local library without creating
    /// any remote mutation intent.
    public func downloadPlatformPlaylists(platform: MusicAccountPlatform) async throws {
        guard !closed else { throw MusicServiceError.closed }
        await cancelLibrarySync()
        try requireIdle()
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

    private func cancelPreview(_ platform: MusicAccountPlatform? = nil) async {
        guard let run = previewRun, platform == nil || platform == run.platform else { return }
        run.authorization.revoke()
        run.task.cancel()
        if !MusicDomainWork.runIDs.contains(run.id) { _ = await run.task.result }
        if previewRun?.id == run.id { previewRun = nil }
    }

    public func revoke(platform: MusicAccountPlatform) async {
        await cancelPreview(platform)
        guard let run = activeRun, run.platforms.contains(platform) else { return }
        run.authorization.revoke()
        run.task.cancel()
        if !MusicDomainWork.runIDs.contains(run.id) {
            _ = await run.task.result
            if activeRun?.id == run.id { activeRun = nil }
        }
    }

    public func resetSyncAccount(platform: MusicAccountPlatform) async throws {
        await revoke(platform: platform)
        try dataDatabase.transactionSync { db in
            try MusicSyncStore.resetAccount(db, scope: scope, platform: platform)
        }
        for observer in events.values { observer.yield(.refreshed) }
    }

    public func handleAccountTransition(platform: MusicAccountPlatform, reason: MusicAccountDrainReason) async throws {
        await revoke(platform: platform)
        try await engine.handleAccountTransition(platform: platform, reason: reason)
        for observer in events.values { observer.yield(.refreshed) }
    }

    public func cancelLibrarySync() async {
        await cancelPreview()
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

    public func importTransferFields(_ fields: MeowJSON.JSONObject.Fields) async throws -> SettingsTransferGroupResult {
        guard !closed else { throw MusicServiceError.closed }
        let current = try automaticLibrarySyncPreferences()
        var selections = Dictionary(uniqueKeysWithValues: current.selections.map { ($0.platform, $0) })
        var unadopted = 0
        for (name, value) in fields {
            guard let platform = MusicAccountPlatform(rawValue: name) else { unadopted += 1; continue }
            if value is NSNull {
                selections.removeValue(forKey: platform)
                continue
            }
            guard let object = MeowJSON.JSONObject.dict(value) else { unadopted += 1; continue }
            let old = selections[platform]
            var favorites = old?.favorites ?? false, playlists = old?.playlists ?? false
            if let raw = object["favorites"] {
                if let enabled = MeowJSON.JSONObject.bool(raw) { favorites = enabled }
                else { unadopted += 1 }
            }
            if let raw = object["playlists"] {
                if let enabled = MeowJSON.JSONObject.bool(raw) { playlists = enabled }
                else { unadopted += 1 }
            }
            if favorites || playlists {
                selections[platform] = .init(platform: platform, favorites: favorites, playlists: playlists,
                    accountID: old?.accountID, accountScope: old?.accountScope)
            } else {
                selections.removeValue(forKey: platform)
            }
        }
        let before = current.selections
        let rejected = try await replaceOfflineSyncPreferences(MusicAccountPlatform.allCases.compactMap { selections[$0] })
        unadopted += rejected
        let after = try automaticLibrarySyncPreferences().selections
        let touched = before != after
        return SettingsTransferGroupResult(domain: "music", group: "sync", applied: touched ? 1 : 0,
            unchanged: touched || unadopted > 0 ? 0 : 1, unadopted: unadopted, touched: touched)
    }
}
