// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowMusicPlatform
import MeowStorage

struct MusicSyncLedger: Sendable {
    var confirmation: MusicLibrarySyncConfirmation?
    var phase: MusicLibrarySyncState.Phase = .idle
    var selections: [MusicLibrarySyncSelection] = []
    var issues: [MusicLibrarySyncIssue] = []
    var scopes: [String: String] = [:]
    var automatic = MusicAutomaticLibrarySyncPreferences()
    var bindings: [String: (accountID: String, scope: String)] = [:]
    var intentRevision = 0
    var settledIntentRevision = 0
    var orderOnly: String?
    var relationshipPlatforms: [MusicAccountPlatform] = []
    var fences: [MusicSyncFence] = []
    mutating func update(_ platform: MusicAccountPlatform, _ change: (inout MusicLibrarySyncSelection) -> Void) {
        var rows = automatic.selections
        guard let i = rows.firstIndex(where: { $0.platform == platform }) else { return }
        let previous = rows[i]
        change(&rows[i])
        let changed = previous.pushKinds != rows[i].pushKinds || previous.accountScope != rows[i].accountScope
        if !rows[i].hasAnyEnabled {
            rows.remove(at: i)
            bindings.removeValue(forKey: platform.rawValue)
        }
        automatic = .init(revision: automatic.revision + (changed ? 1 : 0), selections: rows)
        selections = rows
    }
    mutating func abortOverwrite(_ platform: MusicAccountPlatform) {
        let pending = fences.filter { $0.platform == platform && $0.fromOverwrite }
        update(platform) { row in
            if row.overwriteFavoritesDigest != nil { row.favorites = pending.contains { $0.channel == .favorites } }
            if row.overwritePlaylistsDigest != nil { row.playlists = pending.contains { $0.channel == .playlist } }
            row.overwriteFavoritesDigest = nil
            row.overwritePlaylistsDigest = nil
            row.approvedConfirmationToken = nil
        }
    }
    mutating func revoke(_ platform: MusicAccountPlatform) {
        if confirmation?.platform == platform { confirmation = nil }
        abortOverwrite(platform)
    }
}

struct MusicSyncFence: Sendable {
    var index: Int
    let platform: MusicAccountPlatform
    let accountID: String
    let scope: String
    let localID: String
    let localRevision: Int
    var mutation: MusicSyncMutation
    var directoryIDs: [String] = []
    var acknowledgedID: String?
    var acknowledgedName: String?
    var fromOverwrite: Bool = false
    var channel: MusicLibrarySyncKind { mutation.before?.kind ?? .playlist }
}

enum MusicSyncStore {
    static func resetAccount(_ db: SQLiteConnection, scope: String, platform: MusicAccountPlatform) throws {
        var ledger = try read(db, scope: scope)
        let key: [SQLiteValue] = [.text(scope), .text(platform.rawValue)]
        let removed = try db.query("SELECT collection_id,account_id,remote_id FROM music_collection_bindings WHERE scope=? AND platform=?", key) {
            (try $0.text(0), try $0.text(1), try $0.text(2))
        }
        try db.execute("DELETE FROM music_collection_bindings WHERE scope=? AND platform=?", key)
        for (id, account, remote) in removed {
            let collection: [SQLiteValue] = [.text(scope), .text(id)]
            let identity = MusicWireCodec.canonicalStrings([platform.rawValue, account, remote])
            try db.execute("DELETE FROM music_collection_intent_acks WHERE scope=? AND collection_id=? AND ack_value=?", collection + [.text(identity)])
            try db.execute("DELETE FROM music_collection_intents WHERE scope=? AND collection_id=? AND present=0 AND NOT EXISTS(SELECT 1 FROM music_collection_bindings WHERE scope=? AND collection_id=? AND writable=1)", collection + collection)
        }
        try db.execute("DELETE FROM music_library_accounts WHERE scope=? AND platform=?", key)
        try db.execute("DELETE FROM music_sync_suppressed_remote_collections WHERE scope=? AND platform=?", key)
        try db.execute("DELETE FROM ios_music_sync_fences WHERE scope=? AND platform=?", key)
        try db.execute("DELETE FROM ios_music_network_references WHERE scope=? AND platform=? AND present=0", key)
        try db.execute("UPDATE ios_music_network_references SET rel_account_id=NULL,rel_baseline=NULL,rel_relation_id=NULL,rel_locator=NULL,intent_account_id=NULL,intent_present=NULL,pending=0,revision=revision+1 WHERE scope=? AND platform=? AND (rel_account_id IS NOT NULL OR intent_account_id IS NOT NULL OR pending=1)", key)

        if ledger.confirmation?.platform == platform { ledger.confirmation = nil }
        ledger.update(platform) { $0.favorites = false; $0.playlists = false }
        ledger.selections.removeAll { $0.platform == platform }
        ledger.bindings.removeValue(forKey: platform.rawValue)
        ledger.scopes.removeValue(forKey: platform.rawValue)
        ledger.fences.removeAll { $0.platform == platform }
        ledger.issues.removeAll { $0.platform == platform }
        if ledger.relationshipPlatforms.contains(platform) {
            ledger.relationshipPlatforms.removeAll { $0 == platform }
            if ledger.relationshipPlatforms.isEmpty { ledger.settledIntentRevision = ledger.intentRevision }
        }
        ledger.phase = ledger.fences.isEmpty && ledger.confirmation == nil ? .idle : .blocked
        try save(db, scope: scope, ledger: ledger)
    }

