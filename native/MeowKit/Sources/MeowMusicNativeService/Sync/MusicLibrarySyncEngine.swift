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

    public func sync(_ request: MusicLibrarySyncRequest, authorization: MusicQueueAuthorization) async throws -> MusicLibrarySyncState {
        try authorization.check()
        let selections = request.selections
        var issues: [MusicLibrarySyncIssue] = []
        let startingIntent = try dataDatabase.readSync { try MusicSyncStore.read($0, scope: scope).intentRevision }
        var accounts: [MusicAccountPlatform: MusicAccountSnapshot] = [:]
        var snapshots: [MusicAccountPlatform: MusicSyncSnapshot] = [:]
        try checkpoint(selections: selections, phase: .pulling, issues: [])
        for selection in selections {
            try authorization.check()
            do {
                let account = try await adapter.accountSessions.acquireSession(platform: selection.platform)
                guard let accountID = account.userID, let accountScope = account.scope else { throw MusicServiceError.authRequired }
                try bindAccount(account, accountID: accountID, accountScope: accountScope)
                var snapshot = try await adapter.read(account, kinds: selection.kinds, authorization: authorization)
                try authorization.check()
                guard snapshot.accountID == accountID else { throw MusicServiceError.targetChanged }
                snapshot = try adopt(snapshot)
                accounts[selection.platform] = account
                snapshots[selection.platform] = snapshot
                let fences = try dataDatabase.readSync { try MusicSyncStore.read($0, scope: scope).fences.filter { $0.platform == selection.platform } }
                for fence in fences {
                    guard fence.accountID == accountID, fence.scope == accountScope else { throw MusicServiceError.targetChanged }
                    if try confirm(fence, snapshot: snapshot) { continue }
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
            try checkpoint(selections: selections, phase: .blocked, issues: issues)
            return .init(selections: selections, phase: .blocked, pending: try pendingCount(),
                unresolvedFences: try dataDatabase.readSync { try MusicSyncStore.read($0, scope: scope).fences.count }, issues: issues)
        }
        for selection in readySelections {
            try authorization.check()
            let account = accounts[selection.platform]!
            let snapshot = snapshots[selection.platform]!
            guard try pull(snapshot, account: account, selection: selection, confirmDestructive: request.confirmDestructive, issues: &issues) else {
                try checkpoint(selections: selections, phase: .blocked, issues: issues)
                return .init(selections: selections, phase: .blocked, pending: try pendingCount(), issues: issues)
            }
        }
        for selection in readySelections {
            try authorization.check()
            let account = accounts[selection.platform]!
            var snapshot = snapshots[selection.platform]!
            try checkpoint(selections: selections, phase: .pushing, issues: issues)
            do {
                let ids = try dataDatabase.readSync { db in
                    try db.query("SELECT collection_id FROM music_collections WHERE scope=? ORDER BY position", [.text(scope)]) { try $0.text(0) }
                }
                for id in ids {
                    let candidates = try dataDatabase.readSync { db in try MusicCollectionsStore.collection(db, scope: scope, id: id)?.order ?? [] }
                    for songID in candidates {
                        try authorization.check()
                        let song = try songs.readSongSync(songID)
                        if !song.sources.contains(where: { $0.platform == account.platform.rawValue }) {
                            _ = try await matcher.discover(song, platforms: [.init(accountPlatform: account.platform)])
                        }
                    }
                    var actions = Set<String>()
                    while let next = try mutation(id: id, account: account, selection: selection, snapshot: snapshot, issues: &issues) {
                        try authorization.check()
                        let actionKey = MusicWireCodec.canonicalStrings([next.action.rawValue, next.collectionID ?? "", next.name ?? ""] + next.members.map(\.nativeID))
                        guard actions.insert(actionKey).inserted else { throw MusicServiceError.upstreamFailed }
                        let revision = try dataDatabase.readSync { try MusicCollectionsStore.collection($0, scope: scope, id: id)?.revision } ?? 0
                        let fence = try makeFence(next, localID: id, localRevision: revision, account: account, snapshot: snapshot)
                        let settled = try await dispatch(fence, account: account, snapshot: &snapshot, kinds: selection.kinds, authorization: authorization)
                        if !settled {
                            issues.append(.init(platform: selection.platform, collectionID: id, code: "unconfirmed"))
                            break
                        }
                    }
                    if issues.contains(where: { $0.platform == selection.platform && $0.code == "unconfirmed" }) { break }
                }
                if issues.contains(where: { $0.platform == selection.platform && $0.code == "unconfirmed" }) { continue }
                if selection.playlists { try await syncSubscriptions(account, snapshot: &snapshot, authorization: authorization, issues: &issues) }
                try acknowledge(selection, snapshot: snapshot)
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
        let unresolved = try dataDatabase.readSync { try MusicSyncStore.read($0, scope: scope).fences.count }
        let phase: MusicLibrarySyncState.Phase = unresolved > 0 ? .blocked : issues.isEmpty ? .synced : .partial
        if phase == .synced {
            try dataDatabase.transactionSync { db in
                try db.execute("UPDATE ios_music_sync_state SET auto_settled_intent_revision=max(auto_settled_intent_revision,?),auto_order_only=CASE WHEN auto_intent_revision=? THEN NULL ELSE auto_order_only END WHERE scope=?", [.integer(startingIntent), .integer(startingIntent), .text(scope)])
                try db.execute("DELETE FROM ios_music_sync_relationship_platforms WHERE scope=? AND EXISTS(SELECT 1 FROM ios_music_sync_state WHERE scope=? AND auto_intent_revision=?)", [.text(scope), .text(scope), .integer(startingIntent)])
            }
        }
        try checkpoint(selections: selections, phase: phase, issues: issues)
        return .init(selections: selections, phase: phase, pending: try pendingCount(), unresolvedFences: unresolved, issues: issues)
    }

    private func checkpoint(selections: [MusicLibrarySyncSelection], phase: MusicLibrarySyncState.Phase, issues: [MusicLibrarySyncIssue]) throws {
        try dataDatabase.transactionSync { db in
            var ledger = try MusicSyncStore.read(db, scope: scope)
            ledger.selections = selections
            ledger.phase = phase
            ledger.issues = issues
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
        }
    }

    private func bindAccount(_ account: MusicAccountSnapshot, accountID: String, accountScope: String) throws {
        try dataDatabase.transactionSync { db in
            try MusicCollectionsStore.ensureFavorites(db, scope: scope)
            let platform = account.platform.rawValue
            let bound = try db.queryOne("SELECT account_id FROM music_library_accounts WHERE scope=? AND platform=?", [.text(scope), .text(platform)]) { try $0.text(0) }
            var ledger = try MusicSyncStore.read(db, scope: scope)
            guard bound == nil || bound == accountID, ledger.scopes[platform] == nil || ledger.scopes[platform] == accountScope else { throw MusicServiceError.targetChanged }
            try db.upsert("music_library_accounts", columns: ["scope", "platform", "account_id"], values: [.text(scope), .text(platform), .text(accountID)], key: ["scope", "platform"])
            ledger.scopes[platform] = accountScope
            try MusicSyncStore.save(db, scope: scope, ledger: ledger)
        }
    }

    private func adopt(_ snapshot: MusicSyncSnapshot) throws -> MusicSyncSnapshot {
        let metadata = try dataDatabase.readSync { try MusicPreferencesService.readMetadata($0, scope: scope) }
        let input = snapshot.collections.flatMap(\.members).compactMap(\.song)
        let rows = try songs.adoptSongsSync(input, authoritative: true, durable: true, metadataPolicy: metadata)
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

    private func pendingCount() throws -> Int {
        try dataDatabase.readSync { db in
            let intents = try db.queryOne("SELECT count(*) FROM music_collection_intents WHERE scope=? AND pending=1", [.text(scope)]) { try $0.integer(0) }!
            let references = try db.queryOne("SELECT count(*) FROM ios_music_network_references WHERE scope=? AND pending=1", [.text(scope)]) { try $0.integer(0) }!
            let fences = try db.queryOne("SELECT count(*) FROM ios_music_sync_fences WHERE scope=?", [.text(scope)]) { try $0.integer(0) }!
            return intents + references + fences
        }
    }

    private func pull(_ snapshot: MusicSyncSnapshot, account: MusicAccountSnapshot, selection: MusicLibrarySyncSelection,
                      confirmDestructive: Bool, issues: inout [MusicLibrarySyncIssue]) throws -> Bool {
        try dataDatabase.transactionSync { db in
            let bindings = try db.query("SELECT collection_id,binding_index,remote_id FROM music_collection_bindings WHERE scope=? AND platform=? AND account_id=?",
                [.text(scope), .text(account.platform.rawValue), .text(snapshot.accountID)]) {
                (try $0.text(0), try $0.integer(1), try $0.text(2))
            }.filter { binding in
                guard let collection = try MusicCollectionsStore.collection(db, scope: scope, id: binding.0),
                      let kind = MusicLibrarySyncKind(rawValue: collection.kind) else { return false }
                return selection.kinds.contains(kind)
            }
            let missing = bindings.filter { binding in !snapshot.collections.contains { $0.id == binding.2 } }
            if !confirmDestructive, (!missing.isEmpty && missing.count == bindings.count) || missing.count >= 20 {
                issues.append(.init(platform: account.platform, code: missing.count == bindings.count ? "emptyRemote" : "bulkRemoteDelete"))
                return false
            }
            for binding in bindings {
                guard let remote = snapshot.collections.first(where: { $0.id == binding.2 }) else { continue }
                let baseline = try db.query("SELECT m.song_id FROM music_collection_binding_baseline b JOIN music_collection_binding_map m ON m.scope=b.scope AND m.collection_id=b.collection_id AND m.binding_index=b.binding_index AND m.remote_entry_id=b.native_id WHERE b.scope=? AND b.collection_id=? AND b.binding_index=?",
                    [.text(scope), .text(binding.0), .integer(binding.1)]) { try $0.text(0) }
                let removed = Set(baseline).subtracting(remote.members.compactMap { $0.song?.songID })
                if !confirmDestructive, (!baseline.isEmpty && remote.members.isEmpty) || removed.count >= 20 {
                    issues.append(.init(platform: account.platform, collectionID: binding.0, code: remote.members.isEmpty ? "emptyRemote" : "bulkRemoteDelete"))
                    return false
                }
            }
            for binding in missing {
                guard var collection = try MusicCollectionsStore.collection(db, scope: scope, id: binding.0), collection.kind == "playlist" else { continue }
                collection.deleted = true
                collection.revision += 1
                try saveMergedCollection(db, collection: collection)
                try db.execute("DELETE FROM music_collection_bindings WHERE scope=? AND collection_id=? AND binding_index=?", [.text(scope), .text(binding.0), .integer(binding.1)])
            }
            for remote in snapshot.collections where selection.kinds.contains(remote.kind) {
                let binding = bindings.first { $0.2 == remote.id }
                var collection: MusicCollection
                if let binding, let existing = try MusicCollectionsStore.collection(db, scope: scope, id: binding.0) {
                    collection = existing
                } else if remote.kind == .favorites {
                    collection = try MusicCollectionsStore.collection(db, scope: scope, id: "favorites")!
                } else {
                    let matchingIDs = try db.query("SELECT collection_id FROM music_collections WHERE scope=? AND kind='playlist' AND deleted=0 AND name=?", [.text(scope), .text(remote.name)]) { try $0.text(0) }
                    if matchingIDs.count == 1 {
                        collection = try MusicCollectionsStore.collection(db, scope: scope, id: matchingIDs[0])!
                    } else {
                        let next = try db.queryOne("SELECT next_id FROM music_library_state WHERE scope=?", [.text(scope)]) { try $0.integer(0) }!
                        try db.execute("UPDATE music_library_state SET next_id=next_id+1 WHERE scope=?", [.text(scope)])
                        collection = .init(id: "playlist:\(next)", title: remote.name)
                        try db.execute("INSERT INTO music_collections(scope,collection_id,position,name,kind) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM music_collections WHERE scope=?),?,'playlist')",
                            [.text(scope), .text(collection.id), .text(scope), .text(remote.name)])
                    }
                }
                let previous = collection
                let index = try bindingIndex(db, collectionID: collection.id, platform: account.platform, accountID: snapshot.accountID, remoteID: remote.id)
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
                let removed = Set(baseline).subtracting(actual).filter { protected[$0] == nil }
                collection.order.removeAll { removed.contains($0) || protected[$0] == false || remoteRemovals.contains($0) && protected[$0] != true }
                let imported = remoteIDs.filter { protected[$0] != false && (!remoteRemovals.contains($0) || protected[$0] == true) }
                collection.order = collection.manualOrder ? Self.mergeOrder(collection.order, imported) : Self.mergeOrder(imported, collection.order)
                for (id, present) in pending where present && !collection.order.contains(id) { collection.order.append(id) }
                if oldName == collection.title, !remote.name.isEmpty { collection.title = remote.name }
                if collection != previous {
                    collection.revision += 1
                    try saveMergedCollection(db, collection: collection)
                }
                for id in Set(baseline).symmetricDifference(actual) where protected[id] == nil && !remoteRemovals.contains(id) {
                    try db.upsert("music_collection_intents", columns: ["scope", "collection_id", "intent_key", "present", "pending", "origin"],
                        values: [.text(scope), .text(collection.id), .text(id), .bool(actual.contains(id)), .bool(true), .text("remote")], key: ["scope", "collection_id", "intent_key"])
                    try db.execute("DELETE FROM music_collection_intent_acks WHERE scope=? AND collection_id=? AND intent_key=?", [.text(scope), .text(collection.id), .text(id)])
                }
                try saveBinding(db, collectionID: collection.id, index: index, platform: account.platform, accountID: snapshot.accountID, remote: remote)
            }
            return true
        }
    }

    private func saveMergedCollection(_ db: SQLiteConnection, collection: MusicCollection) throws {
        try db.execute("UPDATE music_collections SET name=?,revision=?,deleted=? WHERE scope=? AND collection_id=?",
            [.text(collection.title), .integer(collection.revision), .bool(collection.deleted), .text(scope), .text(collection.id)])
        try db.execute("DELETE FROM music_collection_songs WHERE scope=? AND collection_id=?", [.text(scope), .text(collection.id)])
        for (position, id) in collection.order.enumerated() {
            try db.execute("INSERT INTO music_collection_songs(scope,collection_id,position,song_id) VALUES(?,?,?,?)", [.text(scope), .text(collection.id), .integer(position), .text(id)])
        }
        try db.execute("UPDATE music_library_state SET library_revision=library_revision+1 WHERE scope=?", [.text(scope)])
    }

    private func bindingIndex(_ db: SQLiteConnection, collectionID: String, platform: MusicAccountPlatform, accountID: String, remoteID: String) throws -> Int {
        if let index = try db.queryOne("SELECT binding_index FROM music_collection_bindings WHERE scope=? AND collection_id=? AND platform=? AND account_id=? AND remote_id=?",
            [.text(scope), .text(collectionID), .text(platform.rawValue), .text(accountID), .text(remoteID)], map: { try $0.integer(0) }) { return index }
        return try db.queryOne("SELECT coalesce(max(binding_index)+1,0) FROM music_collection_bindings WHERE scope=? AND collection_id=?", [.text(scope), .text(collectionID)]) { try $0.integer(0) }!
    }

    private func saveBinding(_ db: SQLiteConnection, collectionID: String, index: Int, platform: MusicAccountPlatform, accountID: String, remote: MusicSyncCollection) throws {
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
                          issues: inout [MusicLibrarySyncIssue]) throws -> MusicSyncMutation? {
        try dataDatabase.readSync { db in
            guard let collection = try MusicCollectionsStore.collection(db, scope: scope, id: id),
                  let kind = MusicLibrarySyncKind(rawValue: collection.kind), selection.kinds.contains(kind) else { return nil }
            let bindings = try db.query("SELECT remote_id FROM music_collection_bindings WHERE scope=? AND collection_id=? AND platform=? AND account_id=? ORDER BY binding_index",
                [.text(scope), .text(id), .text(account.platform.rawValue), .text(snapshot.accountID)]) { try $0.text(0) }
            if bindings.isEmpty {
                return collection.deleted || kind == .favorites ? nil : .init(action: .create, name: collection.title, directoryRevision: snapshot.revision)
            }
            for remoteID in bindings {
                guard let remote = snapshot.collections.first(where: { $0.id == remoteID }) else { continue }
                guard remote.writable else {
                    let issue = MusicLibrarySyncIssue(platform: account.platform, collectionID: id, code: "readOnly")
                    if !issues.contains(issue) { issues.append(issue) }
                    continue
                }
                if collection.deleted { return remote.canDelete ? .init(action: .delete, collectionID: remote.id, before: remote) : nil }
                if collection.title != remote.name, remote.canRename { return .init(action: .rename, collectionID: remote.id, name: collection.title, before: remote) }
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
                    let provider = "official:" + account.platform.rawValue
                    if let source = song.sources.first(where: { source in
                        source.platform == account.platform.rawValue && !exclusions.contains { exclusion in
                            exclusion.sourceKey.map { $0 == source.sourceKey } ?? (exclusion.provider == provider && exclusion.platform == source.platform)
                        }
                    }) {
                        desired.append(.init(nativeID: source.nativeID, occurrenceID: source.nativeID, song: song))
                    } else {
                        let issue = MusicLibrarySyncIssue(platform: account.platform, collectionID: id, code: "unmapped")
                        if !issues.contains(issue) { issues.append(issue) }
                    }
                }
                let removals = remote.members.filter { member in
                    guard let songID = member.song?.songID else { return false }
                    return !collection.order.contains(songID)
                }
                let limit = account.platform == .netease && kind == .favorites ? 1 : 100
                if !removals.isEmpty { return .init(action: .remove, collectionID: remote.id, before: remote, members: Array(Self.uniqueMembers(removals).prefix(limit))) }
                let present = Set(remote.members.map(\.nativeID))
                let additions = Self.uniqueMembers(desired.filter { !present.contains($0.nativeID) })
                if !additions.isEmpty { return .init(action: .add, collectionID: remote.id, before: remote, members: Array(additions.prefix(limit))) }
                if Set(desired.map(\.occurrenceID)) == Set(remote.members.map(\.occurrenceID)), desired.map(\.occurrenceID) != remote.members.map(\.occurrenceID) {
                    if remote.canOrder { return .init(action: .order, collectionID: remote.id, before: remote, members: desired) }
                    let issue = MusicLibrarySyncIssue(platform: account.platform, collectionID: id, code: "orderUnsupported")
                    if !issues.contains(issue) { issues.append(issue) }
                }
            }
            return nil
        }
    }

    private func makeFence(_ mutation: MusicSyncMutation, localID: String, localRevision: Int, account: MusicAccountSnapshot, snapshot: MusicSyncSnapshot) throws -> MusicSyncFence {
        guard let accountScope = account.scope else { throw MusicServiceError.authRequired }
        return try dataDatabase.transactionSync { db in
            let fence = MusicSyncFence(index: try MusicSyncStore.nextFenceIndex(db, scope: scope), platform: account.platform,
                accountID: snapshot.accountID, scope: accountScope, localID: localID, localRevision: localRevision, mutation: mutation,
                directoryIDs: mutation.action == .create ? Array(Set(snapshot.ownedCollectionIDs + snapshot.collections.map(\.id))) : [])
            try MusicSyncStore.saveFence(db, scope: scope, fence: fence)
            return fence
        }
    }

    private func dispatch(_ original: MusicSyncFence, account: MusicAccountSnapshot, snapshot: inout MusicSyncSnapshot,
                          kinds: [MusicLibrarySyncKind], authorization: MusicQueueAuthorization) async throws -> Bool {
        var fence = original
        let result = try await adapter.write(account, mutation: fence.mutation, authorization: authorization)
        switch result {
        case .notDispatched(let failure), .rejected(let failure):
            try dataDatabase.transactionSync { try MusicSyncStore.removeFence($0, scope: scope, index: fence.index) }
            throw failure
        case .acknowledged(let id, let name):
            fence.acknowledgedID = id
            fence.acknowledgedName = name
            try dataDatabase.transactionSync { try MusicSyncStore.saveFence($0, scope: scope, fence: fence) }
        case .unconfirmed: break
        }
        let fresh = try await adapter.read(account, kinds: kinds, authorization: authorization)
        snapshot = try adopt(fresh)
        return try confirm(fence, snapshot: snapshot)
    }

    private func confirm(_ fence: MusicSyncFence, snapshot: MusicSyncSnapshot) throws -> Bool {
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
        try dataDatabase.transactionSync { db in
            if mutation.action.isSubscription {
                let subscription = snapshot.subscriptions.first { $0.remoteID == target }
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
                let index = try bindingIndex(db, collectionID: fence.localID, platform: fence.platform, accountID: fence.accountID, remoteID: target)
                try saveBinding(db, collectionID: fence.localID, index: index, platform: fence.platform, accountID: fence.accountID, remote: remote)
            }
            try MusicSyncStore.removeFence(db, scope: scope, index: fence.index)
        }
        return true
    }

    private func syncSubscriptions(_ account: MusicAccountSnapshot, snapshot: inout MusicSyncSnapshot,
                                   authorization: MusicQueueAuthorization, issues: inout [MusicLibrarySyncIssue]) async throws {
        try dataDatabase.transactionSync { db in
            for remote in snapshot.subscriptions {
                let platform = MusicPlatformID(accountPlatform: account.platform)
                let reference = MusicNetworkPlaylistReference(platform: platform, remoteID: remote.remoteID, creator: remote.creator)
                let id = MusicCollectionsStore.networkID(reference)
                try db.execute("INSERT OR IGNORE INTO ios_music_network_references(scope,ref_id,position,platform,remote_id,name,creator,artwork,song_count) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM ios_music_network_references WHERE scope=?),?,?,?,?,?,?)",
                    [.text(scope), .text(id), .text(scope), .text(account.platform.rawValue), .text(remote.remoteID), .text(remote.name), .text(remote.creator), .text(remote.artwork), .integer(remote.count ?? 0)])
            }
            let rows = try db.query("SELECT ref_id,remote_id,rel_account_id FROM ios_music_network_references WHERE scope=? AND platform=?", [.text(scope), .text(account.platform.rawValue)]) {
                (try $0.text(0), try $0.text(1), try $0.optionalText(2))
            }
            for (id, remoteID, bound) in rows {
                guard bound == nil || bound == snapshot.accountID else { throw MusicServiceError.targetChanged }
                let remote = snapshot.subscriptions.first { $0.remoteID == remoteID }
                try db.execute("UPDATE ios_music_network_references SET revision=revision+CASE WHEN pending=0 AND present!=? THEN 1 ELSE 0 END,present=CASE WHEN pending=0 THEN ? ELSE present END,pending=CASE WHEN present=? THEN 0 ELSE pending END,rel_account_id=?,rel_baseline=?,rel_relation_id=? WHERE scope=? AND ref_id=?",
                    [.bool(remote != nil), .bool(remote != nil), .bool(remote != nil), .text(snapshot.accountID), .bool(remote != nil), .optional(remote?.relationID), .text(scope), .text(id)])
            }
        }
        let rows = try dataDatabase.readSync { db in
            try db.query("SELECT ref_id,remote_id,name,revision,present FROM ios_music_network_references WHERE scope=? AND platform=? AND pending=1 ORDER BY position", [.text(scope), .text(account.platform.rawValue)]) {
                (try $0.text(0), try $0.text(1), try $0.text(2), try $0.integer(3), try $0.bool(4))
            }
        }
        for (id, remoteID, name, revision, present) in rows {
            try authorization.check()
            let before = snapshot.subscriptions.first { $0.remoteID == remoteID }
            guard present != (before != nil) else { continue }
            let mutation = MusicSyncMutation(action: present ? .subscribe : .unsubscribe, collectionID: remoteID,
                name: present ? name : nil, beforeSubscription: before, directoryRevision: snapshot.revision)
            let fence = try makeFence(mutation, localID: id, localRevision: revision, account: account, snapshot: snapshot)
            let settled = try await dispatch(fence, account: account, snapshot: &snapshot, kinds: MusicLibrarySyncKind.allCases, authorization: authorization)
            if !settled {
                issues.append(.init(platform: account.platform, collectionID: id, code: "unconfirmed"))
                break
            }
        }
    }

    private static func uniqueMembers(_ input: [MusicSyncMember]) -> [MusicSyncMember] {
        var seen = Set<String>()
        return input.filter { seen.insert($0.nativeID).inserted }
    }

    private func acknowledge(_ selection: MusicLibrarySyncSelection, snapshot: MusicSyncSnapshot) throws {
        try dataDatabase.transactionSync { db in
            let ids = try db.query("SELECT collection_id FROM music_collections WHERE scope=?", [.text(scope)]) { try $0.text(0) }
            for id in ids {
                guard let collection = try MusicCollectionsStore.collection(db, scope: scope, id: id),
                      let kind = MusicLibrarySyncKind(rawValue: collection.kind), selection.kinds.contains(kind) else { continue }
                let bindings = try db.query("SELECT platform,account_id,remote_id FROM music_collection_bindings WHERE scope=? AND collection_id=?", [.text(scope), .text(id)]) {
                    (try $0.text(0), try $0.text(1), try $0.text(2))
                }
                let intents = try db.query("SELECT intent_key,present FROM music_collection_intents WHERE scope=? AND collection_id=? AND pending=1", [.text(scope), .text(id)]) {
                    (try $0.text(0), try $0.bool(1))
                }
                for binding in bindings where binding.0 == selection.platform.rawValue && binding.1 == snapshot.accountID {
                    guard let remote = snapshot.collections.first(where: { $0.id == binding.2 }) else { continue }
                    let members = Set(remote.members.compactMap { $0.song?.songID })
                    let key = MusicWireCodec.canonicalStrings([binding.0, binding.1, binding.2])
                    for (songID, present) in intents where members.contains(songID) == present {
                        let exists = try db.queryOne("SELECT 1 FROM music_collection_intent_acks WHERE scope=? AND collection_id=? AND intent_key=? AND ack_value=?", [.text(scope), .text(id), .text(songID), .text(key)]) { _ in true }
                        if exists != true {
                            try db.execute("INSERT INTO music_collection_intent_acks(scope,collection_id,intent_key,position,ack_value) VALUES(?,?,?,(SELECT coalesce(max(position)+1,0) FROM music_collection_intent_acks WHERE scope=? AND collection_id=? AND intent_key=?),?)",
                                [.text(scope), .text(id), .text(songID), .text(scope), .text(id), .text(songID), .text(key)])
                        }
                    }
                }
                let targets = try MusicSyncStore.read(db, scope: scope).selections.filter { $0.kinds.contains(kind) }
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
