// SPDX-License-Identifier: GPL-3.0-only
// Intent precedence and stable anchor merging adapted from iWebPlus collection.ts.
import Foundation
import MeowMusicPlatform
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

    public func download(_ platform: MusicAccountPlatform, authorization: MusicQueueAuthorization) async throws -> MusicLibrarySyncState {
        try authorization.check()
        let account = try await adapter.accountSessions.acquireSession(platform: platform)
        guard let accountID = account.userID else { throw MusicServiceError.authRequired }
        var snapshot = try await adapter.read(account, kinds: MusicLibrarySyncKind.allCases, authorization: authorization)
        guard snapshot.accountID == accountID else { throw MusicServiceError.targetChanged }
        snapshot = try await adopt(snapshot)
        var issues: [MusicLibrarySyncIssue] = []
        let selection = MusicLibrarySyncSelection(platform: platform, favorites: true, playlists: true)
        _ = try await pull(snapshot, account: account, selection: selection, confirmDestructive: false, issues: &issues)
        if let source = MusicPlatformID(rawValue: platform.rawValue) {
            let scope = self.scope
            let subscriptions = snapshot.subscriptions
            try await dataDatabase.transaction { db in
                for item in subscriptions {
                    _ = try MusicCollectionsStore.saveNetwork(db, scope: scope, collection: .init(
                        platform: source, nativeID: item.remoteID, title: item.name, creator: item.creator,
                        artwork: URL(string: item.artwork), count: item.count))
                }
            }
        }
        let phase: MusicLibrarySyncState.Phase = issues.isEmpty ? .synced : .partial
        return .init(selections: [selection], phase: phase, issues: issues)
    }

    /// One-way playlist download (`OPT-13`): incrementally merges favorites,
    /// owned playlists, and subscribed network playlists in a single local
    /// transaction without deleting local rows, writing intents, or dispatching
    /// any remote sync.write mutation.
    public func downloadPlaylists(platform: MusicAccountPlatform, authorization: MusicQueueAuthorization) async throws -> MusicLibrarySyncState {
        try authorization.check()
        let account = try await adapter.accountSessions.acquireSession(platform: platform)
        guard let accountID = account.userID else { throw MusicServiceError.authRequired }
        let rawSnapshot = try await adapter.read(account, kinds: [.favorites, .playlist], authorization: authorization)
        guard rawSnapshot.accountID == accountID else { throw MusicServiceError.targetChanged }
        let snapshot = try await adopt(rawSnapshot)
        let scope = self.scope
        let accountPlatform = account.platform
        let snapshotAccountID = snapshot.accountID
        let collections = snapshot.collections
        let subscriptions = snapshot.subscriptions
        try await dataDatabase.transaction { db in
            try MusicCollectionsStore.ensureFavorites(db, scope: scope)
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
                    let next = try db.queryOne("SELECT next_id FROM music_library_state WHERE scope=?", [.text(scope)]) { try $0.integer(0) }!
                    try db.execute("UPDATE music_library_state SET next_id=next_id+1 WHERE scope=?", [.text(scope)])
                    collection = .init(id: "playlist:\(next)", title: remote.name)
                    try db.execute(
                        "INSERT INTO music_collections(scope,collection_id,position,name,kind) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM music_collections WHERE scope=?),?,'playlist')",
                        [.text(scope), .text(collection.id), .text(scope), .text(remote.name)]
                    )
                    index = try Self.bindingIndex(db, scope: scope, collectionID: collection.id, platform: accountPlatform, accountID: snapshotAccountID, remoteID: remote.id)
                }
                let previous = collection
                let oldName = try db.queryOne(
                    "SELECT name FROM music_collection_bindings WHERE scope=? AND collection_id=? AND binding_index=?",
                    [.text(scope), .text(collection.id), .integer(index)]
                ) { try $0.optionalText(0) } ?? nil
                collection.order = Self.mergeOrder(collection.order, remoteIDs)
                if oldName == collection.title, !remote.name.isEmpty { collection.title = remote.name }
                if collection != previous {
                    collection.revision += 1
                    try Self.saveMergedCollection(db, scope: scope, collection: collection)
                }
                try Self.saveBinding(db, scope: scope, collectionID: collection.id, index: index, platform: accountPlatform, accountID: snapshotAccountID, remote: remote)
            }
            let platformID = MusicPlatformID(accountPlatform: accountPlatform)
            for item in subscriptions {
                let reference = MusicNetworkPlaylistReference(platform: platformID, remoteID: item.remoteID, creator: item.creator)
                let id = MusicCollectionsStore.networkID(reference)
                try db.execute(
                    "INSERT INTO ios_music_network_references(scope,ref_id,position,platform,remote_id,name,creator,artwork,song_count,revision,present,pending) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM ios_music_network_references WHERE scope=?),?,?,?,?,?,?,1,1,0) ON CONFLICT(scope,ref_id) DO UPDATE SET name=excluded.name,creator=excluded.creator,artwork=excluded.artwork,song_count=excluded.song_count,present=1,revision=revision+CASE WHEN present=0 THEN 1 ELSE 0 END",
                    [.text(scope), .text(id), .text(scope), .text(accountPlatform.rawValue), .text(item.remoteID), .text(item.name), .text(item.creator), .text(item.artwork), .integer(item.count ?? 0)]
                )
            }
        }
        let selection = MusicLibrarySyncSelection(platform: platform, favorites: true, playlists: true)
        return .init(selections: [selection], phase: .synced, issues: [])
    }

    public func sync(_ request: MusicLibrarySyncRequest, authorization: MusicQueueAuthorization) async throws -> MusicLibrarySyncState {
        try authorization.check()
        let selections = request.selections
        var issues: [MusicLibrarySyncIssue] = []
        let scope = self.scope
        let startingIntent = try await dataDatabase.read { try MusicSyncStore.read($0, scope: scope).intentRevision }
        var accounts: [MusicAccountPlatform: MusicAccountSnapshot] = [:]
        var snapshots: [MusicAccountPlatform: MusicSyncSnapshot] = [:]
        try await checkpoint(selections: selections, phase: .pulling, issues: [])
        for selection in selections {
            try authorization.check()
            do {
                let account = try await adapter.accountSessions.acquireSession(platform: selection.platform)
                guard let accountID = account.userID, let accountScope = account.scope else { throw MusicServiceError.authRequired }
                try await bindAccount(account, accountID: accountID, accountScope: accountScope)
                var snapshot = try await adapter.read(account, kinds: selection.pullKinds, authorization: authorization)
                try authorization.check()
                guard snapshot.accountID == accountID else { throw MusicServiceError.targetChanged }
                snapshot = try await adopt(snapshot)
                accounts[selection.platform] = account
                snapshots[selection.platform] = snapshot
                let platform = selection.platform
                let fences = try await dataDatabase.read { try MusicSyncStore.read($0, scope: scope).fences.filter { $0.platform == platform } }
                for fence in fences {
                    guard fence.accountID == accountID, fence.scope == accountScope else { throw MusicServiceError.targetChanged }
                    if try await confirm(fence, snapshot: snapshot) { continue }
                    issues.append(.init(platform: selection.platform, collectionID: fence.localID, code: "unconfirmed"))
                }
            } catch {
                let failure = MusicServiceError.sanitized(error)
                if failure == .cancelled || failure == .closed { throw error }
                let code = failure.isAuthenticationFailure ? "authRequired"
                    : failure == .targetChanged ? "accountChanged"
                    : failure == .verificationRequired ? "verificationRequired" : "failed"
                issues.append(.init(platform: selection.platform, code: code))
            }
        }
        let readySelections = selections.filter { accounts[$0.platform] != nil && snapshots[$0.platform] != nil }
        guard !issues.contains(where: { $0.code == "unconfirmed" }) else {
            try await checkpoint(selections: selections, phase: .blocked, issues: issues)
            return .init(selections: selections, phase: .blocked, pending: try await pendingCount(),
                unresolvedFences: try await dataDatabase.read { try MusicSyncStore.read($0, scope: scope).fences.count }, issues: issues)
        }
        for selection in readySelections {
            try authorization.check()
            let account = accounts[selection.platform]!
            let snapshot = snapshots[selection.platform]!
            guard try await pull(snapshot, account: account, selection: selection, confirmDestructive: request.confirmDestructive, issues: &issues) else {
                try await checkpoint(selections: selections, phase: .blocked, issues: issues)
                return .init(selections: selections, phase: .blocked, pending: try await pendingCount(), issues: issues)
            }
        }
        var acknowledgedPlatforms = Set<MusicAccountPlatform>()
        for selection in readySelections {
            try authorization.check()
            let account = accounts[selection.platform]!
            var snapshot = snapshots[selection.platform]!
            try await checkpoint(selections: selections, phase: .pushing, issues: issues)
            do {
                let ids = try await dataDatabase.read { db in
                    try db.query("SELECT collection_id FROM music_collections WHERE scope=? ORDER BY position", [.text(scope)]) { try $0.text(0) }
                }
                for id in ids {
                    var actions = Set<String>()
                    while let next = try await mutation(id: id, account: account, selection: selection, snapshot: snapshot, issues: &issues) {
                        try authorization.check()
                        let actionKey = MusicWireCodec.canonicalStrings([next.action.rawValue, next.collectionID ?? "", next.name ?? ""] + next.members.map(\.nativeID))
                        guard actions.insert(actionKey).inserted else { throw MusicServiceError.upstreamFailed }
                        let revision = try await dataDatabase.read { try MusicCollectionsStore.collection($0, scope: scope, id: id)?.revision } ?? 0
                        let fence = try await makeFence(next, localID: id, localRevision: revision, account: account, snapshot: snapshot)
                        let settled = try await dispatch(fence, account: account, snapshot: &snapshot, kinds: selection.pushKinds, authorization: authorization)
                        if !settled {
                            issues.append(.init(platform: selection.platform, collectionID: id, code: "unconfirmed"))
                            break
                        }
                    }
                    if issues.contains(where: { $0.platform == selection.platform && $0.code == "unconfirmed" }) { break }
                }
                if issues.contains(where: { $0.platform == selection.platform && $0.code == "unconfirmed" }) { continue }
                if selection.overwritePlaylists {
                    let platformRaw = selection.platform.rawValue
                    let snapshotAccountID = snapshot.accountID
                    let boundRemoteIDs = try await dataDatabase.read { db in
                        Set(try db.query(
                            "SELECT remote_id FROM music_collection_bindings WHERE scope=? AND platform=? AND account_id=?",
                            [.text(scope), .text(platformRaw), .text(snapshotAccountID)]
                        ) { try $0.text(0) })
                    }
                    let remoteOnly = snapshot.collections.filter {
                        $0.kind == .playlist && $0.writable && $0.canDelete && !boundRemoteIDs.contains($0.id)
                    }
                    for remote in remoteOnly {
                        try authorization.check()
                        let deleteMutation = MusicSyncMutation(action: .delete, collectionID: remote.id, before: remote)
                        let localID = "remote:\(remote.id)"
                        let fence = try await makeFence(deleteMutation, localID: localID, localRevision: 0, account: account, snapshot: snapshot)
                        let settled = try await dispatch(fence, account: account, snapshot: &snapshot, kinds: selection.pushKinds, authorization: authorization)
                        if !settled {
                            issues.append(.init(platform: selection.platform, collectionID: localID, code: "unconfirmed"))
                            break
                        }
                    }
                    if issues.contains(where: { $0.platform == selection.platform && $0.code == "unconfirmed" }) { continue }
                }
                if selection.playlists {
                    try await syncSubscriptions(account, snapshot: &snapshot, overwritePlaylists: selection.overwritePlaylists, authorization: authorization, issues: &issues)
                }
                try await acknowledge(selection, snapshot: snapshot)
                if !issues.contains(where: { $0.platform == nil || $0.platform == selection.platform }) {
                    acknowledgedPlatforms.insert(selection.platform)
                }
                snapshots[selection.platform] = snapshot
            } catch {
                let failure = MusicServiceError.sanitized(error)
                if failure == .cancelled || failure == .closed { throw error }
                let code = failure.isAuthenticationFailure ? "authRequired"
                    : failure == .targetChanged ? "accountChanged"
                    : failure == .verificationRequired ? "verificationRequired" : "failed"
                issues.append(.init(platform: selection.platform, code: code))
            }
        }
        let unresolvedFences = try await dataDatabase.read { try MusicSyncStore.read($0, scope: scope).fences }
        let unresolved = unresolvedFences.count
        let unresolvedPlatforms = Set(unresolvedFences.map(\.platform))
        let convergedPlatforms = acknowledgedPlatforms.subtracting(unresolvedPlatforms).filter { platform in
            !issues.contains { $0.platform == nil || $0.platform == platform }
        }
        let settledSelections = Self.clearingSettledOverwrites(in: selections, convergedPlatforms: convergedPlatforms, executedSelections: selections)
        let phase: MusicLibrarySyncState.Phase = unresolved > 0 ? .blocked : issues.isEmpty ? .synced : .partial
        if phase == .synced {
            try await dataDatabase.transaction { db in
                try db.execute("UPDATE ios_music_sync_state SET auto_settled_intent_revision=max(auto_settled_intent_revision,?),auto_order_only=CASE WHEN auto_intent_revision=? THEN NULL ELSE auto_order_only END WHERE scope=?", [.integer(startingIntent), .integer(startingIntent), .text(scope)])
                try db.execute("DELETE FROM ios_music_sync_relationship_platforms WHERE scope=? AND EXISTS(SELECT 1 FROM ios_music_sync_state WHERE scope=? AND auto_intent_revision=?)", [.text(scope), .text(scope), .integer(startingIntent)])
            }
        }
        try await checkpoint(selections: settledSelections, phase: phase, issues: issues, convergedPlatforms: convergedPlatforms, executedSelections: selections)
        return .init(selections: settledSelections, phase: phase, pending: try await pendingCount(), unresolvedFences: unresolved, issues: issues)
    }

    private static func clearingSettledOverwrites(in targetSelections: [MusicLibrarySyncSelection],
                                                  convergedPlatforms: Set<MusicAccountPlatform>,
                                                  executedSelections: [MusicLibrarySyncSelection]) -> [MusicLibrarySyncSelection] {
        guard !convergedPlatforms.isEmpty else { return targetSelections }
        let executedByPlatform = Dictionary(uniqueKeysWithValues: executedSelections.map { ($0.platform, $0) })
        return targetSelections.map { item in
            guard convergedPlatforms.contains(item.platform),
                  let executed = executedByPlatform[item.platform] else { return item }
            var next = item
            if executed.favorites && executed.overwriteFavorites { next.overwriteFavorites = false }
            if executed.playlists && executed.overwritePlaylists { next.overwritePlaylists = false }
            return next
        }
    }

    private func checkpoint(selections: [MusicLibrarySyncSelection], phase: MusicLibrarySyncState.Phase,
                            issues: [MusicLibrarySyncIssue], convergedPlatforms: Set<MusicAccountPlatform> = [],
                            executedSelections: [MusicLibrarySyncSelection] = []) async throws {
        let scope = self.scope
        try await dataDatabase.transaction { db in
            var ledger = try MusicSyncStore.read(db, scope: scope)
            ledger.selections = selections
            if !convergedPlatforms.isEmpty {
                ledger.automatic = .init(
                    revision: ledger.automatic.revision,
                    selections: Self.clearingSettledOverwrites(
                        in: ledger.automatic.selections,
                        convergedPlatforms: convergedPlatforms,
                        executedSelections: executedSelections
                    )
                )
            }
            ledger.phase = phase
            ledger.issues = issues
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
        }
    }

    private func bindAccount(_ account: MusicAccountSnapshot, accountID: String, accountScope: String) async throws {
        let scope = self.scope
        let platform = account.platform.rawValue
        try await dataDatabase.transaction { db in
            try MusicCollectionsStore.ensureFavorites(db, scope: scope)
            let bound = try db.queryOne("SELECT account_id FROM music_library_accounts WHERE scope=? AND platform=?", [.text(scope), .text(platform)]) { try $0.text(0) }
            var ledger = try MusicSyncStore.read(db, scope: scope)
            guard bound == nil || bound == accountID, ledger.scopes[platform] == nil || ledger.scopes[platform] == accountScope else { throw MusicServiceError.targetChanged }
            try db.upsert("music_library_accounts", columns: ["scope", "platform", "account_id"], values: [.text(scope), .text(platform), .text(accountID)], key: ["scope", "platform"])
            ledger.scopes[platform] = accountScope
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
        }
    }

    private func adopt(_ snapshot: MusicSyncSnapshot) async throws -> MusicSyncSnapshot {
        let scope = self.scope
        let metadata = try await dataDatabase.read { try MusicPreferencesService.readMetadata($0, scope: scope) }
        let input = snapshot.collections.flatMap(\.members).compactMap(\.song)
        let rows = try await songs.adoptSongs(input, authoritative: true, durable: true, metadataPolicy: metadata)
        var value = snapshot
        var index = 0
        for collection in value.collections.indices {
            for member in value.collections[collection].members.indices where value.collections[collection].members[member].song != nil {
                value.collections[collection].members[member].song = rows[index]
                index += 1
            }
        }
        return value
    }

    private func pendingCount() async throws -> Int {
        let scope = self.scope
        return try await dataDatabase.read { db in
            let intents = try db.queryOne("SELECT count(*) FROM music_collection_intents WHERE scope=? AND pending=1", [.text(scope)]) { try $0.integer(0) }!
            let references = try db.queryOne("SELECT count(*) FROM ios_music_network_references WHERE scope=? AND pending=1", [.text(scope)]) { try $0.integer(0) }!
            let fences = try db.queryOne("SELECT count(*) FROM ios_music_sync_fences WHERE scope=?", [.text(scope)]) { try $0.integer(0) }!
            return intents + references + fences
        }
    }

    private func pull(_ snapshot: MusicSyncSnapshot, account: MusicAccountSnapshot, selection: MusicLibrarySyncSelection,
                      confirmDestructive: Bool, issues: inout [MusicLibrarySyncIssue]) async throws -> Bool {
        let scope = self.scope
        let accountPlatform = account.platform
        let issue = try await dataDatabase.transaction { db -> MusicLibrarySyncIssue? in
            let favoritesArePullOnly = selection.playlists && !selection.favorites
            let isOverwrite: (MusicLibrarySyncKind) -> Bool = { kind in
                (kind == .favorites && selection.overwriteFavorites) || (kind == .playlist && selection.overwritePlaylists)
            }
            let allBindings = try db.query("SELECT collection_id,binding_index,remote_id FROM music_collection_bindings WHERE scope=? AND platform=? AND account_id=?",
                [.text(scope), .text(accountPlatform.rawValue), .text(snapshot.accountID)]) {
                (try $0.text(0), try $0.integer(1), try $0.text(2))
            }
            var bindings: [(String, Int, String)] = []
            var bindingKinds: [String: MusicLibrarySyncKind] = [:]
            for binding in allBindings {
                guard let collection = try MusicCollectionsStore.collection(db, scope: scope, id: binding.0),
                      let kind = MusicLibrarySyncKind(rawValue: collection.kind), selection.pullKinds.contains(kind) else { continue }
                bindings.append(binding)
                bindingKinds[binding.0] = kind
            }
            var missing: [(String, Int, String)] = []
            for binding in bindings where !snapshot.collections.contains(where: { $0.id == binding.2 }) {
                if favoritesArePullOnly, let collection = try MusicCollectionsStore.collection(db, scope: scope, id: binding.0), collection.kind == "favorites" { continue }
                missing.append(binding)
            }
            let checkedBindings = bindings.filter { binding in
                guard let kind = bindingKinds[binding.0] else { return false }
                return !isOverwrite(kind)
            }
            let checkedMissing = missing.filter { binding in
                guard let kind = bindingKinds[binding.0] else { return false }
                return !isOverwrite(kind)
            }
            if !confirmDestructive, (!checkedMissing.isEmpty && checkedMissing.count == checkedBindings.count) || checkedMissing.count >= 20 {
                return .init(platform: accountPlatform, code: checkedMissing.count == checkedBindings.count ? "emptyRemote" : "bulkRemoteDelete")
            }
            for binding in bindings {
                guard let remote = snapshot.collections.first(where: { $0.id == binding.2 }) else { continue }
                if isOverwrite(remote.kind) { continue }
                let baseline = try db.query("SELECT m.song_id FROM music_collection_binding_baseline b JOIN music_collection_binding_map m ON m.scope=b.scope AND m.collection_id=b.collection_id AND m.binding_index=b.binding_index AND m.remote_entry_id=b.native_id WHERE b.scope=? AND b.collection_id=? AND b.binding_index=?",
                    [.text(scope), .text(binding.0), .integer(binding.1)]) { try $0.text(0) }
                let removed = Set(baseline).subtracting(remote.members.compactMap { $0.song?.songID })
                if !confirmDestructive, (!baseline.isEmpty && remote.members.isEmpty) || removed.count >= 20 {
                    return .init(platform: accountPlatform, collectionID: binding.0, code: remote.members.isEmpty ? "emptyRemote" : "bulkRemoteDelete")
                }
            }
            for binding in missing {
                try db.execute("DELETE FROM music_collection_bindings WHERE scope=? AND collection_id=? AND binding_index=?", [.text(scope), .text(binding.0), .integer(binding.1)])
                try db.execute("DELETE FROM music_collection_binding_baseline WHERE scope=? AND collection_id=? AND binding_index=?", [.text(scope), .text(binding.0), .integer(binding.1)])
                try db.execute("DELETE FROM music_collection_binding_map WHERE scope=? AND collection_id=? AND binding_index=?", [.text(scope), .text(binding.0), .integer(binding.1)])
                let remaining = try db.queryOne("SELECT count(*) FROM music_collection_bindings WHERE scope=? AND collection_id=?", [.text(scope), .text(binding.0)]) { try $0.integer(0) } ?? 0
                if remaining == 0 {
                    try db.execute("UPDATE music_collections SET deleted=1,revision=revision+1 WHERE scope=? AND collection_id=? AND kind!='favorites' AND deleted=0", [.text(scope), .text(binding.0)])
                }
            }
            for remote in snapshot.collections where selection.pullKinds.contains(remote.kind) {
                let overwrite = isOverwrite(remote.kind)
                let pullOnlyFavorites = favoritesArePullOnly && remote.kind == .favorites
                if pullOnlyFavorites && selection.overwritePlaylists { continue }
                let binding = bindings.first { $0.2 == remote.id }
                if binding == nil && remote.kind == .playlist && overwrite { continue }
                var collection: MusicCollection
                if let binding, let existing = try MusicCollectionsStore.collection(db, scope: scope, id: binding.0) {
                    collection = existing
                } else if remote.kind == .favorites {
                    collection = try MusicCollectionsStore.collection(db, scope: scope, id: "favorites")!
                } else {
                    let next = try db.queryOne("SELECT next_id FROM music_library_state WHERE scope=?", [.text(scope)]) { try $0.integer(0) }!
                    try db.execute("UPDATE music_library_state SET next_id=next_id+1 WHERE scope=?", [.text(scope)])
                    collection = .init(id: "playlist:\(next)", title: remote.name)
                    try db.execute("INSERT INTO music_collections(scope,collection_id,position,name,kind) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM music_collections WHERE scope=?),?,'playlist')",
                        [.text(scope), .text(collection.id), .text(scope), .text(remote.name)])
                }
                let previous = collection
                let index = try Self.bindingIndex(db, scope: scope, collectionID: collection.id, platform: accountPlatform, accountID: snapshot.accountID, remoteID: remote.id)
                let baseline = try db.query("SELECT m.song_id FROM music_collection_binding_baseline b JOIN music_collection_binding_map m ON m.scope=b.scope AND m.collection_id=b.collection_id AND m.binding_index=b.binding_index AND m.remote_entry_id=b.native_id WHERE b.scope=? AND b.collection_id=? AND b.binding_index=? ORDER BY b.position",
                    [.text(scope), .text(collection.id), .integer(index)]) { try $0.text(0) }
                let oldName = try db.queryOne("SELECT name FROM music_collection_bindings WHERE scope=? AND collection_id=? AND binding_index=?", [.text(scope), .text(collection.id), .integer(index)]) { try $0.optionalText(0) } ?? nil
                var remoteIDs: [String] = []
                var seen = Set<String>()
                for member in remote.members {
                    guard let song = member.song else { throw MusicServiceError.upstreamInvalid }
                    if seen.insert(song.songID).inserted { remoteIDs.append(song.songID) }
                }
                let pending = try db.query("SELECT intent_key,present FROM music_collection_intents WHERE scope=? AND collection_id=? AND pending=1 AND origin='local'",
                    [.text(scope), .text(collection.id)]) { (try $0.text(0), try $0.bool(1)) }
                let protected = Dictionary(uniqueKeysWithValues: pending)
                let remoteRemovals = Set(try db.query("SELECT intent_key FROM music_collection_intents WHERE scope=? AND collection_id=? AND pending=1 AND present=0 AND origin='remote'",
                    [.text(scope), .text(collection.id)]) { try $0.text(0) })
                let actual = Set(remoteIDs)
                if !overwrite {
                    let removed = pullOnlyFavorites ? Set<String>() : Set(baseline).subtracting(actual).filter { protected[$0] == nil }
                    collection.order.removeAll { removed.contains($0) || protected[$0] == false || !pullOnlyFavorites && remoteRemovals.contains($0) && protected[$0] != true }
                    let imported = remoteIDs.filter { protected[$0] != false && (!remoteRemovals.contains($0) || protected[$0] == true) }
                    if pullOnlyFavorites { collection.order = Self.mergeOrder(collection.order, imported) }
                    else { collection.order = collection.manualOrder ? Self.mergeOrder(collection.order, imported) : Self.mergeOrder(imported, collection.order) }
                    for (id, present) in pending where present && !collection.order.contains(id) { collection.order.append(id) }
                    if oldName == collection.title, !remote.name.isEmpty { collection.title = remote.name }
                }
                if collection != previous {
                    collection.revision += 1
                    try Self.saveMergedCollection(db, scope: scope, collection: collection)
                }
                for id in Set(baseline).symmetricDifference(actual) where !pullOnlyFavorites && !overwrite && protected[id] == nil && !remoteRemovals.contains(id) {
                    try db.upsert("music_collection_intents", columns: ["scope", "collection_id", "intent_key", "present", "pending", "origin"],
                        values: [.text(scope), .text(collection.id), .text(id), .bool(actual.contains(id)), .bool(true), .text("remote")], key: ["scope", "collection_id", "intent_key"])
                    try db.execute("DELETE FROM music_collection_intent_acks WHERE scope=? AND collection_id=? AND intent_key=?", [.text(scope), .text(collection.id), .text(id)])
                }
                try Self.saveBinding(db, scope: scope, collectionID: collection.id, index: index, platform: accountPlatform, accountID: snapshot.accountID, remote: remote)
            }
            return nil
        }
        if let issue {
            issues.append(issue)
            return false
        }
        return true
    }

    private static func saveMergedCollection(_ db: SQLiteConnection, scope: String, collection: MusicCollection) throws {
        try db.execute("UPDATE music_collections SET name=?,revision=?,deleted=? WHERE scope=? AND collection_id=?",
            [.text(collection.title), .integer(collection.revision), .bool(collection.deleted), .text(scope), .text(collection.id)])
        try db.execute("DELETE FROM music_collection_songs WHERE scope=? AND collection_id=?", [.text(scope), .text(collection.id)])
        for (position, id) in collection.order.enumerated() {
            try db.execute("INSERT INTO music_collection_songs(scope,collection_id,position,song_id) VALUES(?,?,?,?)", [.text(scope), .text(collection.id), .integer(position), .text(id)])
        }
        try db.execute("UPDATE music_library_state SET library_revision=library_revision+1 WHERE scope=?", [.text(scope)])
    }

    private static func bindingIndex(_ db: SQLiteConnection, scope: String, collectionID: String, platform: MusicAccountPlatform, accountID: String, remoteID: String) throws -> Int {
        if let index = try db.queryOne("SELECT binding_index FROM music_collection_bindings WHERE scope=? AND collection_id=? AND platform=? AND account_id=? AND remote_id=?",
            [.text(scope), .text(collectionID), .text(platform.rawValue), .text(accountID), .text(remoteID)], map: { try $0.integer(0) }) { return index }
        return try db.queryOne("SELECT coalesce(max(binding_index)+1,0) FROM music_collection_bindings WHERE scope=? AND collection_id=?", [.text(scope), .text(collectionID)]) { try $0.integer(0) }!
    }

    private static func saveBinding(_ db: SQLiteConnection, scope: String, collectionID: String, index: Int, platform: MusicAccountPlatform, accountID: String, remote: MusicSyncCollection) throws {
        try db.upsert("music_collection_bindings", columns: ["scope", "collection_id", "binding_index", "platform", "account_id", "remote_id", "writable", "name"],
            values: [.text(scope), .text(collectionID), .integer(index), .text(platform.rawValue), .text(accountID), .text(remote.id), .bool(remote.writable), .text(remote.name)], key: ["scope", "collection_id", "binding_index"])
        try db.execute("DELETE FROM music_collection_binding_baseline WHERE scope=? AND collection_id=? AND binding_index=?", [.text(scope), .text(collectionID), .integer(index)])
        for (position, member) in remote.members.enumerated() {
            guard let song = member.song else { throw MusicServiceError.upstreamInvalid }
            try db.execute("INSERT INTO music_collection_binding_baseline(scope,collection_id,binding_index,position,native_id) VALUES(?,?,?,?,?)",
                [.text(scope), .text(collectionID), .integer(index), .integer(position), .text(member.occurrenceID)])
            try db.upsert("music_collection_binding_map", columns: ["scope", "collection_id", "binding_index", "song_id", "remote_entry_id"],
                values: [.text(scope), .text(collectionID), .integer(index), .text(song.songID), .text(member.occurrenceID)], key: ["scope", "collection_id", "binding_index", "remote_entry_id"])
        }
    }

    private func mutation(id: String, account: MusicAccountSnapshot, selection: MusicLibrarySyncSelection, snapshot: MusicSyncSnapshot,
                          issues: inout [MusicLibrarySyncIssue]) async throws -> MusicSyncMutation? {
        let scope = self.scope
        let accountPlatform = account.platform
        let result = try await dataDatabase.read { db -> (MusicSyncMutation?, [MusicLibrarySyncIssue]) in
            var newIssues: [MusicLibrarySyncIssue] = []
            guard let collection = try MusicCollectionsStore.collection(db, scope: scope, id: id),
                  let kind = MusicLibrarySyncKind(rawValue: collection.kind), selection.pushKinds.contains(kind) else { return (nil, newIssues) }
            let bindings = try db.query("SELECT remote_id FROM music_collection_bindings WHERE scope=? AND collection_id=? AND platform=? AND account_id=? ORDER BY binding_index",
                [.text(scope), .text(id), .text(accountPlatform.rawValue), .text(snapshot.accountID)]) { try $0.text(0) }
            if bindings.isEmpty {
                return (collection.deleted || kind == .favorites ? nil : .init(action: .create, name: collection.title, directoryRevision: snapshot.revision), newIssues)
            }
            for remoteID in bindings {
                guard let remote = snapshot.collections.first(where: { $0.id == remoteID }) else { continue }
                guard remote.writable else {
                    let issue = MusicLibrarySyncIssue(platform: accountPlatform, collectionID: id, code: "readOnly")
                    if !newIssues.contains(issue) { newIssues.append(issue) }
                    continue
                }
                if collection.deleted { return (remote.canDelete ? .init(action: .delete, collectionID: remote.id, before: remote) : nil, newIssues) }
                if collection.title != remote.name, remote.canRename { return (.init(action: .rename, collectionID: remote.id, name: collection.title, before: remote), newIssues) }
                let rows = try MusicSongStore.readSongs(db, ids: Set(collection.order))
                var desired: [MusicSyncMember] = []
                for songID in collection.order {
                    let existing = remote.members.filter { $0.song?.songID == songID }
                    if !existing.isEmpty {
                        desired += existing
                        continue
                    }
                    guard let song = rows[songID] else { throw MusicServiceError.corruptStorage }
                    var exclusions = try MusicExclusionService.read(db, scope: scope).filter { $0.songID == songID }
                    if let primary = song.sources.first?.sourceKey, song.sources.allSatisfy({ source in exclusions.contains { $0.sourceKey == source.sourceKey } }) {
                        exclusions.removeAll { $0.sourceKey == primary }
                    }
                    let provider = "official:" + accountPlatform.rawValue
                    if let source = song.sources.first(where: { source in
                        source.platform == accountPlatform.rawValue && !exclusions.contains { exclusion in
                            exclusion.sourceKey.map { $0 == source.sourceKey } ?? (exclusion.provider == provider && exclusion.platform == source.platform)
                        }
                    }) {
                        desired.append(.init(nativeID: source.nativeID, occurrenceID: source.nativeID, song: song))
                    }
                }
                let removals = remote.members.filter { member in
                    guard let songID = member.song?.songID else { return false }
                    return !collection.order.contains(songID)
                }
                let limit = accountPlatform == .netease && kind == .favorites ? 1 : 100
                if !removals.isEmpty { return (.init(action: .remove, collectionID: remote.id, before: remote, members: Array(Self.uniqueMembers(removals).prefix(limit))), newIssues) }
                let present = Set(remote.members.map(\.nativeID))
                let additions = Self.uniqueMembers(desired.filter { !present.contains($0.nativeID) })
                if !additions.isEmpty { return (.init(action: .add, collectionID: remote.id, before: remote, members: Array(additions.prefix(limit))), newIssues) }
                if Set(desired.map(\.occurrenceID)) == Set(remote.members.map(\.occurrenceID)), desired.map(\.occurrenceID) != remote.members.map(\.occurrenceID) {
                    if remote.canOrder { return (.init(action: .order, collectionID: remote.id, before: remote, members: desired), newIssues) }
                    let issue = MusicLibrarySyncIssue(platform: accountPlatform, collectionID: id, code: "orderUnsupported")
                    if !newIssues.contains(issue) { newIssues.append(issue) }
                }
            }
            return (nil, newIssues)
        }
        for issue in result.1 where !issues.contains(issue) {
            issues.append(issue)
        }
        return result.0
    }

    private func makeFence(_ mutation: MusicSyncMutation, localID: String, localRevision: Int, account: MusicAccountSnapshot, snapshot: MusicSyncSnapshot) async throws -> MusicSyncFence {
        guard let accountScope = account.scope else { throw MusicServiceError.authRequired }
        let scope = self.scope
        let accountPlatform = account.platform
        return try await dataDatabase.transaction { db in
            let fence = MusicSyncFence(index: try MusicSyncStore.nextFenceIndex(db, scope: scope), platform: accountPlatform,
                accountID: snapshot.accountID, scope: accountScope, localID: localID, localRevision: localRevision, mutation: mutation,
                directoryIDs: mutation.action == .create ? Array(Set(snapshot.ownedCollectionIDs + snapshot.collections.map(\.id))) : [])
            try MusicSyncStore.saveFence(db, scope: scope, fence: fence)
            return fence
        }
    }

    private func dispatch(_ original: MusicSyncFence, account: MusicAccountSnapshot, snapshot: inout MusicSyncSnapshot,
                          kinds: [MusicLibrarySyncKind], authorization: MusicQueueAuthorization) async throws -> Bool {
        var fence = original
        let scope = self.scope
        let result = try await adapter.write(account, mutation: fence.mutation, authorization: authorization)
        switch result {
        case .notDispatched(let failure), .rejected(let failure):
            let index = fence.index
            try await dataDatabase.transaction { try MusicSyncStore.removeFence($0, scope: scope, index: index) }
            throw failure
        case .acknowledged(let id, let name):
            fence.acknowledgedID = id
            fence.acknowledgedName = name
            let savedFence = fence
            try await dataDatabase.transaction { try MusicSyncStore.saveFence($0, scope: scope, fence: savedFence) }
        case .unconfirmed: break
        }
        let fresh = try await adapter.read(account, kinds: kinds, authorization: authorization)
        snapshot = try await adopt(fresh)
        return try await confirm(fence, snapshot: snapshot)
    }

    private func confirm(_ fence: MusicSyncFence, snapshot: MusicSyncSnapshot) async throws -> Bool {
        guard snapshot.accountID == fence.accountID else { throw MusicServiceError.targetChanged }
        let mutation = fence.mutation
        var target = mutation.collectionID
        if mutation.action == .create {
            target = fence.acknowledgedID
            if target == nil {
                let candidates = snapshot.collections.filter {
                    !fence.directoryIDs.contains($0.id) && $0.writable && $0.kind == .playlist && $0.members.isEmpty &&
                        MusicRecordingIdentity.normalize($0.name) == MusicRecordingIdentity.normalize(fence.acknowledgedName ?? mutation.name ?? "")
                }
                if candidates.count == 1 { target = candidates[0].id }
            }
        }
        guard let target else { return false }
        let remote = snapshot.collections.first { $0.id == target }
        let confirmed: Bool
        if mutation.action.isSubscription {
            confirmed = snapshot.subscriptions.contains { $0.remoteID == target } == (mutation.action == .subscribe)
        } else if mutation.action == .delete {
            confirmed = remote == nil
        } else if let remote, remote.writable {
            if mutation.action == .create {
                confirmed = remote.kind == .playlist && remote.members.isEmpty && MusicRecordingIdentity.normalize(remote.name) == MusicRecordingIdentity.normalize(fence.acknowledgedName ?? mutation.name ?? "")
            } else if let before = mutation.before, remote.kind == before.kind, remote.canDelete == before.canDelete, remote.canRename == before.canRename {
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
        guard confirmed else { return false }
        let scope = self.scope
        let subscription = snapshot.subscriptions.first { $0.remoteID == target }
        try await dataDatabase.transaction { db in
            if mutation.action.isSubscription {
                try db.execute("UPDATE ios_music_network_references SET rel_account_id=?,rel_baseline=?,rel_relation_id=?,pending=CASE WHEN revision=? AND present=? THEN 0 ELSE pending END WHERE scope=? AND ref_id=?",
                    [.text(fence.accountID), .bool(subscription != nil), .optional(subscription?.relationID), .integer(fence.localRevision), .bool(mutation.action == .subscribe), .text(scope), .text(fence.localID)])
            } else if mutation.action == .delete {
                try db.execute("DELETE FROM music_collection_bindings WHERE scope=? AND collection_id=? AND platform=? AND account_id=? AND remote_id=?",
                    [.text(scope), .text(fence.localID), .text(fence.platform.rawValue), .text(fence.accountID), .text(target)])
            } else if let remote {
                if mutation.action == .create {
                    try db.execute("UPDATE music_collections SET name=? WHERE scope=? AND collection_id=? AND revision=?",
                        [.text(fence.acknowledgedName ?? remote.name), .text(scope), .text(fence.localID), .integer(fence.localRevision)])
                }
                let index = try Self.bindingIndex(db, scope: scope, collectionID: fence.localID, platform: fence.platform, accountID: fence.accountID, remoteID: target)
                try Self.saveBinding(db, scope: scope, collectionID: fence.localID, index: index, platform: fence.platform, accountID: fence.accountID, remote: remote)
            }
            try MusicSyncStore.removeFence(db, scope: scope, index: fence.index)
        }
        return true
    }

    private func syncSubscriptions(_ account: MusicAccountSnapshot, snapshot: inout MusicSyncSnapshot,
                                   overwritePlaylists: Bool = false,
                                   authorization: MusicQueueAuthorization, issues: inout [MusicLibrarySyncIssue]) async throws {
        let scope = self.scope
        let accountPlatform = account.platform
        let snapshotAccountID = snapshot.accountID
        let snapshotSubscriptions = snapshot.subscriptions
        try await dataDatabase.transaction { db in
            if !overwritePlaylists {
                for remote in snapshotSubscriptions {
                    let platform = MusicPlatformID(accountPlatform: accountPlatform)
                    let reference = MusicNetworkPlaylistReference(platform: platform, remoteID: remote.remoteID, creator: remote.creator)
                    let id = MusicCollectionsStore.networkID(reference)
                    try db.execute("INSERT OR IGNORE INTO ios_music_network_references(scope,ref_id,position,platform,remote_id,name,creator,artwork,song_count) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM ios_music_network_references WHERE scope=?),?,?,?,?,?,?)",
                        [.text(scope), .text(id), .text(scope), .text(accountPlatform.rawValue), .text(remote.remoteID), .text(remote.name), .text(remote.creator), .text(remote.artwork), .integer(remote.count ?? 0)])
                }
            }
            let rows = try db.query("SELECT ref_id,remote_id,rel_account_id FROM ios_music_network_references WHERE scope=? AND platform=?", [.text(scope), .text(accountPlatform.rawValue)]) {
                (try $0.text(0), try $0.text(1), try $0.optionalText(2))
            }
            for (id, remoteID, bound) in rows {
                guard bound == nil || bound == snapshotAccountID else { throw MusicServiceError.targetChanged }
                let remote = snapshotSubscriptions.first { $0.remoteID == remoteID }
                if overwritePlaylists {
                    try db.execute("UPDATE ios_music_network_references SET pending=CASE WHEN present=? THEN 0 ELSE 1 END,rel_account_id=?,rel_baseline=?,rel_relation_id=? WHERE scope=? AND ref_id=?",
                        [.bool(remote != nil), .text(snapshotAccountID), .bool(remote != nil), .optional(remote?.relationID), .text(scope), .text(id)])
                } else {
                    try db.execute("UPDATE ios_music_network_references SET revision=revision+CASE WHEN pending=0 AND present!=? THEN 1 ELSE 0 END,present=CASE WHEN pending=0 THEN ? ELSE present END,pending=CASE WHEN present=? THEN 0 ELSE pending END,rel_account_id=?,rel_baseline=?,rel_relation_id=? WHERE scope=? AND ref_id=?",
                        [.bool(remote != nil), .bool(remote != nil), .bool(remote != nil), .text(snapshotAccountID), .bool(remote != nil), .optional(remote?.relationID), .text(scope), .text(id)])
                }
            }
        }
        let rows = try await dataDatabase.read { db in
            try db.query("SELECT ref_id,remote_id,name,revision,present FROM ios_music_network_references WHERE scope=? AND platform=? AND pending=1 ORDER BY position", [.text(scope), .text(accountPlatform.rawValue)]) {
                (try $0.text(0), try $0.text(1), try $0.text(2), try $0.integer(3), try $0.bool(4))
            }
        }
        for (id, remoteID, name, revision, present) in rows {
            try authorization.check()
            let before = snapshot.subscriptions.first { $0.remoteID == remoteID }
            guard present != (before != nil) else { continue }
            let mutation = MusicSyncMutation(action: present ? .subscribe : .unsubscribe, collectionID: remoteID,
                name: present ? name : nil, beforeSubscription: before, directoryRevision: snapshot.revision)
            let fence = try await makeFence(mutation, localID: id, localRevision: revision, account: account, snapshot: snapshot)
            let settled = try await dispatch(fence, account: account, snapshot: &snapshot, kinds: MusicLibrarySyncKind.allCases, authorization: authorization)
            if !settled {
                issues.append(.init(platform: accountPlatform, collectionID: id, code: "unconfirmed"))
                return
            }
        }
        if overwritePlaylists {
            let localPresent = try await dataDatabase.read { db in
                Set(try db.query(
                    "SELECT remote_id FROM ios_music_network_references WHERE scope=? AND platform=? AND present=1",
                    [.text(scope), .text(accountPlatform.rawValue)]
                ) { try $0.text(0) })
            }
            let platformID = MusicPlatformID(accountPlatform: accountPlatform)
            let extras = snapshot.subscriptions.filter { !localPresent.contains($0.remoteID) }
            for remote in extras {
                try authorization.check()
                let reference = MusicNetworkPlaylistReference(platform: platformID, remoteID: remote.remoteID, creator: remote.creator)
                let localID = MusicCollectionsStore.networkID(reference)
                let mutation = MusicSyncMutation(action: .unsubscribe, collectionID: remote.remoteID,
                    name: nil, beforeSubscription: remote, directoryRevision: snapshot.revision)
                let fence = try await makeFence(mutation, localID: localID, localRevision: 0, account: account, snapshot: snapshot)
                let settled = try await dispatch(fence, account: account, snapshot: &snapshot, kinds: MusicLibrarySyncKind.allCases, authorization: authorization)
                if !settled {
                    issues.append(.init(platform: accountPlatform, collectionID: localID, code: "unconfirmed"))
                    return
                }
            }
        }
    }

    private static func uniqueMembers(_ input: [MusicSyncMember]) -> [MusicSyncMember] {
        var seen = Set<String>()
        return input.filter { seen.insert($0.nativeID).inserted }
    }

    private func acknowledge(_ selection: MusicLibrarySyncSelection, snapshot: MusicSyncSnapshot) async throws {
        let scope = self.scope
        let selectionPlatform = selection.platform.rawValue
        try await dataDatabase.transaction { db in
            let ids = try db.query("SELECT collection_id FROM music_collections WHERE scope=?", [.text(scope)]) { try $0.text(0) }
            for id in ids {
                guard let collection = try MusicCollectionsStore.collection(db, scope: scope, id: id),
                      let kind = MusicLibrarySyncKind(rawValue: collection.kind), selection.pushKinds.contains(kind) else { continue }
                let bindings = try db.query("SELECT platform,account_id,remote_id FROM music_collection_bindings WHERE scope=? AND collection_id=?", [.text(scope), .text(id)]) {
                    (try $0.text(0), try $0.text(1), try $0.text(2))
                }
                let intents = try db.query("SELECT intent_key,present FROM music_collection_intents WHERE scope=? AND collection_id=? AND pending=1", [.text(scope), .text(id)]) {
                    (try $0.text(0), try $0.bool(1))
                }
                for binding in bindings where binding.0 == selectionPlatform && binding.1 == snapshot.accountID {
                    guard let remote = snapshot.collections.first(where: { $0.id == binding.2 }) else { continue }
                    let members = Set(remote.members.compactMap { $0.song?.songID })
                    let key = MusicWireCodec.canonicalStrings([binding.0, binding.1, binding.2])
                    for (songID, present) in intents {
                        let satisfied: Bool
                        if members.contains(songID) == present {
                            satisfied = true
                        } else if present {
                            let hasPlatformSource = try db.queryOne(
                                "SELECT 1 FROM music_song_sources WHERE song_id=? AND platform=? LIMIT 1",
                                [.text(songID), .text(binding.0)]
                            ) { _ in true } == true
                            satisfied = !hasPlatformSource
                        } else {
                            satisfied = false
                        }
                        guard satisfied else { continue }
                        let exists = try db.queryOne("SELECT 1 FROM music_collection_intent_acks WHERE scope=? AND collection_id=? AND intent_key=? AND ack_value=?", [.text(scope), .text(id), .text(songID), .text(key)]) { _ in true }
                        if exists != true {
                            try db.execute("INSERT INTO music_collection_intent_acks(scope,collection_id,intent_key,position,ack_value) VALUES(?,?,?,(SELECT coalesce(max(position)+1,0) FROM music_collection_intent_acks WHERE scope=? AND collection_id=? AND intent_key=?),?)",
                                [.text(scope), .text(id), .text(songID), .text(scope), .text(id), .text(songID), .text(key)])
                        }
                    }
                }
                let targets = try MusicSyncStore.read(db, scope: scope).selections.filter { $0.pushKinds.contains(kind) }
                let allBound = targets.allSatisfy { target in bindings.contains { $0.0 == target.platform.rawValue } }
                let unresolved = try db.queryOne("SELECT 1 FROM ios_music_sync_fences WHERE scope=? AND local_id=?", [.text(scope), .text(id)]) { _ in true } == true
                guard !unresolved else { continue }
                for (songID, _) in intents {
                    let acks = Set(try db.query("SELECT ack_value FROM music_collection_intent_acks WHERE scope=? AND collection_id=? AND intent_key=?", [.text(scope), .text(id), .text(songID)]) { try $0.text(0) })
                    if collection.deleted && bindings.isEmpty || allBound && !bindings.isEmpty && bindings.allSatisfy({ acks.contains(MusicWireCodec.canonicalStrings([$0.0, $0.1, $0.2])) }) {
                        try db.execute("UPDATE music_collection_intents SET pending=0 WHERE scope=? AND collection_id=? AND intent_key=?", [.text(scope), .text(id), .text(songID)])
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