    static func state(_ db: SQLiteConnection, scope: String) throws -> MusicLibrarySyncState {
        try SQLiteDatabase.readSnapshot(db) { try readState($0, scope: scope) }
    }

    private static func readState(_ db: SQLiteConnection, scope: String) throws -> MusicLibrarySyncState {
        let ledger = try readLedger(db, scope: scope)
        let intents = try db.queryOne("SELECT count(*) FROM music_collection_intents WHERE scope=? AND pending=1", [.text(scope)]) { try $0.integer(0) }!
        let references = try db.queryOne("SELECT count(*) FROM ios_music_network_references WHERE scope=? AND pending=1 AND platform IN ('wy','tx','kg') AND intent_account_id IS NOT NULL", [.text(scope)]) { try $0.integer(0) }!
        return .init(selections: ledger.automatic.selections, phase: ledger.phase, pending: intents + references + ledger.fences.count,
                     unresolvedFences: ledger.fences.count, issues: ledger.issues, confirmation: ledger.confirmation)
    }

    static func ensureState(_ db: SQLiteConnection, scope: String) throws {
        try ensureLibraryStateRow(db, scope: scope)
        try db.execute("INSERT OR IGNORE INTO ios_music_sync_state(scope) VALUES(?)", [.text(scope)])
    }

    static func read(_ db: SQLiteConnection, scope: String) throws -> MusicSyncLedger {
        try SQLiteDatabase.readSnapshot(db) { try readLedger($0, scope: scope) }
    }

