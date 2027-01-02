// SPDX-License-Identifier: GPL-3.0-only
// Intent precedence and stable anchor merging adapted from iWebPlus collection.ts.
import Foundation
import MeowMusicPlatform
import MeowRuntime
import MeowStorage

public actor MusicLibrarySyncEngine {
    private let dataDatabase: SQLiteDatabase
    private let songs: MusicSongService
    private let adapter: MusicSyncAdapter
    private let matcher: MusicSongMatcher
    private let scope: String
    public init(dataDatabase: SQLiteDatabase, songs: MusicSongService, accountSessions: MusicAccountSessionService,
                platformClient: MusicPlatformClient, matcher: MusicSongMatcher, scope: String = "device") {
        self.dataDatabase = dataDatabase
        self.songs = songs
        self.adapter = .init(accountSessions: accountSessions, client: platformClient)
        self.matcher = matcher
        self.scope = scope
    }

    /// One-way playlist download (`OPT-13`): incrementally merges favorites,
    /// owned playlists, and subscribed network playlists in a single local
    /// transaction without deleting local rows, writing intents, or dispatching
    /// any remote sync.write mutation.
    public func downloadPlaylists(platform: MusicAccountPlatform, authorization: MusicQueueAuthorization) async throws -> MusicLibrarySyncState {
        try authorization.check()
        let account = try await self.account(platform)
        var snapshot = try await adapter.read(account, kinds: [.favorites, .playlist], authorization: authorization)
        let accountPlatform = account.platform
        let snapshotAccountID = snapshot.accountID
        var adopted = Set<String>()
        try dataDatabase.transactionSync { db in
            try authorization.check()
            try MusicCollectionsStore.ensureFavorites(db, scope: scope)
            let ledger = try MusicSyncStore.read(db, scope: scope)
            try db.upsert("music_library_accounts", columns: ["scope","platform","account_id"], values: [.text(scope), .text(platform.rawValue), .text(snapshotAccountID)], key: ["scope","platform"])
            try adopt(db, snapshot: &snapshot, ids: &adopted)
            let collections = snapshot.collections
            let subscriptions = snapshot.subscriptions
            let enabled = ledger.automatic.selections.first { $0.platform == platform }
            try db.execute("DELETE FROM music_sync_suppressed_remote_collections WHERE scope=? AND platform=? AND account_id=?", [.text(scope), .text(accountPlatform.rawValue), .text(snapshotAccountID)])
            for remote in collections where remote.kind == .favorites || remote.kind == .playlist {
                var remoteIDs: [String] = []
                var seen = Set<String>()
                for member in remote.members {
                    guard let song = member.song else { throw MusicServiceError.upstreamInvalid }
                    if seen.insert(song.songID).inserted { remoteIDs.append(song.songID) }
                }
                var collection: MusicCollection
                let index: Int
                if remote.kind == .favorites {
                    guard let favorites = try MusicCollectionsStore.collection(db, scope: scope, id: "favorites") else {
                        throw MusicServiceError.corruptStorage
                    }
                    collection = favorites
                    index = try Self.bindingIndex(db, scope: scope, collectionID: collection.id, platform: accountPlatform, accountID: snapshotAccountID, remoteID: remote.id)
                } else if let bound = try db.queryOne(
                    "SELECT collection_id,binding_index FROM music_collection_bindings WHERE scope=? AND platform=? AND account_id=? AND remote_id=?",
                    [.text(scope), .text(accountPlatform.rawValue), .text(snapshotAccountID), .text(remote.id)],
                    map: { (try $0.text(0), try $0.integer(1)) }
                ), let existing = try MusicCollectionsStore.collection(db, scope: scope, id: bound.0) {
                    collection = existing
                    index = bound.1
                } else {
                    collection = .init(id: "playlist:\(UUID().uuidString.lowercased())", title: remote.name)
                    try db.execute(
                        "INSERT INTO music_collections(scope,collection_id,position,name,kind) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM music_collections WHERE scope=?),?,'playlist')",
                        [.text(scope), .text(collection.id), .text(scope), .text(remote.name)]
                    )
                    try SyncOutboxWriter.recordUpsert(db, domain: "music_collection", entityKey: collection.id)
                    index = try Self.bindingIndex(db, scope: scope, collectionID: collection.id, platform: accountPlatform, accountID: snapshotAccountID, remoteID: remote.id)
                }
                let previous = collection
                let oldName = try db.queryOne(
                    "SELECT name FROM music_collection_bindings WHERE scope=? AND collection_id=? AND binding_index=?",
                    [.text(scope), .text(collection.id), .integer(index)]
                ) { try $0.optionalText(0) } ?? nil
                collection.order = Self.mergeOrder(collection.order, remoteIDs)
                for id in remoteIDs {
                    try db.execute("DELETE FROM music_collection_intents WHERE scope=? AND collection_id=? AND intent_key=? AND present=0", [.text(scope), .text(collection.id), .text(id)])
                }
                collection.deleted = false
                if !collection.renameConflict && oldName == collection.title, !remote.name.isEmpty { collection.title = remote.name }
                if collection != previous {
                    collection.revision += 1
                    try Self.saveMergedCollection(db, scope: scope, collection: collection)
                }
                try Self.saveBinding(db, scope: scope, collectionID: collection.id, index: index, platform: accountPlatform, accountID: snapshotAccountID, remote: remote, writable: enabled?.pushKinds.contains(remote.kind) == true)
            }
            let platformID = MusicPlatformID(accountPlatform: accountPlatform)
            for item in subscriptions {
                let reference = MusicNetworkPlaylistReference(platform: platformID, remoteID: item.remoteID, creator: item.creator)
                let id = MusicCollectionsStore.networkID(reference)
                try db.execute(
                    "INSERT INTO ios_music_network_references(scope,ref_id,position,platform,remote_id,name,creator,artwork,song_count,revision,present,pending,rel_account_id,rel_baseline,rel_relation_id) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM ios_music_network_references WHERE scope=?),?,?,?,?,?,?,1,1,0,?,1,?) ON CONFLICT(scope,ref_id) DO UPDATE SET name=excluded.name,creator=excluded.creator,artwork=excluded.artwork,song_count=excluded.song_count,present=1,pending=0,intent_account_id=NULL,intent_present=NULL,rel_account_id=excluded.rel_account_id,rel_baseline=1,rel_relation_id=excluded.rel_relation_id,revision=revision+CASE WHEN present=0 THEN 1 ELSE 0 END",
                    [.text(scope), .text(id), .text(scope), .text(accountPlatform.rawValue), .text(item.remoteID), .text(item.name), .text(item.creator), .text(item.artwork), .integer(item.count ?? 0), .text(snapshotAccountID), .text(item.relationID)]
                )
            }
        }
        try committed(adopted)
        let selection = MusicLibrarySyncSelection(platform: platform, favorites: true, playlists: true)
        return .init(selections: [selection], phase: .synced, issues: [])
    }


    func handleAccountTransition(platform: MusicAccountPlatform, reason: MusicAccountDrainReason) throws {
        if case .closing = reason { return }
        if case .credentialRefresh = reason { return }
        try dataDatabase.transactionSync { db in
            try MusicSyncStore.ensureState(db, scope: scope)
            let key: [SQLiteValue] = [.text(scope), .text(platform.rawValue)]
            if case let .signedIn(userID, _) = reason,
               let bound = try db.queryOne("SELECT account_id FROM music_library_accounts WHERE scope=? AND platform=?", key, map: { try $0.text(0) }),
               bound != userID {
                return try MusicSyncStore.resetAccount(db, scope: scope, platform: platform)
            }
            var ledger = try MusicSyncStore.read(db, scope: scope)
            ledger.revoke(platform)
            ledger.issues.removeAll { $0.platform == platform }
            if case let .signedIn(userID, newScope) = reason {
                try db.execute("UPDATE ios_music_sync_fences SET fence_scope=? WHERE scope=? AND platform=? AND account_id=?", [.text(newScope)] + key + [.text(userID)])
                ledger.update(platform) { $0.accountID = userID; $0.accountScope = newScope }
                if ledger.automatic.selections.contains(where: { $0.platform == platform }) {
                    ledger.bindings[platform.rawValue] = (userID, newScope)
                }
                ledger.scopes[platform.rawValue] = newScope
            }
            if ledger.fences.contains(where: { $0.platform == platform }) {
                ledger.issues.append(.init(platform: platform, code: ledger.fences.contains { $0.platform == platform && $0.mutation.action == .create } ? "createUnconfirmed" : "unconfirmed"))
            }
            ledger.phase = ledger.fences.isEmpty && ledger.confirmation == nil ? .idle : .blocked
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
        }
    }

    private func account(_ platform: MusicAccountPlatform, selection: MusicLibrarySyncSelection? = nil) async throws -> MusicAccountSnapshot {
        let current = try await adapter.accountSessions.acquireSession(platform: platform, requireValidated: true)
        guard let id = current.userID, let accountScope = current.scope else { throw MusicServiceError.authRequired }
        if let selection, selection.accountID != id || selection.accountScope != accountScope { throw MusicServiceError.confirmationExpired }
        let bound = try dataDatabase.readSync { db in
            if selection != nil {
                let automatic = try db.queryOne("SELECT account_id,binding_scope FROM ios_music_sync_auto_bindings WHERE scope=? AND platform=?", [.text(scope), .text(platform.rawValue)]) { (try $0.text(0), try $0.text(1)) }
                guard automatic?.0 == id, automatic?.1 == accountScope else { throw MusicServiceError.confirmationExpired }
            }
            return try db.queryOne("SELECT account_id FROM music_library_accounts WHERE scope=? AND platform=?", [.text(scope), .text(platform.rawValue)]) { try $0.text(0) }
        }
        guard bound == nil || bound == id else { throw MusicServiceError.accountRebindRequired }
        return current
    }

    private func resolve(_ relationships: [MusicSyncRelationshipTarget], account: MusicAccountSnapshot,
                         authorization: MusicQueueAuthorization) async throws -> [MusicSyncRelationshipTarget] {
        var result = relationships
        let pendingIndices = result.indices.filter { result[$0].before == nil }
        guard !pendingIndices.isEmpty else { return result }
        let adapter = self.adapter
        try await withThrowingTaskGroup(of: (Int, RuntimeValue).self) { group in
            var next = 0
            var inFlight = 0
            while next < pendingIndices.count || inFlight > 0 {
                while inFlight < 4 && next < pendingIndices.count {
                    try Task.checkCancellation()
                    let index = pendingIndices[next]
                    let row = result[index]
                    next += 1
                    inFlight += 1
                    group.addTask {
                        let target = try await adapter.call(account, "sync.target", ["id": .string(row.remoteID), "name": .string(row.title)], authorization: authorization)
                        guard target["id"].stringValue == row.remoteID else { throw MusicServiceError.targetChanged }
                        return (index, target)
                    }
                }
                if let (index, target) = try await group.next() {
                    inFlight -= 1
                    result[index].locator = target
                } else {
                    break
                }
            }
        }
        return result
    }

    private func overwritePlan(_ account: MusicAccountSnapshot, kind: MusicLibrarySyncKind, snapshot: MusicSyncSnapshot,
                               authorization: MusicQueueAuthorization) async throws -> OverwriteExecutionPlan {
        let scope = self.scope
        let platform = account.platform
        let (collections, subscriptions) = try await dataDatabase.read { connection in
            try SQLiteDatabase.readSnapshot(connection) { db in
                let targets = try MusicSyncPlan.targets(db, scope: scope, platform: platform, snapshot: snapshot, kinds: [kind], overwrite: true)
                let refs = kind == .playlist ? try MusicSyncPlan.relationships(db, scope: scope, platform: platform, snapshot: snapshot, overwrite: true) : []
                return (targets, refs)
            }
        }
        let resolved = try await resolve(subscriptions, account: account, authorization: authorization)
        try authorization.check()
        return try MusicSyncPlan.overwrite(platform: platform, accountScope: account.scope!, kind: kind, snapshot: snapshot, collections: collections, relationships: resolved)
    }

    func prepareOverwritePreview(platform: MusicAccountPlatform, kind: MusicLibrarySyncKind, authorization: MusicQueueAuthorization) async throws -> MusicSyncConfirmationPreview {
        let current = try await account(platform)
        let raw = try await adapter.read(current, kinds: kind == .favorites ? [.favorites] : [.favorites, .playlist], authorization: authorization)
        return try await overwritePlan(current, kind: kind, snapshot: raw, authorization: authorization).preview
    }

    func prepareDestructivePreview(_ confirmation: MusicLibrarySyncConfirmation, selection: MusicLibrarySyncSelection,
                                   authorization: MusicQueueAuthorization) async throws -> MusicSyncConfirmationPreview {
        let current = try await account(confirmation.platform, selection: selection)
        guard current.userID == confirmation.accountID, current.scope == confirmation.accountScope else { throw MusicServiceError.confirmationExpired }
        let raw = try await adapter.read(current, kinds: selection.pullKinds, authorization: authorization)
        return try dataDatabase.readSync { db in
            guard let (rebuilt, preview) = try MusicSyncPlan.warning(db, scope: scope, selection: selection, snapshot: raw),
                  rebuilt == confirmation else { throw MusicServiceError.confirmationExpired }
            return preview
        }
    }

    private struct Pull: Sendable {
        let selection: MusicLibrarySyncSelection
        let account: MusicAccountSnapshot
        var snapshot: MusicSyncSnapshot
    }

    private struct PlatformPullError: Error, Sendable {
        let platform: MusicAccountPlatform
        let underlying: Error
    }

    private static func issue(_ error: Error, platform: MusicAccountPlatform?) -> MusicLibrarySyncIssue {
        let failure = MusicServiceError.sanitized(error)
        let code: String
        switch failure {
        case .verificationRequired: code = "verificationRequired"
        case .confirmationExpired: code = "confirmationExpired"
        case .accountRebindRequired: code = "accountRebindRequired"
        case .pendingTargetDisabled: code = "pendingTargetDisabled"
        case .createUnconfirmed: code = "createUnconfirmed"
        case .deleteUnconfirmed: code = "deleteUnconfirmed"
        case .writeUnconfirmed: code = "unconfirmed"
        case .incompletePage: code = "incompletePage"
        case .authRequired: code = "authRequired"
        case .sessionExpired: code = "sessionExpired"
        case .cancelled, .staleAccess: code = "cancelled"
        default: code = failure.rawValue
        }
        return .init(platform: platform, code: code)
    }

    func sync(_ request: MusicLibrarySyncRequest, trigger: MusicSyncTriggerScope, authorization: MusicQueueAuthorization) async throws -> MusicLibrarySyncState {
        let initial = try dataDatabase.readSync { try MusicSyncStore.read($0, scope: scope) }
        let selections = MusicAccountPlatform.allCases.compactMap { platform in initial.automatic.selections.first { $0.platform == platform } }
        if selections.isEmpty && initial.fences.isEmpty { return try state() }
        guard selections.count == request.selections.count, selections.allSatisfy({ row in
            request.selections.contains { requested in
                requested.platform == row.platform && requested.pushKinds == row.pushKinds &&
                (requested.accountID == nil || requested.accountID == row.accountID) &&
                (requested.accountScope == nil || requested.accountScope == row.accountScope)
            }
        }) else { throw MusicServiceError.staleRevision }
        let overwrite = selections.first { $0.overwriteFavoritesDigest != nil || $0.overwritePlaylistsDigest != nil }
        var currentPlatform = overwrite?.platform
        var issues: [MusicLibrarySyncIssue] = []
        do {
            try authorization.check()
            try checkpoint(.pulling, issues: [])
            for fence in initial.fences {
                currentPlatform = fence.platform
                guard let selection = selections.first(where: { $0.platform == fence.platform }), selection.pushKinds.contains(fence.channel) else {
                    throw MusicServiceError.pendingTargetDisabled
                }
                let session = try await account(fence.platform, selection: selection)
                guard session.userID == fence.accountID, session.scope == fence.scope else { throw MusicServiceError.targetChanged }
                let readback = try await self.readback(fence, account: session, authorization: authorization)
                _ = try settle(fence, readback: readback, recovering: true)
                if fence.fromOverwrite { return try state() }
            }
            if let overwrite {
                currentPlatform = overwrite.platform
                let kind: MusicLibrarySyncKind = overwrite.overwriteFavoritesDigest == nil ? .playlist : .favorites
                let session = try await account(overwrite.platform, selection: overwrite)
                let kinds: [MusicLibrarySyncKind] = kind == .favorites ? [.favorites] : [.favorites, .playlist]
                let raw = try await adapter.read(session, kinds: kinds, authorization: authorization)
                let plan = try await overwritePlan(session, kind: kind, snapshot: raw, authorization: authorization)
                guard plan.preview.planDigest == (overwrite.overwriteFavoritesDigest ?? overwrite.overwritePlaylistsDigest) else { throw MusicServiceError.confirmationExpired }
                var channel = overwrite
                channel.playlists = kind == .playlist
                channel.favorites = kind == .favorites
                var pulls = [Pull(selection: channel, account: session, snapshot: raw)]
                try merge(&pulls, plan: plan, readFavorites: kind == .favorites || !overwrite.favorites, issues: &issues, authorization: authorization)
                var snapshot = pulls[0].snapshot
                try await push(plan.collections, relationships: plan.relationships, account: session, snapshot: &snapshot, overwrite: true, authorization: authorization, issues: &issues)
                try dataDatabase.transactionSync { db in
                    var ledger = try MusicSyncStore.read(db, scope: scope)
                    guard !ledger.fences.contains(where: { $0.platform == overwrite.platform }) else { throw MusicServiceError.revisionConflict }
                    try acknowledge(db, ledger: ledger, channel: kind)
                    ledger.update(overwrite.platform) { $0.overwriteFavoritesDigest = nil; $0.overwritePlaylistsDigest = nil }
                    try MusicSyncStore.save(db, scope: scope, ledger: ledger)
                }
            } else {
                var round: MusicSyncTriggerScope = initial.fences.isEmpty && initial.confirmation == nil ? trigger : .full
                if case .orderOnly(let id) = round {
                    if try await orderOnly(id, selections: selections, authorization: authorization) {
                        try checkpoint(.synced, issues: [], settled: initial.intentRevision)
                        return try state()
                    }
                    round = .full
                }
                var pullTargets: [(index: Int, selection: MusicLibrarySyncSelection, subscriptionsOnly: Bool)] = []
                for selection in selections {
                    let subscriptionsOnly: Bool
                    if case .subscriptionsOnly(let platforms) = round {
                        guard selection.playlists, platforms.contains(selection.platform) else { continue }
                        subscriptionsOnly = true
                    } else { subscriptionsOnly = false }
                    pullTargets.append((pullTargets.count, selection, subscriptionsOnly))
                }
                var indexedPulls: [(Int, Pull)] = []
                indexedPulls.reserveCapacity(pullTargets.count)
                if !pullTargets.isEmpty {
                    try Task.checkCancellation()
                    let adapter = self.adapter
                    do {
                        try await withThrowingTaskGroup(of: (Int, Pull).self) { group in
                            for target in pullTargets {
                                let index = target.index
                                let selection = target.selection
                                let subscriptionsOnly = target.subscriptionsOnly
                                group.addTask {
                                    do {
                                        try Task.checkCancellation()
                                        let session = try await self.account(selection.platform, selection: selection)
                                        let raw = try await adapter.read(session, kinds: selection.pullKinds, subscriptionsOnly: subscriptionsOnly, authorization: authorization)
                                        return (index, Pull(selection: selection, account: session, snapshot: raw))
                                    } catch {
                                        throw PlatformPullError(platform: selection.platform, underlying: error)
                                    }
                                }
                            }
                            for try await entry in group {
                                indexedPulls.append(entry)
                            }
                        }
                    } catch let pullError as PlatformPullError {
                        currentPlatform = pullError.platform
                        throw pullError.underlying
                    }
                }
                var pulls = indexedPulls.sorted { $0.0 < $1.0 }.map(\.1)
                try authorization.check()
                if round == .full {
                    try merge(&pulls, plan: nil, readFavorites: true, issues: &issues, authorization: authorization)
                    if try state().confirmation != nil { return try state() }
                } else {
                    try dataDatabase.transactionSync { db in
                        for pull in pulls { try mergeSubscriptions(db, pull: pull, overwrite: false) }
                    }
                }
                for pull in pulls {
                    let platform = pull.selection.platform
                    currentPlatform = platform
                    var snapshot = pull.snapshot
                    do {
                        let (targets, refs) = try dataDatabase.readSync { db in
                            let targets = round == .full ? try MusicSyncPlan.targets(db, scope: scope, platform: platform, snapshot: snapshot, kinds: pull.selection.pushKinds, overwrite: false) : []
                            let refs = pull.selection.playlists ? try MusicSyncPlan.relationships(db, scope: scope, platform: platform, snapshot: snapshot, overwrite: false) : []
                            return (targets, refs)
                        }
                        let resolved = try await resolve(refs, account: pull.account, authorization: authorization)
                        try await push(targets, relationships: resolved, account: pull.account, snapshot: &snapshot, overwrite: false, authorization: authorization, issues: &issues)
                    } catch {
                        try authorization.check()
                        issues.append(Self.issue(error, platform: platform))
                    }
                }
                if round == .full {
                    try dataDatabase.transactionSync { db in try acknowledge(db, ledger: MusicSyncStore.read(db, scope: scope)) }
                }
            }
            let unresolved = try state().unresolvedFences > 0
            let phase: MusicLibrarySyncState.Phase = unresolved ? .blocked : issues.isEmpty ? .synced : .partial
            try checkpoint(phase, issues: issues, settled: overwrite == nil && phase == .synced ? initial.intentRevision : nil)
        } catch {
            try dataDatabase.transactionSync { db in
                var ledger = try MusicSyncStore.read(db, scope: scope)
                if let overwrite {
                    ledger.abortOverwrite(overwrite.platform)
                }
                ledger.phase = overwrite == nil && !authorization.isActive && ledger.fences.isEmpty ? .cancelled : .blocked
                ledger.issues = issues + [Self.issue(error, platform: currentPlatform)]
                try MusicSyncStore.save(db, scope: scope, ledger: ledger)
            }
        }
        return try state()
    }

    private func state() throws -> MusicLibrarySyncState {
        try dataDatabase.readSync { try MusicSyncStore.state($0, scope: scope) }
    }

    private func checkpoint(_ phase: MusicLibrarySyncState.Phase, issues: [MusicLibrarySyncIssue], settled: Int? = nil) throws {
        try dataDatabase.transactionSync { db in
            var ledger = try MusicSyncStore.read(db, scope: scope)
            ledger.selections = ledger.automatic.selections
            ledger.phase = phase
            ledger.issues = issues
            if let settled {
                ledger.settledIntentRevision = max(ledger.settledIntentRevision, settled)
                if ledger.intentRevision == settled {
                    ledger.orderOnly = nil
                    ledger.relationshipPlatforms = []
                }
            }
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
        }
    }


    private func adopt(_ db: SQLiteConnection, snapshot: inout MusicSyncSnapshot, ids: inout Set<String>) throws {
        let metadata = try MusicPreferencesService.readMetadata(db, scope: scope)
        let members = snapshot.collections.flatMap(\.members)
        var rows: [MusicSong] = []
        while rows.count < members.count {
            let authoritative = members[rows.count].hasMetadata
            let batch = members[rows.count...].prefix { $0.hasMetadata == authoritative }
            let input = try batch.map { member in
                guard let song = member.song else { throw MusicServiceError.upstreamInvalid }
                return song
            }
            rows += try songs.adoptInTransaction(db, songs: input, authoritative: authoritative, durable: true, metadataPolicy: metadata)
        }
        var index = 0
        for i in snapshot.collections.indices {
            for j in snapshot.collections[i].members.indices {
                snapshot.collections[i].members[j].song = rows[index]
                ids.insert(rows[index].songID)
                index += 1
            }
        }
    }

    private func committed(_ ids: Set<String>) throws {
        if !ids.isEmpty { try dataDatabase.writeSync { try songs.didCommit($0, ids: ids) } }
        SyncOutboxWriter.notifyReady(domain: "music_collection")
    }

    private struct Incoming {
        let platform: MusicAccountPlatform
        let accountID: String
        let remote: MusicSyncCollection
        let binding: MusicSyncBinding?
        let writable: Bool
        var key: String { MusicWireCodec.canonicalStrings([platform.rawValue, accountID, remote.id]) }
        var songIDs: [String] {
            var seen = Set<String>()
            return remote.members.compactMap { $0.song?.songID }.filter { seen.insert($0).inserted }
        }
    }

    private func merge(_ pulls: inout [Pull], plan: OverwriteExecutionPlan?, readFavorites: Bool,
                       issues: inout [MusicLibrarySyncIssue], authorization: MusicQueueAuthorization) throws {
        var adopted = Set<String>()
        try dataDatabase.transactionSync { db in
            try authorization.check()
            var ledger = try MusicSyncStore.read(db, scope: scope)
            if plan == nil {
                for pull in pulls {
                    let platform = pull.selection.platform
                    guard let row = ledger.automatic.selections.first(where: { $0.platform == platform }),
                          row.accountID == pull.account.userID, row.accountScope == pull.account.scope else { throw MusicServiceError.targetChanged }
                    if let (warning, _) = try MusicSyncPlan.warning(db, scope: scope, selection: row, snapshot: pull.snapshot),
                       row.approvedConfirmationToken != warning.token {
                        ledger.update(platform) { $0.approvedConfirmationToken = nil }
                        ledger.confirmation = warning
                        ledger.phase = .blocked
                        ledger.issues = [.init(platform: platform, code: warning.code)]
                        try MusicSyncStore.save(db, scope: scope, ledger: ledger)
                        return
                    }
                }
                ledger.confirmation = nil
                for pull in pulls { ledger.update(pull.selection.platform) { $0.approvedConfirmationToken = nil } }
            }
            try MusicCollectionsStore.ensureFavorites(db, scope: scope)
            var incoming: [String: [Incoming]] = [:]
            var missing = Set<String>()
            for i in pulls.indices {
                let selection = pulls[i].selection
                let platform = selection.platform
                let accountID = pulls[i].snapshot.accountID
                let bindings = try MusicSyncBinding.read(db, scope: scope, platform: platform, accountID: accountID)
                let suppressed = Set(try db.query("SELECT remote_id FROM music_sync_suppressed_remote_collections WHERE scope=? AND platform=? AND account_id=?", [.text(scope), .text(platform.rawValue), .text(accountID)]) { try $0.text(0) })
                let directory = Set(pulls[i].snapshot.directoryIDs)
                let available = Set(pulls[i].snapshot.collections.map(\.id))
                for binding in bindings {
                    let favorites = binding.localID == "favorites"
                    guard favorites ? readFavorites : selection.playlists else { continue }
                    let key: [SQLiteValue] = [.text(scope), .text(binding.localID), .integer(binding.index)]
                    if !directory.contains(binding.remoteID) {
                        try db.execute("DELETE FROM music_collection_bindings WHERE scope=? AND collection_id=? AND binding_index=?", key)
                        if plan == nil && !favorites { missing.insert(binding.localID) }
                    } else if !available.contains(binding.remoteID) {
                        try db.execute("UPDATE music_collection_bindings SET writable=0 WHERE scope=? AND collection_id=? AND binding_index=?", key)
                        issues.append(.init(platform: platform, collectionID: binding.localID, code: "readOnly"))
                    }
                }
                let retained = Set(plan?.collections.compactMap { $0.delete ? nil : $0.remote?.id } ?? [])
                var subset = pulls[i].snapshot
                subset.collections.removeAll { remote in
                    if remote.kind == .favorites { return !readFavorites }
                    return suppressed.contains(remote.id) || (plan != nil && !retained.contains(remote.id))
                }
                try adopt(db, snapshot: &subset, ids: &adopted)
                for remote in subset.collections {
                    if let index = pulls[i].snapshot.collections.firstIndex(where: { $0.id == remote.id }) {
                        pulls[i].snapshot.collections[index] = remote
                    }
                    let binding = bindings.first { $0.remoteID == remote.id }
                    let localID: String
                    if let binding { localID = binding.localID }
                    else if remote.kind == .favorites { localID = "favorites" }
                    else {
                        localID = "playlist:\(UUID().uuidString.lowercased())"
                        try db.execute("INSERT INTO music_collections(scope,collection_id,position,name,kind) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM music_collections WHERE scope=?),?,'playlist')",
                                       [.text(scope), .text(localID), .text(scope), .text(remote.name)])
                        try db.execute("UPDATE music_library_state SET library_revision=library_revision+1 WHERE scope=?", [.text(scope)])
                        try SyncOutboxWriter.recordUpsert(db, domain: "music_collection", entityKey: localID)
                    }
                    incoming[localID, default: []].append(.init(platform: platform, accountID: accountID, remote: remote,
                        binding: binding, writable: selection.pushKinds.contains(remote.kind) && remote.writable))
                }
                if selection.playlists { try mergeSubscriptions(db, pull: pulls[i], overwrite: plan != nil) }
            }
            for id in missing {
                let key: [SQLiteValue] = [.text(scope), .text(id)]
                let remaining = try db.queryOne("SELECT 1 FROM music_collection_bindings WHERE scope=? AND collection_id=? LIMIT 1", key) { _ in true }
                if remaining == nil {
                    try db.execute("UPDATE music_collections SET deleted=1,revision=revision+1 WHERE scope=? AND collection_id=? AND deleted=0", key)
                    try db.execute("DELETE FROM music_collection_intents WHERE scope=? AND collection_id=?", key)
                    try db.execute("UPDATE music_library_state SET library_revision=library_revision+1 WHERE scope=?", [.text(scope)])
                    try SyncOutboxWriter.recordDelete(db, domain: "music_collection", entityKey: id)
                }
            }
            for (id, rows) in incoming {
                try mergeCollection(db, id: id, rows: rows, overwrite: plan != nil)
            }
            try authorization.check()
            ledger.phase = .pushing
            ledger.issues = issues
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
        }
        try committed(adopted)
    }

    private func mergeCollection(_ db: SQLiteConnection, id: String, rows: [Incoming], overwrite: Bool) throws {
        guard var local = try MusicCollectionsStore.collection(db, scope: scope, id: id) else { throw MusicServiceError.corruptStorage }
        let previous = local
        let key: [SQLiteValue] = [.text(scope), .text(id)]
        let merging = rows.filter { !$0.writable || !overwrite }
        if !local.deleted && !merging.isEmpty {
            var names = Set<String>()
            var firstImported = Set<String>()
            var removals: [String: Set<String>] = [:]
            var additions: [String: Set<String>] = [:]
            for row in merging {
                let actual = Set(row.songIDs)
                if row.binding == nil || (row.writable && row.binding?.writable == false) { firstImported.formUnion(actual) }
                guard row.writable else { continue }
                if let old = row.binding?.name, row.remote.canRename {
                    if old != previous.title { names.insert(previous.title) }
                    if old != row.remote.name { names.insert(row.remote.name) }
                }
                let baseline = Set(row.binding?.baseline.compactMap { row.binding?.map[$0] } ?? [])
                if row.binding?.writable == true {
                    for song in baseline.subtracting(actual) { removals[song, default: []].insert(row.key) }
                }
                for song in actual.subtracting(baseline) { additions[song, default: []].insert(row.key) }
            }
            if !local.renameConflict {
                if names.count > 1 { local.renameConflict = true }
                else if let name = names.first { local.title = name }
            }
            let intents = try db.query("SELECT intent_key,present,origin FROM music_collection_intents WHERE scope=? AND collection_id=? AND pending=1", key) {
                (try $0.text(0), try $0.bool(1), try $0.optionalText(2))
            }
            var excluded = Set<String>()
            var protected = Set<String>()
            for (song, present, origin) in intents {
                if !present && firstImported.contains(song) {
                    try db.execute("DELETE FROM music_collection_intents WHERE scope=? AND collection_id=? AND intent_key=?", key + [.text(song)])
                } else if !present { excluded.insert(song) }
                else if origin == "local" { protected.insert(song) }
            }
            for song in Set(removals.keys).union(additions.keys) where !protected.contains(song) && !excluded.contains(song) {
                let remove = removals[song] != nil && !firstImported.contains(song)
                if remove { excluded.insert(song) }
                let acks = remove ? removals[song] : additions[song]
                guard let acks else { continue }
                let intent = key + [.text(song)]
                try db.upsert("music_collection_intents", columns: ["scope","collection_id","intent_key","present","pending","origin"],
                              values: intent + [.bool(!remove), .bool(true), .text("remote")], key: ["scope","collection_id","intent_key"])
                try db.execute("DELETE FROM music_collection_intent_acks WHERE scope=? AND collection_id=? AND intent_key=?", intent)
                for (position, ack) in acks.sorted().enumerated() {
                    try db.execute("INSERT INTO music_collection_intent_acks(scope,collection_id,intent_key,position,ack_value) VALUES(?,?,?,?,?)", intent + [.integer(position), .text(ack)])
                }
            }
            local.order.removeAll { excluded.contains($0) }
            for row in merging {
                let imported = row.songIDs.filter { !excluded.contains($0) }
                local.order = local.manualOrder || !row.writable ? Self.mergeOrder(local.order, imported) : Self.mergeOrder(imported, local.order)
            }
            if previous != local {
                local.revision += 1
                try Self.saveMergedCollection(db, scope: scope, collection: local)
            }
        }
        for row in rows {
            let index = try Self.bindingIndex(db, scope: scope, collectionID: id, platform: row.platform, accountID: row.accountID, remoteID: row.remote.id)
            try Self.saveBinding(db, scope: scope, collectionID: id, index: index, platform: row.platform, accountID: row.accountID, remote: row.remote, writable: row.writable)
        }
    }

    private func mergeSubscriptions(_ db: SQLiteConnection, pull: Pull, overwrite: Bool) throws {
        let platform = pull.selection.platform
        let snapshot = pull.snapshot
        guard snapshot.includesSubscriptions else { throw MusicServiceError.pendingTargetDisabled }
        if !overwrite {
            for remote in snapshot.subscriptions {
                let reference = MusicNetworkPlaylistReference(platform: .init(accountPlatform: platform), remoteID: remote.remoteID)
                try db.execute("INSERT OR IGNORE INTO ios_music_network_references(scope,ref_id,position,platform,remote_id,name,creator,artwork,song_count) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM ios_music_network_references WHERE scope=?),?,?,?,?,?,?)",
                    [.text(scope), .text(MusicCollectionsStore.networkID(reference)), .text(scope), .text(platform.rawValue), .text(remote.remoteID), .text(remote.name), .text(remote.creator), .text(remote.artwork), .integer(remote.count ?? 0)])
            }
        }
        let rows = try db.query("SELECT ref_id,remote_id,present,rel_account_id,rel_baseline,rel_relation_id,intent_account_id,intent_present FROM ios_music_network_references WHERE scope=? AND platform=?", [.text(scope), .text(platform.rawValue)]) {
            (try $0.text(0), try $0.text(1), try $0.bool(2), try $0.optionalText(3), try $0.optionalBool(4), try $0.optionalText(5), try $0.optionalText(6), try $0.optionalBool(7))
        }
        for row in rows {
            let remote = snapshot.subscriptions.first { $0.remoteID == row.1 }
            let accountID = snapshot.accountID
            guard row.3 == nil || row.3 == accountID, row.6 == nil || row.6 == accountID else { throw MusicServiceError.targetChanged }
            var present = row.2
            if !overwrite {
                if row.6 == accountID, let intent = row.7 {
                    present = intent
                    if !intent, let remote, remote.relationID != row.5 { throw MusicServiceError.targetChanged }
                } else if row.4 == true { present = remote != nil }
                else { present = present || remote != nil }
            }
            let pending = (!overwrite || row.6 == accountID) && present != (remote != nil)
            let key: [SQLiteValue] = [.text(scope), .text(row.0)]
            if !present && remote == nil {
                try db.execute("DELETE FROM ios_music_network_references WHERE scope=? AND ref_id=?", key)
            } else {
                try db.execute("UPDATE ios_music_network_references SET present=?,revision=revision+?,pending=?,intent_account_id=?,intent_present=?,rel_account_id=?,rel_baseline=?,rel_relation_id=? WHERE scope=? AND ref_id=?",
                    [.bool(present), .integer(present == row.2 ? 0 : 1), .bool(pending), .optional(pending ? accountID : nil), pending ? .bool(present) : .null,
                     .text(accountID), .bool(remote != nil), .optional(remote?.relationID)] + key)
            }
        }
    }

    private static func saveMergedCollection(_ db: SQLiteConnection, scope: String, collection: MusicCollection) throws {
        try db.execute("UPDATE music_collections SET name=?,revision=?,deleted=?,rename_conflict=? WHERE scope=? AND collection_id=?",
            [.text(collection.title), .integer(collection.revision), .bool(collection.deleted), .bool(collection.renameConflict), .text(scope), .text(collection.id)])
        try db.execute("DELETE FROM music_collection_songs WHERE scope=? AND collection_id=?", [.text(scope), .text(collection.id)])
        for (position, id) in collection.order.enumerated() {
            try db.execute("INSERT INTO music_collection_songs(scope,collection_id,position,song_id) VALUES(?,?,?,?)", [.text(scope), .text(collection.id), .integer(position), .text(id)])
        }
        try db.execute("UPDATE music_library_state SET library_revision=library_revision+1 WHERE scope=?", [.text(scope)])
        if collection.deleted {
            try SyncOutboxWriter.recordDelete(db, domain: "music_collection", entityKey: collection.id)
        } else {
            try SyncOutboxWriter.recordUpsert(db, domain: "music_collection", entityKey: collection.id)
        }
    }

    private static func bindingIndex(_ db: SQLiteConnection, scope: String, collectionID: String, platform: MusicAccountPlatform, accountID: String, remoteID: String) throws -> Int {
        if let index = try db.queryOne("SELECT binding_index FROM music_collection_bindings WHERE scope=? AND collection_id=? AND platform=? AND account_id=? AND remote_id=?",
            [.text(scope), .text(collectionID), .text(platform.rawValue), .text(accountID), .text(remoteID)], map: { try $0.integer(0) }) { return index }
        return try db.queryOne("SELECT coalesce(max(binding_index)+1,0) FROM music_collection_bindings WHERE scope=? AND collection_id=?", [.text(scope), .text(collectionID)]) { try $0.integer(0) }!
    }

    private static func saveBinding(_ db: SQLiteConnection, scope: String, collectionID: String, index: Int, platform: MusicAccountPlatform, accountID: String, remote: MusicSyncCollection, writable: Bool? = nil) throws {
        try db.upsert("music_collection_bindings", columns: ["scope", "collection_id", "binding_index", "platform", "account_id", "remote_id", "writable", "name", "system_default"],
            values: [.text(scope), .text(collectionID), .integer(index), .text(platform.rawValue), .text(accountID), .text(remote.id), .bool(writable ?? remote.writable), .text(remote.name), .bool(remote.systemDefault)], key: ["scope", "collection_id", "binding_index"])
        try db.execute("DELETE FROM music_collection_binding_baseline WHERE scope=? AND collection_id=? AND binding_index=?", [.text(scope), .text(collectionID), .integer(index)])
        try db.execute("DELETE FROM music_collection_binding_map WHERE scope=? AND collection_id=? AND binding_index=?", [.text(scope), .text(collectionID), .integer(index)])
        for (position, member) in remote.members.enumerated() {
            guard let song = member.song else { throw MusicServiceError.upstreamInvalid }
            try db.execute("INSERT INTO music_collection_binding_baseline(scope,collection_id,binding_index,position,native_id) VALUES(?,?,?,?,?)",
                [.text(scope), .text(collectionID), .integer(index), .integer(position), .text(member.occurrenceID)])
            try db.upsert("music_collection_binding_map", columns: ["scope", "collection_id", "binding_index", "song_id", "remote_entry_id"],
                values: [.text(scope), .text(collectionID), .integer(index), .text(song.songID), .text(member.occurrenceID)], key: ["scope", "collection_id", "binding_index", "remote_entry_id"])
        }
    }


    private func orderOnly(_ id: String, selections: [MusicLibrarySyncSelection], authorization: MusicQueueAuthorization) async throws -> Bool {
        guard let local = try dataDatabase.readSync({ try MusicCollectionsStore.collection($0, scope: scope, id: id) }),
              !local.deleted, let kind = MusicLibrarySyncKind(rawValue: local.kind) else { return false }
        for row in selections where row.platform != .qq && row.pushKinds.contains(kind) {
            guard let accountID = row.accountID else { throw MusicServiceError.authRequired }
            let binding = try dataDatabase.readSync { db in
                try MusicSyncBinding.read(db, scope: scope, platform: row.platform, accountID: accountID).first { $0.localID == id && $0.writable }
            }
            guard let binding else { continue }
            let session = try await account(row.platform, selection: row)
            var snapshot = try await adapter.read(session, kinds: [kind], collectionID: binding.remoteID, authorization: authorization)
            guard let remote = snapshot.collections.first(where: { $0.id == binding.remoteID }), remote.canOrder,
                  remote.members.map(\.occurrenceID) == binding.baseline, remote.name == binding.name else { return false }
            let groups = Dictionary(grouping: remote.members) { binding.map[$0.occurrenceID] }
            let desired = local.order.flatMap { groups[$0] ?? [] }
            guard desired.count == remote.members.count else { return false }
            if desired.map(\.occurrenceID) == binding.baseline { continue }
            let mutation = MusicSyncMutation(action: .order, collectionID: remote.id, before: remote, members: desired)
            _ = try await dispatch(mutation, localID: id, revision: local.revision, account: session, snapshot: &snapshot,
                                   overwrite: false, authorization: authorization)
        }
        return true
    }

    private func push(_ targets: [MusicSyncCollectionTarget], relationships: [MusicSyncRelationshipTarget],
                      account: MusicAccountSnapshot, snapshot: inout MusicSyncSnapshot, overwrite: Bool,
                      authorization: MusicQueueAuthorization, issues: inout [MusicLibrarySyncIssue]) async throws {
        for target in targets {
            try authorization.check()
            var remoteID = target.remote?.id
            if remoteID == nil {
                let create = MusicSyncMutation(action: .create, name: target.title, directoryRevision: snapshot.revision)
                remoteID = try await dispatch(create, localID: target.localID, revision: target.revision, account: account,
                                              snapshot: &snapshot, overwrite: overwrite, authorization: authorization)
            }
            guard let id = remoteID, var remote = snapshot.collections.first(where: { $0.id == id }) else { throw MusicServiceError.targetChanged }
            if target.remote == nil && !remote.members.isEmpty { throw MusicServiceError.revisionConflict }
            if target.delete {
                _ = try await dispatch(.init(action: .delete, collectionID: id, before: remote), localID: target.localID, revision: target.revision,
                                       account: account, snapshot: &snapshot, overwrite: overwrite, authorization: authorization)
                continue
            }
            if target.rename {
                _ = try await dispatch(.init(action: .rename, collectionID: id, name: target.title, before: remote), localID: target.localID,
                                       revision: target.revision, account: account, snapshot: &snapshot, overwrite: overwrite, authorization: authorization)
                guard let fresh = snapshot.collections.first(where: { $0.id == id }) else { throw MusicServiceError.targetChanged }
                remote = fresh
            }
            let desired = target.desired.map(\.nativeID)
            let wanted = Set(desired), present = Set(remote.members.map(\.nativeID))
            let removals = Self.uniqueMembers(remote.members.filter { !wanted.contains($0.nativeID) })
            let additions = Self.uniqueMembers(target.desired.filter { !present.contains($0.nativeID) })
            let limit = account.platform == .netease && remote.kind == .favorites ? 1 : 100
            let changes: [(MusicSyncMutation.Action, [MusicSyncMember])] = [(.remove, removals), (.add, additions)]
            for (action, members) in changes {
                for start in stride(from: 0, to: members.count, by: limit) {
                    let batch = Array(members[start..<min(start + limit, members.count)])
                    let mutation = MusicSyncMutation(action: action, collectionID: id, before: remote, members: batch)
                    _ = try await dispatch(mutation, localID: target.localID, revision: target.revision, account: account, snapshot: &snapshot,
                                           overwrite: overwrite, authorization: authorization)
                    guard let fresh = snapshot.collections.first(where: { $0.id == id }) else { throw MusicServiceError.targetChanged }
                    remote = fresh
                }
            }
            if remote.members.map(\.nativeID) != desired {
                guard remote.canOrder else {
                    issues.append(.init(platform: account.platform, collectionID: target.localID, code: "orderUnsupported"))
                    continue
                }
                var byID = Dictionary(grouping: remote.members, by: \.nativeID)
                let ordered = try desired.map { native -> MusicSyncMember in
                    guard byID[native]?.isEmpty == false else { throw MusicServiceError.revisionConflict }
                    return byID[native]!.removeFirst()
                }
                let mutation = MusicSyncMutation(action: .order, collectionID: id, before: remote, members: ordered)
                _ = try await dispatch(mutation, localID: target.localID, revision: target.revision, account: account, snapshot: &snapshot,
                                       overwrite: overwrite, authorization: authorization)
            }
        }
        for item in relationships {
            var mutation = MusicSyncMutation(action: item.before == nil ? .subscribe : .unsubscribe, collectionID: item.remoteID,
                                             name: item.before == nil ? item.title : nil, beforeSubscription: item.before, directoryRevision: snapshot.revision)
            mutation.subscriptionTarget = item.locator
            _ = try await dispatch(mutation, localID: item.localID, revision: item.revision, account: account, snapshot: &snapshot,
                                   overwrite: overwrite, authorization: authorization)
        }
    }

    private func dispatch(_ mutation: MusicSyncMutation, localID: String, revision: Int, account: MusicAccountSnapshot,
                          snapshot: inout MusicSyncSnapshot, overwrite: Bool, authorization: MusicQueueAuthorization) async throws -> String {
        try authorization.check()
        try await adapter.accountSessions.check(account)
        var fence = try dataDatabase.transactionSync { db in
            try authorization.check()
            let value = MusicSyncFence(index: try MusicSyncStore.nextFenceIndex(db, scope: scope), platform: account.platform,
                accountID: snapshot.accountID, scope: account.scope!, localID: localID, localRevision: revision, mutation: mutation,
                directoryIDs: mutation.action == .create ? snapshot.directoryIDs : [], fromOverwrite: overwrite)
            try MusicSyncStore.saveFence(db, scope: scope, fence: value)
            return value
        }
        let result = await adapter.write(account, mutation: mutation, snapshot: snapshot, authorization: authorization)
        switch result {
        case .notDispatched(let failure), .rejected(let failure):
            try dataDatabase.transactionSync { try MusicSyncStore.removeFence($0, scope: scope, index: fence.index) }
            throw failure
        case .acknowledged(let id, let name, let dirID):
            if Self.canSettleDirectly(platform: account.platform, action: mutation.action,
                                      acknowledgedID: id, acknowledgedDirID: dirID) {
                return try settleConfirmed(fence, acknowledgedID: id, acknowledgedName: name,
                                           acknowledgedDirID: dirID, snapshot: &snapshot)
            }
            if mutation.action == .create {
                fence.acknowledgedID = id
                fence.acknowledgedName = name
                try dataDatabase.transactionSync { try MusicSyncStore.saveFence($0, scope: scope, fence: fence) }
            }
        case .unconfirmed: break
        }
        let fresh = try await readback(fence, account: account, authorization: authorization)
        let settled = try settle(fence, readback: fresh, recovering: false)
        let id = mutation.action == .create ? fence.acknowledgedID! : mutation.collectionID!
        snapshot.patch(settled, collectionID: mutation.action.isSubscription ? nil : id)
        return id
    }

    private static func canSettleDirectly(platform: MusicAccountPlatform, action: MusicSyncMutation.Action,
                                          acknowledgedID: String?, acknowledgedDirID: String?) -> Bool {
        if action.isSubscription {
            // KuGou subscribe allocates a server listId without returning it in sync.write,
            // so retain subscriptionsOnly readback to capture rel_relation_id and locator.listId.
            return !(platform == .kugou && action == .subscribe)
        }
        switch platform {
        case .netease:
            return action != .create || acknowledgedID?.isEmpty == false
        case .qq:
            if action == .create {
                return acknowledgedID?.isEmpty == false && acknowledgedDirID?.isEmpty == false
            }
            return true
        case .kugou:
            return false
        }
    }

    private static func updatingObject(_ value: RuntimeValue?, _ transform: (inout RuntimeObject) -> Void) -> RuntimeValue {
        var object: RuntimeObject
        if case .object(let existing)? = value { object = existing }
        else { object = [:] }
        transform(&object)
        return .object(object)
    }

    private static func rawMemberValues(_ members: [MusicSyncMember]) -> RuntimeValue {
        .array(members.map { .object(["id": .string($0.nativeID), "key": .string($0.occurrenceID), "sort": .null]) })
    }

    private func settleConfirmed(_ fence: MusicSyncFence, acknowledgedID: String?, acknowledgedName: String?,
                                 acknowledgedDirID: String?, snapshot: inout MusicSyncSnapshot) throws -> String {
        guard snapshot.accountID == fence.accountID else { throw MusicServiceError.targetChanged }
        let mutation = fence.mutation
        guard let target = mutation.action == .create ? acknowledgedID : mutation.collectionID, !target.isEmpty else {
            throw mutation.action == .create ? MusicServiceError.createUnconfirmed : MusicServiceError.writeUnconfirmed
        }
        if mutation.action == .create, fence.directoryIDs.contains(target) {
            throw MusicServiceError.createUnconfirmed
        }

        var nextSnapshot = snapshot
        var updatedCollection: MusicSyncCollection?
        var nextSubscription: MusicSyncSubscription?

        if mutation.action.isSubscription {
            if mutation.action == .subscribe {
                let relationID = mutation.subscriptionTarget?[music: "relationId"].stringValue ?? target
                let subName = mutation.name ?? mutation.subscriptionTarget?[music: "name"].musicText ?? ""
                let subCreator = mutation.subscriptionTarget?[music: "creator"].musicText ?? ""
                let subCover = mutation.subscriptionTarget?[music: "cover"].musicText ?? ""
                let subCount = mutation.subscriptionTarget?[music: "count"].intValue
                let sub = MusicSyncSubscription(
                    remoteID: target, relationID: relationID, name: subName,
                    creator: subCreator, artwork: subCover, count: subCount
                )
                nextSubscription = sub
                nextSnapshot.subscriptions.removeAll { $0.remoteID == target }
                nextSnapshot.subscriptions.append(sub)
                let rawSub = Self.updatingObject(mutation.subscriptionTarget) {
                    $0["id"] = .string(target)
                    $0["remoteId"] = .string(target)
                    $0["relationId"] = .string(relationID)
                    $0["name"] = .string(subName)
                    $0["cover"] = .string(subCover)
                    if let subCount { $0["count"] = .number(Double(subCount)) }
                }
                nextSnapshot.rawSubscriptions.removeAll { $0[music: "remoteId"].musicText == target }
                nextSnapshot.rawSubscriptions.append(rawSub)
                nextSnapshot.includesSubscriptions = true
                if !nextSnapshot.directory.contains(where: { $0["id"].stringValue == relationID || $0["id"].stringValue == target }) {
                    let dirRow: RuntimeValue = .object([
                        "id": .string(relationID), "name": .string(subName), "kind": .string("playlist"),
                        "owned": .bool(false), "writable": .bool(false), "ownerId": .string(""),
                        "count": subCount.map { .number(Double($0)) } ?? .null,
                        "systemDefault": .bool(false),
                        "locator": mutation.subscriptionTarget?[music: "locator"] ?? .object([:])
                    ])
                    nextSnapshot.directory.append(dirRow)
                    if !nextSnapshot.directoryIDs.contains(relationID) { nextSnapshot.directoryIDs.append(relationID) }
                    nextSnapshot.revision = try MusicSyncAdapter.directoryRevision(for: nextSnapshot.directory)
                }
            } else {
                nextSnapshot.subscriptions.removeAll { $0.remoteID == target }
                nextSnapshot.rawSubscriptions.removeAll { $0[music: "remoteId"].musicText == target }
                nextSnapshot.includesSubscriptions = true
                let relationID = mutation.beforeSubscription?.relationID
                nextSnapshot.directory.removeAll { row in
                    !row["owned"].musicBool && (row["id"].stringValue == target || (relationID != nil && row["id"].stringValue == relationID))
                }
                nextSnapshot.directoryIDs = nextSnapshot.directory.compactMap { $0["id"].stringValue }
                nextSnapshot.revision = try MusicSyncAdapter.directoryRevision(for: nextSnapshot.directory)
            }
        } else if mutation.action == .delete {
            if mutation.before?.systemDefault == true, let before = mutation.before {
                let rawRow = Self.updatingObject(nextSnapshot.rawCollections[target]) {
                    $0["members"] = .array([])
                }
                let rev = try MusicSyncAdapter.collectionRevision(for: rawRow)
                let cleared = MusicSyncCollection(
                    id: before.id, name: before.name, kind: before.kind, writable: before.writable,
                    canRename: before.canRename, canDelete: before.canDelete, canOrder: before.canOrder,
                    systemDefault: true, members: [], revision: rev
                )
                nextSnapshot.collections.removeAll { $0.id == target }
                nextSnapshot.collections.append(cleared)
                nextSnapshot.rawCollections[target] = rawRow
                if let dirIndex = nextSnapshot.directory.firstIndex(where: { $0["id"].stringValue == target }) {
                    nextSnapshot.directory[dirIndex] = Self.updatingObject(nextSnapshot.directory[dirIndex]) {
                        $0["count"] = .number(0)
                    }
                    nextSnapshot.revision = try MusicSyncAdapter.directoryRevision(for: nextSnapshot.directory)
                }
            } else {
                nextSnapshot.collections.removeAll { $0.id == target }
                nextSnapshot.rawCollections.removeValue(forKey: target)
                nextSnapshot.directory.removeAll { $0["id"].stringValue == target }
                nextSnapshot.directoryIDs.removeAll { $0 == target }
                nextSnapshot.ownedCollectionIDs.removeAll { $0 == target }
                nextSnapshot.revision = try MusicSyncAdapter.directoryRevision(for: nextSnapshot.directory)
            }
        } else if mutation.action == .create {
            let createdName = (acknowledgedName?.isEmpty == false ? acknowledgedName! : mutation.name) ?? ""
            let locator: RuntimeValue = fence.platform == .qq && acknowledgedDirID?.isEmpty == false
                ? .object(["dirId": .string(acknowledgedDirID!)])
                : .object([:])
            let rawRow: RuntimeValue = .object([
                "id": .string(target), "name": .string(createdName), "kind": .string("playlist"),
                "writable": .bool(true), "owner": .string(snapshot.accountID),
                "systemDefault": .bool(false), "locator": locator, "members": .array([])
            ])
            let rev = try MusicSyncAdapter.collectionRevision(for: rawRow)
            let created = MusicSyncCollection(
                id: target, name: createdName, kind: .playlist, writable: true,
                canRename: true, canDelete: true, canOrder: fence.platform != .qq,
                systemDefault: false, members: [], revision: rev
            )
            updatedCollection = created
            nextSnapshot.collections.removeAll { $0.id == target }
            nextSnapshot.collections.append(created)
            nextSnapshot.rawCollections[target] = rawRow
            let dirRow: RuntimeValue = .object([
                "id": .string(target), "name": .string(createdName), "kind": .string("playlist"),
                "owned": .bool(true), "writable": .bool(true), "ownerId": .string(snapshot.accountID),
                "count": .number(0), "systemDefault": .bool(false), "locator": locator
            ])
            nextSnapshot.directory.removeAll { $0["id"].stringValue == target }
            nextSnapshot.directory.append(dirRow)
            if !nextSnapshot.directoryIDs.contains(target) { nextSnapshot.directoryIDs.append(target) }
            if !nextSnapshot.ownedCollectionIDs.contains(target) { nextSnapshot.ownedCollectionIDs.append(target) }
            nextSnapshot.revision = try MusicSyncAdapter.directoryRevision(for: nextSnapshot.directory)
        } else {
            guard let before = mutation.before else { throw MusicServiceError.writeUnconfirmed }
            let nextName: String
            let nextMembers: [MusicSyncMember]
            switch mutation.action {
            case .rename:
                guard let renamed = mutation.name else { throw MusicServiceError.writeUnconfirmed }
                nextName = renamed
                nextMembers = before.members
            case .add:
                nextName = before.name
                var counts: [String: Int] = [:]
                for member in before.members { counts[member.nativeID, default: 0] += 1 }
                var added: [MusicSyncMember] = []
                added.reserveCapacity(mutation.members.count)
                for member in mutation.members {
                    let occ = counts[member.nativeID, default: 0]
                    counts[member.nativeID] = occ + 1
                    let key = try MusicSyncAdapter.occurrenceKey(nativeID: member.nativeID, occurrence: occ)
                    added.append(MusicSyncMember(nativeID: member.nativeID, occurrenceID: key,
                                                 hasMetadata: member.hasMetadata, song: member.song))
                }
                nextMembers = before.members + added
            case .remove:
                nextName = before.name
                let removed = Set(mutation.members.map(\.nativeID))
                nextMembers = before.members.filter { !removed.contains($0.nativeID) }
            case .order:
                nextName = before.name
                nextMembers = mutation.members
            default:
                throw MusicServiceError.writeUnconfirmed
            }
            let rawRow = Self.updatingObject(nextSnapshot.rawCollections[target]) {
                $0["id"] = .string(before.id)
                $0["name"] = .string(nextName)
                $0["kind"] = .string(before.kind.rawValue)
                $0["writable"] = .bool(before.writable)
                $0["systemDefault"] = .bool(before.systemDefault)
                $0["members"] = Self.rawMemberValues(nextMembers)
            }
            let rev = try MusicSyncAdapter.collectionRevision(for: rawRow)
            let updated = MusicSyncCollection(
                id: before.id, name: nextName, kind: before.kind, writable: before.writable,
                canRename: before.canRename, canDelete: before.canDelete, canOrder: before.canOrder,
                systemDefault: before.systemDefault, members: nextMembers, revision: rev
            )
            updatedCollection = updated
            nextSnapshot.collections.removeAll { $0.id == target }
            nextSnapshot.collections.append(updated)
            nextSnapshot.rawCollections[target] = rawRow
            if let dirIndex = nextSnapshot.directory.firstIndex(where: { $0["id"].stringValue == target }) {
                nextSnapshot.directory[dirIndex] = Self.updatingObject(nextSnapshot.directory[dirIndex]) {
                    $0["name"] = .string(nextName)
                    $0["count"] = .number(Double(nextMembers.count))
                }
                nextSnapshot.revision = try MusicSyncAdapter.directoryRevision(for: nextSnapshot.directory)
            }
        }

        var adopted = Set<String>()
        try dataDatabase.transactionSync { db in
            let localKey: [SQLiteValue] = [.text(scope), .text(fence.localID)]
            if mutation.action.isSubscription {
                let actual = mutation.action == .subscribe
                let local = try db.queryOne("SELECT present FROM ios_music_network_references WHERE scope=? AND ref_id=?", localKey) { try $0.bool(0) }
                if let local {
                    if !actual && !local {
                        try db.execute("DELETE FROM ios_music_network_references WHERE scope=? AND ref_id=?", localKey)
                    } else {
                        let pending = local != actual
                        try db.execute("UPDATE ios_music_network_references SET rel_account_id=?,rel_baseline=?,rel_relation_id=?,pending=?,intent_account_id=?,intent_present=? WHERE scope=? AND ref_id=?",
                            [.text(fence.accountID), .bool(actual), .optional(nextSubscription?.relationID), .bool(pending),
                             .optional(pending ? fence.accountID : nil), pending ? .bool(local) : .null] + localKey)
                    }
                }
            } else if mutation.action == .delete {
                if mutation.before?.systemDefault == true {
                    try db.execute("INSERT OR IGNORE INTO music_sync_suppressed_remote_collections(scope,platform,account_id,remote_id) VALUES(?,?,?,?)",
                                   [.text(scope), .text(fence.platform.rawValue), .text(fence.accountID), .text(target)])
                }
                try db.execute("DELETE FROM music_collection_bindings WHERE scope=? AND collection_id=? AND platform=? AND account_id=? AND remote_id=?",
                               localKey + [.text(fence.platform.rawValue), .text(fence.accountID), .text(target)])
                try db.execute("DELETE FROM music_collection_intents WHERE scope=? AND collection_id=? AND NOT EXISTS(SELECT 1 FROM music_collection_bindings WHERE scope=? AND collection_id=?)", localKey + localKey)
            } else {
                if mutation.action == .create {
                    let conflict = try db.queryOne("SELECT 1 FROM music_collection_bindings WHERE scope=? AND platform=? AND account_id=? AND (remote_id=? OR collection_id=?) LIMIT 1",
                        [.text(scope), .text(fence.platform.rawValue), .text(fence.accountID), .text(target), .text(fence.localID)]) { _ in true }
                    guard conflict == nil else { throw MusicServiceError.createUnconfirmed }
                }
                guard var verified = updatedCollection else { throw MusicServiceError.writeUnconfirmed }
                var missingSongIDIndices: [Int] = []
                for idx in verified.members.indices {
                    guard let song = verified.members[idx].song else { throw MusicServiceError.upstreamInvalid }
                    if song.songID.isEmpty { missingSongIDIndices.append(idx) }
                }
                if !missingSongIDIndices.isEmpty {
                    let metadata = try MusicPreferencesService.readMetadata(db, scope: scope)
                    let toAdopt = missingSongIDIndices.map { verified.members[$0].song! }
                    let adoptedRows = try songs.adoptInTransaction(db, songs: toAdopt, authoritative: false, durable: true, metadataPolicy: metadata)
                    for (offset, idx) in missingSongIDIndices.enumerated() {
                        verified.members[idx].song = adoptedRows[offset]
                        adopted.insert(adoptedRows[offset].songID)
                    }
                    nextSnapshot.collections.removeAll { $0.id == target }
                    nextSnapshot.collections.append(verified)
                }
                let index = try Self.bindingIndex(db, scope: scope, collectionID: fence.localID, platform: fence.platform, accountID: fence.accountID, remoteID: target)
                try Self.saveBinding(db, scope: scope, collectionID: fence.localID, index: index, platform: fence.platform, accountID: fence.accountID, remote: verified)
            }
            try MusicSyncStore.removeFence(db, scope: scope, index: fence.index)
            if !mutation.action.isSubscription {
                try acknowledge(db, ledger: MusicSyncStore.read(db, scope: scope), collectionID: fence.localID)
            }
        }
        try committed(adopted)
        snapshot = nextSnapshot
        return target
    }

    private func readback(_ fence: MusicSyncFence, account: MusicAccountSnapshot, authorization: MusicQueueAuthorization) async throws -> MusicSyncSnapshot {
        let mutation = fence.mutation
        if mutation.action.isSubscription {
            return try await adapter.read(account, kinds: [], subscriptionsOnly: true, authorization: authorization)
        }
        let target = mutation.action == .create ? fence.acknowledgedID : mutation.collectionID
        guard let target, !target.isEmpty else { throw MusicServiceError.createUnconfirmed }
        return try await adapter.read(account, kinds: [fence.channel], collectionID: target, authorization: authorization)
    }

    private func settle(_ fence: MusicSyncFence, readback snapshot: MusicSyncSnapshot, recovering: Bool) throws -> MusicSyncSnapshot {
        guard snapshot.accountID == fence.accountID else { throw MusicServiceError.targetChanged }
        let mutation = fence.mutation
        let target = mutation.action == .create ? fence.acknowledgedID! : mutation.collectionID!
        let remote = snapshot.collections.first { $0.id == target }
        let confirmed: Bool
        if mutation.action.isSubscription {
            guard snapshot.includesSubscriptions else { throw MusicServiceError.pendingTargetDisabled }
            confirmed = snapshot.subscriptions.contains { $0.remoteID == target } == (mutation.action == .subscribe)
        } else if mutation.action == .delete {
            if mutation.before?.systemDefault == true {
                confirmed = remote?.systemDefault == true && remote?.members.isEmpty == true
            } else { confirmed = !snapshot.directoryIDs.contains(target) }
        } else if let remote, remote.writable, snapshot.ownedCollectionIDs.contains(target) {
            if mutation.action == .create {
                confirmed = !fence.directoryIDs.contains(target) && remote.kind == .playlist && !remote.systemDefault
            } else if let before = mutation.before, remote.kind == before.kind, remote.systemDefault == before.systemDefault {
                switch mutation.action {
                case .rename: confirmed = remote.name == mutation.name && remote.members.map(\.occurrenceID) == before.members.map(\.occurrenceID)
                case .order: confirmed = remote.name == before.name && remote.members.map(\.occurrenceID) == mutation.members.map(\.occurrenceID) && remote.members.map(\.nativeID) == mutation.members.map(\.nativeID)
                case .remove:
                    let removed = Set(mutation.members.map(\.nativeID))
                    let remaining = before.members.filter { !removed.contains($0.nativeID) }
                    confirmed = remote.name == before.name && remote.members.map(\.occurrenceID) == remaining.map(\.occurrenceID) && remote.members.map(\.nativeID) == remaining.map(\.nativeID)
                case .add:
                    let old = Dictionary(uniqueKeysWithValues: before.members.map { ($0.occurrenceID, $0.nativeID) })
                    let retained = remote.members.filter { old[$0.occurrenceID] != nil }
                    let added = remote.members.filter { old[$0.occurrenceID] == nil }
                    confirmed = remote.name == before.name && retained.map(\.occurrenceID) == before.members.map(\.occurrenceID) && retained.allSatisfy { old[$0.occurrenceID] == $0.nativeID } && added.map(\.nativeID).sorted() == mutation.members.map(\.nativeID).sorted()
                default: confirmed = false
                }
            } else { confirmed = false }
        } else { confirmed = false }

        guard confirmed else {
            if mutation.action == .create { throw MusicServiceError.createUnconfirmed }
            if mutation.action == .delete { throw MusicServiceError.deleteUnconfirmed }
            throw MusicServiceError.writeUnconfirmed
        }
        var adopted = Set<String>()
        var fresh = snapshot
        try dataDatabase.transactionSync { db in
            let localKey: [SQLiteValue] = [.text(scope), .text(fence.localID)]
            if mutation.action.isSubscription {
                let subscription = snapshot.subscriptions.first { $0.remoteID == target }
                let actual = subscription != nil
                let local = try db.queryOne("SELECT present FROM ios_music_network_references WHERE scope=? AND ref_id=?", localKey) { try $0.bool(0) }
                if let local {
                    if !actual && !local {
                        try db.execute("DELETE FROM ios_music_network_references WHERE scope=? AND ref_id=?", localKey)
                    } else {
                        let pending = local != actual
                        try db.execute("UPDATE ios_music_network_references SET rel_account_id=?,rel_baseline=?,rel_relation_id=?,pending=?,intent_account_id=?,intent_present=? WHERE scope=? AND ref_id=?",
                            [.text(fence.accountID), .bool(actual), .optional(subscription?.relationID), .bool(pending),
                             .optional(pending ? fence.accountID : nil), pending ? .bool(local) : .null] + localKey)
                    }
                }
            } else if mutation.action == .delete {
                if mutation.before?.systemDefault == true {
                    try db.execute("INSERT OR IGNORE INTO music_sync_suppressed_remote_collections(scope,platform,account_id,remote_id) VALUES(?,?,?,?)",
                                   [.text(scope), .text(fence.platform.rawValue), .text(fence.accountID), .text(target)])
                }
                try db.execute("DELETE FROM music_collection_bindings WHERE scope=? AND collection_id=? AND platform=? AND account_id=? AND remote_id=?",
                               localKey + [.text(fence.platform.rawValue), .text(fence.accountID), .text(target)])
                try db.execute("DELETE FROM music_collection_intents WHERE scope=? AND collection_id=? AND NOT EXISTS(SELECT 1 FROM music_collection_bindings WHERE scope=? AND collection_id=?)", localKey + localKey)
            } else {
                if mutation.action == .create {
                    let conflict = try db.queryOne("SELECT 1 FROM music_collection_bindings WHERE scope=? AND platform=? AND account_id=? AND (remote_id=? OR collection_id=?) LIMIT 1",
                        [.text(scope), .text(fence.platform.rawValue), .text(fence.accountID), .text(target), .text(fence.localID)]) { _ in true }
                    guard conflict == nil else { throw MusicServiceError.createUnconfirmed }
                }
                try adopt(db, snapshot: &fresh, ids: &adopted)
                guard let verified = fresh.collections.first(where: { $0.id == target }) else { throw MusicServiceError.writeUnconfirmed }
                let index = try Self.bindingIndex(db, scope: scope, collectionID: fence.localID, platform: fence.platform, accountID: fence.accountID, remoteID: target)
                try Self.saveBinding(db, scope: scope, collectionID: fence.localID, index: index, platform: fence.platform, accountID: fence.accountID, remote: verified)
            }
            try MusicSyncStore.removeFence(db, scope: scope, index: fence.index)
            if !mutation.action.isSubscription {
                try acknowledge(db, ledger: MusicSyncStore.read(db, scope: scope), collectionID: fence.localID)
            }
            if recovering && fence.fromOverwrite {
                var ledger = try MusicSyncStore.read(db, scope: scope)
                ledger.update(fence.platform) { row in
                    if fence.channel == .favorites { row.favorites = false; row.overwriteFavoritesDigest = nil }
                    else { row.playlists = false; row.overwritePlaylistsDigest = nil }
                    row.approvedConfirmationToken = nil
                }
                ledger.phase = .blocked
                ledger.issues = [.init(platform: fence.platform, collectionID: fence.localID, code: "confirmationExpired")]
                try MusicSyncStore.save(db, scope: scope, ledger: ledger)
            }
        }
        try committed(adopted)
        return fresh
    }

    private static func uniqueMembers(_ input: [MusicSyncMember]) -> [MusicSyncMember] {
        var seen = Set<String>()
        return input.filter { seen.insert($0.nativeID).inserted }
    }

    /// Rebuild acknowledgments from committed binding baselines, never stale
    /// acknowledgments for a prior account or a different target set.
    private func acknowledge(_ db: SQLiteConnection, ledger: MusicSyncLedger, collectionID: String? = nil, channel: MusicLibrarySyncKind? = nil) throws {
        let ids = try db.query("SELECT DISTINCT collection_id FROM music_collection_intents WHERE scope=? AND pending=1", [.text(scope)]) { try $0.text(0) }
        for id in ids where collectionID == nil || collectionID == id {
            let key: [SQLiteValue] = [.text(scope), .text(id)]
            guard let local = try MusicCollectionsStore.collection(db, scope: scope, id: id),
                  let kind = MusicLibrarySyncKind(rawValue: local.kind), channel == nil || channel == kind else { continue }
            let bindings = try db.query("SELECT platform,account_id,remote_id,binding_index FROM music_collection_bindings WHERE scope=? AND collection_id=? AND writable=1", key) {
                (try $0.text(0), try $0.text(1), try $0.text(2), try $0.integer(3))
            }
            let targets = ledger.automatic.selections.filter { $0.pushKinds.contains(kind) }
            var presentByBinding: [String: Set<String>] = [:]
            for b in bindings where targets.contains(where: { $0.platform.rawValue == b.0 && $0.accountID == b.1 }) {
                let identity = MusicWireCodec.canonicalStrings([b.0, b.1, b.2])
                let songs = try db.query("SELECT m.song_id FROM music_collection_binding_baseline b JOIN music_collection_binding_map m ON m.scope=b.scope AND m.collection_id=b.collection_id AND m.binding_index=b.binding_index AND m.remote_entry_id=b.native_id WHERE b.scope=? AND b.collection_id=? AND b.binding_index=?", key + [.integer(b.3)]) { try $0.text(0) }
                presentByBinding[identity] = Set(songs)
            }
            let intents = try db.query("SELECT intent_key,present FROM music_collection_intents WHERE scope=? AND collection_id=? AND pending=1", key) { (try $0.text(0), try $0.bool(1)) }
            for (songID, present) in intents {
                let intent = key + [.text(songID)]
                let satisfied = presentByBinding.filter { $0.value.contains(songID) == present }.keys.sorted()
                let settled = !presentByBinding.isEmpty && satisfied.count == presentByBinding.count
                if (local.deleted || settled) && !ledger.fences.contains(where: { $0.localID == id }) {
                    try db.execute("DELETE FROM music_collection_intents WHERE scope=? AND collection_id=? AND intent_key=?", intent)
                } else {
                    let prior = try db.query("SELECT ack_value FROM music_collection_intent_acks WHERE scope=? AND collection_id=? AND intent_key=? ORDER BY position", intent) { try $0.text(0) }
                    if prior == satisfied { continue }
                    try db.execute("DELETE FROM music_collection_intent_acks WHERE scope=? AND collection_id=? AND intent_key=?", intent)
                    for (position, value) in satisfied.enumerated() {
                        try db.execute("INSERT INTO music_collection_intent_acks(scope,collection_id,intent_key,position,ack_value) VALUES(?,?,?,?,?)",
                                       intent + [.integer(position), .text(value)])
                    }
                }
            }
        }
    }

    private static func mergeOrder(_ base: [String], _ incoming: [String]) -> [String] {
        var result = base
        var previous: String?
        var index = 0
        while index < incoming.count {
            if result.contains(incoming[index]) {
                previous = incoming[index]
                index += 1
                continue
            }
            var run: [String] = []
            while index < incoming.count && !result.contains(incoming[index]) {
                run.append(incoming[index])
                index += 1
            }
            let after = previous.flatMap { result.firstIndex(of: $0) } ?? -1
            let before = index < incoming.count ? result.firstIndex(of: incoming[index]) ?? -1 : -1
            let insertion = before > after ? before : after >= 0 ? after + 1 : result.count
            result.insert(contentsOf: run, at: insertion)
            previous = run.last
        }
        return result
    }
}