    private static func readLedger(_ db: SQLiteConnection, scope: String) throws -> MusicSyncLedger {
        var value = MusicSyncLedger()
        if let row = try db.queryOne("SELECT phase,auto_revision,auto_intent_revision,auto_settled_intent_revision,auto_order_only FROM ios_music_sync_state WHERE scope=?", [.text(scope)], map: {
            (try $0.text(0), try $0.integer(1), try $0.integer(2), try $0.integer(3), try $0.optionalText(4))
        }) {
            guard let phase = MusicLibrarySyncState.Phase(rawValue: row.0) else { throw MusicServiceError.corruptStorage }
            value.phase = phase
            value.automatic = .init(revision: row.1)
            value.intentRevision = row.2
            value.settledIntentRevision = row.3
            value.orderOnly = row.4
        }
        value.confirmation = try db.queryOne("SELECT confirmation_token,confirmation_code,confirmation_count,confirmation_platform,confirmation_account_id,confirmation_account_scope FROM ios_music_sync_state WHERE scope=? AND confirmation_token IS NOT NULL", [.text(scope)]) {
            guard let platform = MusicAccountPlatform(rawValue: try $0.text(3)) else { throw MusicServiceError.corruptStorage }
            return .init(token: try $0.text(0), code: try $0.text(1), count: try $0.integer(2), platform: platform, accountID: try $0.text(4), accountScope: try $0.text(5))
        }
        var automatic: [MusicLibrarySyncSelection] = []
        try db.scan("SELECT section,platform,favorites,playlists,account_id,account_scope,overwrite_favorites_digest,overwrite_playlists_digest,approved_confirmation_token FROM ios_music_sync_selections WHERE scope=? ORDER BY section,position", [.text(scope)]) {
            guard let platform = MusicAccountPlatform(rawValue: try $0.text(1)) else { throw MusicServiceError.corruptStorage }
            let selection = MusicLibrarySyncSelection(platform: platform, favorites: try $0.bool(2), playlists: try $0.bool(3), accountID: try $0.optionalText(4), accountScope: try $0.optionalText(5), overwriteFavoritesDigest: try $0.optionalText(6), overwritePlaylistsDigest: try $0.optionalText(7), approvedConfirmationToken: try $0.optionalText(8))
            if try $0.text(0) == "manual" { value.selections.append(selection) }
            else { automatic.append(selection) }
        }
        value.automatic = .init(revision: value.automatic.revision, selections: automatic)
        try db.scan("SELECT platform,account_scope FROM ios_music_sync_scopes WHERE scope=?", [.text(scope)]) { value.scopes[try $0.text(0)] = try $0.text(1) }
        try db.scan("SELECT platform,account_id,binding_scope FROM ios_music_sync_auto_bindings WHERE scope=?", [.text(scope)]) {
            value.bindings[try $0.text(0)] = (try $0.text(1), try $0.text(2))
        }
        value.issues = try db.query("SELECT platform,collection_id,code FROM ios_music_sync_issues WHERE scope=? ORDER BY position", [.text(scope)]) {
            .init(platform: try $0.optionalText(0).flatMap(MusicAccountPlatform.init(rawValue:)), collectionID: try $0.optionalText(1), code: try $0.text(2))
        }
        value.relationshipPlatforms = try db.query("SELECT platform FROM ios_music_sync_relationship_platforms WHERE scope=? ORDER BY position", [.text(scope)]) {
            guard let platform = MusicAccountPlatform(rawValue: try $0.text(0)) else { throw MusicServiceError.corruptStorage }
            return platform
        }
        value.fences = try db.query("SELECT fence_index,platform,account_id,fence_scope,local_id,local_revision,acknowledged_id,acknowledged_name,mut_id,mut_action,mut_collection_id,mut_name,mut_directory_revision,before_id,before_name,before_kind,before_writable,before_can_rename,before_can_delete,before_can_order,before_revision,before_sub_remote_id,before_sub_relation_id,before_sub_name,before_sub_creator,before_sub_artwork,before_sub_count,before_system_default,from_overwrite FROM ios_music_sync_fences WHERE scope=? ORDER BY fence_index", [.text(scope)]) { c in
            let index = try c.integer(0)
            guard let platform = MusicAccountPlatform(rawValue: try c.text(1)),
                  let action = MusicSyncMutation.Action(rawValue: try c.text(9)) else { throw MusicServiceError.corruptStorage }
            let before: MusicSyncCollection?
            if let id = try c.optionalText(13) {
                guard let kind = MusicLibrarySyncKind(rawValue: try c.text(15)) else { throw MusicServiceError.corruptStorage }
                before = .init(id: id, name: try c.text(14), kind: kind, writable: try c.bool(16), canRename: try c.bool(17),
                    canDelete: try c.bool(18), canOrder: try c.bool(19), systemDefault: try c.bool(27), members: try fenceMembers(db, scope: scope, index: index, set: "before"), revision: try c.text(20))
            } else { before = nil }
            let subscription: MusicSyncSubscription?
            if let id = try c.optionalText(21) {
                subscription = .init(remoteID: id, relationID: try c.text(22), name: try c.text(23), creator: try c.text(24), artwork: try c.text(25), count: try c.optionalInteger(26))
            } else { subscription = nil }
            return MusicSyncFence(index: index, platform: platform, accountID: try c.text(2), scope: try c.text(3),
                localID: try c.text(4), localRevision: try c.integer(5), mutation: .init(id: try c.uuid(8), action: action,
                    collectionID: try c.optionalText(10), name: try c.optionalText(11), before: before, beforeSubscription: subscription,
                    directoryRevision: try c.text(12), members: try fenceMembers(db, scope: scope, index: index, set: "mutation")),
                directoryIDs: try fenceMembers(db, scope: scope, index: index, set: "directory").map(\.nativeID),
                acknowledgedID: try c.optionalText(6), acknowledgedName: try c.optionalText(7), fromOverwrite: try c.bool(28))
        }
        return value
    }

    private static func fenceMembers(_ db: SQLiteConnection, scope: String, index: Int, set: String) throws -> [MusicSyncMember] {
        try db.query("SELECT native_id,occurrence_id FROM ios_music_sync_fence_members WHERE scope=? AND fence_index=? AND member_set=? ORDER BY position", [.text(scope), .integer(index), .text(set)]) {
            .init(nativeID: try $0.text(0), occurrenceID: try $0.optionalText(1) ?? "", hasMetadata: false, song: nil)
        }
    }

    static func saveFence(_ db: SQLiteConnection, scope: String, fence: MusicSyncFence) throws {
        try ensureState(db, scope: scope)
        let before = fence.mutation.before
        let subscription = fence.mutation.beforeSubscription
        let columns = ["scope", "fence_index", "platform", "account_id", "fence_scope", "local_id", "local_revision", "acknowledged_id", "acknowledged_name", "mut_id", "mut_action", "mut_collection_id", "mut_name", "mut_directory_revision", "before_id", "before_name", "before_kind", "before_writable", "before_can_rename", "before_can_delete", "before_can_order", "before_revision", "before_sub_remote_id", "before_sub_relation_id", "before_sub_name", "before_sub_creator", "before_sub_artwork", "before_sub_count", "before_system_default", "from_overwrite"]
        let values: [SQLiteValue] = [.text(scope), .integer(fence.index), .text(fence.platform.rawValue), .text(fence.accountID), .text(fence.scope),
            .text(fence.localID), .integer(fence.localRevision), .optional(fence.acknowledgedID), .optional(fence.acknowledgedName),
            .text(fence.mutation.id.uuidString), .text(fence.mutation.action.rawValue), .optional(fence.mutation.collectionID), .optional(fence.mutation.name),
            .text(fence.mutation.directoryRevision), .optional(before?.id), .optional(before?.name), .optional(before?.kind.rawValue),
            .optional(before?.writable), .optional(before?.canRename), .optional(before?.canDelete), .optional(before?.canOrder), .optional(before?.revision),
            .optional(subscription?.remoteID), .optional(subscription?.relationID), .optional(subscription?.name), .optional(subscription?.creator), .optional(subscription?.artwork), .optional(subscription?.count), .optional(before?.systemDefault), .bool(fence.fromOverwrite)]
        try db.upsert("ios_music_sync_fences", columns: columns, values: values, key: ["scope", "fence_index"])
        for (set, members) in [("mutation", fence.mutation.members), ("before", before?.members ?? []),
                               ("directory", fence.directoryIDs.map { MusicSyncMember(nativeID: $0, occurrenceID: "", hasMetadata: false, song: nil) })] {
            try db.execute("DELETE FROM ios_music_sync_fence_members WHERE scope=? AND fence_index=? AND member_set=?", [.text(scope), .integer(fence.index), .text(set)])
            for (position, member) in members.enumerated() {
                try db.execute("INSERT INTO ios_music_sync_fence_members(scope,fence_index,member_set,position,native_id,occurrence_id) VALUES(?,?,?,?,?,?)",
                    [.text(scope), .integer(fence.index), .text(set), .integer(position), .text(member.nativeID), .optional(member.occurrenceID.isEmpty ? nil : member.occurrenceID)])
            }
        }
    }

    static func removeFence(_ db: SQLiteConnection, scope: String, index: Int) throws {
        try db.execute("DELETE FROM ios_music_sync_fences WHERE scope=? AND fence_index=?", [.text(scope), .integer(index)])
    }

    static func nextFenceIndex(_ db: SQLiteConnection, scope: String) throws -> Int {
        try db.queryOne("SELECT coalesce(max(fence_index)+1,0) FROM ios_music_sync_fences WHERE scope=?", [.text(scope)]) { try $0.integer(0) }!
    }

    static func save(_ db: SQLiteConnection, scope: String, ledger: MusicSyncLedger) throws {
        try ensureState(db, scope: scope)
        try db.upsert("ios_music_sync_state", columns: ["scope", "phase", "auto_revision", "auto_intent_revision", "auto_settled_intent_revision", "auto_order_only"],
            values: [.text(scope), .text(ledger.phase.rawValue), .integer(ledger.automatic.revision), .integer(ledger.intentRevision), .integer(ledger.settledIntentRevision), .optional(ledger.orderOnly)], key: ["scope"])
        let confirmation = ledger.confirmation
        try db.execute("UPDATE ios_music_sync_state SET confirmation_token=?,confirmation_code=?,confirmation_count=?,confirmation_platform=?,confirmation_account_id=?,confirmation_account_scope=? WHERE scope=?", [
            .optional(confirmation?.token), .optional(confirmation?.code), .optional(confirmation?.count), .optional(confirmation?.platform.rawValue),
            .optional(confirmation?.accountID), .optional(confirmation?.accountScope), .text(scope)])
        for (section, values) in [("manual", ledger.selections), ("automatic", ledger.automatic.selections)] {
            try db.execute("DELETE FROM ios_music_sync_selections WHERE scope=? AND section=?", [.text(scope), .text(section)])
            for (position, selection) in values.enumerated() {
                try db.execute("INSERT INTO ios_music_sync_selections(scope,section,position,platform,favorites,playlists,account_id,account_scope,approved_confirmation_token,overwrite_favorites_digest,overwrite_playlists_digest) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                    [.text(scope), .text(section), .integer(position), .text(selection.platform.rawValue), .bool(selection.favorites), .bool(selection.playlists), .optional(selection.accountID), .optional(selection.accountScope), .optional(section == "automatic" ? selection.approvedConfirmationToken : nil), .optional(section == "automatic" ? selection.overwriteFavoritesDigest : nil), .optional(section == "automatic" ? selection.overwritePlaylistsDigest : nil)])
            }
        }
        try db.execute("DELETE FROM ios_music_sync_scopes WHERE scope=?", [.text(scope)])
        for (platform, accountScope) in ledger.scopes { try db.execute("INSERT INTO ios_music_sync_scopes(scope,platform,account_scope) VALUES(?,?,?)", [.text(scope), .text(platform), .text(accountScope)]) }
        try db.execute("DELETE FROM ios_music_sync_auto_bindings WHERE scope=?", [.text(scope)])
        for (platform, binding) in ledger.bindings { try db.execute("INSERT INTO ios_music_sync_auto_bindings(scope,platform,account_id,binding_scope) VALUES(?,?,?,?)", [.text(scope), .text(platform), .text(binding.accountID), .text(binding.scope)]) }
        try db.execute("DELETE FROM ios_music_sync_issues WHERE scope=?", [.text(scope)])
        for (position, issue) in ledger.issues.enumerated() { try db.execute("INSERT INTO ios_music_sync_issues(scope,position,platform,collection_id,code) VALUES(?,?,?,?,?)", [.text(scope), .integer(position), .optional(issue.platform?.rawValue), .optional(issue.collectionID), .text(issue.code)]) }
        try db.execute("DELETE FROM ios_music_sync_relationship_platforms WHERE scope=?", [.text(scope)])
        for (position, platform) in ledger.relationshipPlatforms.enumerated() { try db.execute("INSERT INTO ios_music_sync_relationship_platforms(scope,position,platform) VALUES(?,?,?)", [.text(scope), .integer(position), .text(platform.rawValue)]) }
    }

    static func localMutation(_ db: SQLiteConnection, scope: String, collectionID: String, orderOnly: Bool = false, relationshipPlatform: MusicAccountPlatform? = nil) throws {
        try ensureState(db, scope: scope)
        let settled = try db.queryOne("SELECT auto_intent_revision=auto_settled_intent_revision FROM ios_music_sync_state WHERE scope=?", [.text(scope)]) { try $0.bool(0) }!
        let priorOrder = try db.queryOne("SELECT auto_order_only FROM ios_music_sync_state WHERE scope=?", [.text(scope)]) { try $0.optionalText(0) } ?? nil
        let priorRelationships = try db.queryOne("SELECT 1 FROM ios_music_sync_relationship_platforms WHERE scope=? LIMIT 1", [.text(scope)]) { _ in true } == true
        try db.execute("UPDATE ios_music_sync_state SET auto_intent_revision=auto_intent_revision+1,auto_order_only=? WHERE scope=?", [.optional(orderOnly && (settled || priorOrder == collectionID) && relationshipPlatform == nil ? collectionID : nil), .text(scope)])
        if relationshipPlatform == nil || settled {
            try db.execute("DELETE FROM ios_music_sync_relationship_platforms WHERE scope=?", [.text(scope)])
        }
        if let platform = relationshipPlatform, settled || priorRelationships {
            try db.execute("INSERT INTO ios_music_sync_relationship_platforms(scope,position,platform) SELECT ?,(SELECT coalesce(max(position)+1,0) FROM ios_music_sync_relationship_platforms WHERE scope=?),? WHERE NOT EXISTS(SELECT 1 FROM ios_music_sync_relationship_platforms WHERE scope=? AND platform=?)", [.text(scope), .text(scope), .text(platform.rawValue), .text(scope), .text(platform.rawValue)])
        }
    }
}
