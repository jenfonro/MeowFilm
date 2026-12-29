// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowMusicPlatform
import MeowStorage
import MeowRuntime

public enum MusicSyncConfirmationKind: String, Sendable, Equatable { case favorites, playlists, all }
public enum MusicSyncDiffAction: String, Sendable, Equatable { case createPlaylist, updatePlaylist, deletePlaylist, clearDefaultCollection, updateFavorites, subscribeNetwork, unsubscribeNetwork, deleteLocalPlaylist, bulkRemoteRemove, add, remove, deleteWithPlaylist, clearWithDefaultCollection }

public struct MusicSyncConfirmationPreview: Sendable, Equatable {
    public enum Mode: String, Sendable { case overwriteRemote, destructiveSync }
    public let mode: Mode
    public let platform: MusicAccountPlatform
    public let accountID: String
    public let accountScope: String
    public let kind: MusicSyncConfirmationKind
    public let planDigest: String
    public let warningText: String
    public let groups: [MusicSyncDiffGroup]
    init(mode: Mode, platform: MusicAccountPlatform, accountID: String, accountScope: String,
                kind: MusicSyncConfirmationKind, planDigest: String, warningText: String, groups: [MusicSyncDiffGroup]) {
        self.mode=mode; self.platform=platform; self.accountID=accountID; self.accountScope=accountScope
        self.kind=kind; self.planDigest=planDigest; self.warningText=warningText; self.groups=groups
    }
}
public struct MusicSyncDiffGroup: Sendable, Equatable, Identifiable {
    public let id: String; public let title: String; public let action: MusicSyncDiffAction; public let targetPlatform: MusicAccountPlatform
    public let badgeText: String; public let summaryText: String; public let songs: [MusicSyncDiffSong]
    public init(id:String,title:String,action:MusicSyncDiffAction,targetPlatform:MusicAccountPlatform,badgeText:String,summaryText:String,songs:[MusicSyncDiffSong]=[]) {
        self.id=id; self.title=title; self.action=action; self.targetPlatform=targetPlatform; self.badgeText=badgeText; self.summaryText=summaryText; self.songs=songs
    }
}
public struct MusicSyncDiffSong: Sendable, Equatable, Identifiable {
    public let id:String; public let songID:String; public let title:String; public let artist:String; public let action:MusicSyncDiffAction; public let targetPlatform:MusicAccountPlatform
    public init(id:String,songID:String,title:String,artist:String,action:MusicSyncDiffAction,targetPlatform:MusicAccountPlatform) {
        self.id=id; self.songID=songID; self.title=title; self.artist=artist; self.action=action; self.targetPlatform=targetPlatform
    }
}

struct MusicSyncBinding {
    let localID: String
    let index: Int
    let remoteID: String
    let writable: Bool
    let name: String?
    let baseline: [String]
    let map: [String: String]

    static func read(_ db: SQLiteConnection, scope: String, platform: MusicAccountPlatform, accountID: String) throws -> [Self] {
        let rows = try db.query("SELECT collection_id,binding_index,remote_id,writable,name FROM music_collection_bindings WHERE scope=? AND platform=? AND account_id=? ORDER BY remote_id",
            [.text(scope), .text(platform.rawValue), .text(accountID)]) {
            (try $0.text(0), try $0.integer(1), try $0.text(2), try $0.bool(3), try $0.optionalText(4))
        }
        return try rows.map { row in
            let key: [SQLiteValue] = [.text(scope), .text(row.0), .integer(row.1)]
            let baseline = try db.query("SELECT native_id FROM music_collection_binding_baseline WHERE scope=? AND collection_id=? AND binding_index=? ORDER BY position", key) { try $0.text(0) }
            let map = try db.query("SELECT remote_entry_id,song_id FROM music_collection_binding_map WHERE scope=? AND collection_id=? AND binding_index=?", key) { (try $0.text(0), try $0.text(1)) }
            return .init(localID: row.0, index: row.1, remoteID: row.2, writable: row.3, name: row.4,
                         baseline: baseline, map: Dictionary(uniqueKeysWithValues: map))
        }
    }
}

struct MusicSyncCollectionTarget: Sendable {
    let localID: String
    let revision: Int
    let remote: MusicSyncCollection?
    let title: String
    let delete: Bool
    let rename: Bool
    let desired: [MusicSyncMember]

    static func build(_ db: SQLiteConnection, scope: String, platform: MusicAccountPlatform,
                      local: MusicCollection?, remote: MusicSyncCollection?, binding: MusicSyncBinding?) throws -> Self {
        guard let local, !local.deleted else {
            guard let remote else { throw MusicServiceError.invalidRequest }
            return .init(localID: local?.id ?? "remote:" + remote.id, revision: local?.revision ?? 0,
                         remote: remote, title: remote.name, delete: true, rename: false, desired: [])
        }
        var mapped: [String: [MusicSyncMember]] = [:]
        for member in remote?.members ?? [] {
            if let id = try MusicSyncPlan.match(db, member, binding: binding) {
                mapped[id, default: []].append(member)
            }
        }
        let rows = try MusicSongStore.readSongs(db, ids: Set(local.order))
        let exclusions = try MusicExclusionService.read(db, scope: scope)
        var desired: [MusicSyncMember] = []
        for id in local.order {
            if let existing = mapped[id] { desired += existing; continue }
            guard let song = rows[id] else { throw MusicServiceError.corruptStorage }
            var excluded = exclusions.filter { $0.songID == id }
            if let primary = song.sources.first?.sourceKey, song.sources.allSatisfy({ source in excluded.contains { $0.sourceKey == source.sourceKey } }) {
                excluded.removeAll { $0.sourceKey == primary }
            }
            if let source = song.sources.first(where: { source in
                source.platform == platform.rawValue && !excluded.contains { exclusion in
                    exclusion.sourceKey.map { $0 == source.sourceKey } ?? (exclusion.provider == "official:" + platform.rawValue && exclusion.platform == source.platform)
                }
            }) {
                desired.append(.init(nativeID: source.nativeID, occurrenceID: source.nativeID, hasMetadata: true, song: song))
            }
        }
        let rename = remote?.canRename == true && remote?.name != local.title && !local.renameConflict
        return .init(localID: local.id, revision: local.revision, remote: remote, title: local.title, delete: false, rename: rename, desired: desired)
    }

    func diff(_ platform: MusicAccountPlatform) -> MusicSyncDiffGroup? {
        let current = remote?.members ?? []
        let clear = remote?.systemDefault == true
        let favorites = remote?.kind == .favorites
        let desiredIDs = Set(desired.map(\.nativeID)), currentIDs = Set(current.map(\.nativeID))
        var changes: [MusicSyncDiffSong] = []
        for member in current where !desiredIDs.contains(member.nativeID) {
            let action: MusicSyncDiffAction = delete ? (clear ? .clearWithDefaultCollection : .deleteWithPlaylist) : .remove
            changes.append(.init(id: "remove:" + member.occurrenceID, songID: member.nativeID, title: member.song?.title.nonEmptySyncTitle ?? member.nativeID,
                                 artist: member.song?.artistText ?? "", action: action, targetPlatform: platform))
        }
        for member in desired where !currentIDs.contains(member.nativeID) {
            changes.append(.init(id: "add:" + member.nativeID, songID: member.nativeID, title: member.song?.title.nonEmptySyncTitle ?? member.nativeID,
                                 artist: member.song?.artistText ?? "", action: .add, targetPlatform: platform))
        }
        let order = remote?.canOrder == true && current.map(\.nativeID) != desired.map(\.nativeID)
        guard delete || rename || order || remote == nil || !changes.isEmpty else { return nil }
        let action: MusicSyncDiffAction
        let badge: String
        if delete { action = clear ? .clearDefaultCollection : .deletePlaylist; badge = clear ? "清空歌曲" : "删除歌单" }
        else if remote == nil { action = .createPlaylist; badge = "新增歌单" }
        else { action = favorites ? .updateFavorites : .updatePlaylist; badge = favorites ? "更新收藏" : "更新歌单" }
        let summary = (rename ? "\(remote!.name) → \(title) · " : "") + (order && changes.isEmpty ? "调整顺序" : "\(changes.count) 首")
        return .init(id: localID, title: title, action: action, targetPlatform: platform, badgeText: badge, summaryText: summary, songs: changes)
    }
}

private extension String {
    var nonEmptySyncTitle: String? { isEmpty ? nil : self }
}

struct MusicSyncRelationshipTarget: Sendable {
    let localID: String
    let revision: Int
    let remoteID: String
    let title: String
    let before: MusicSyncSubscription?
    var locator: RuntimeValue?
}

struct OverwriteExecutionPlan: Sendable {
    let preview: MusicSyncConfirmationPreview
    let collections: [MusicSyncCollectionTarget]
    let relationships: [MusicSyncRelationshipTarget]
}

enum MusicSyncPlan {
    static func match(_ db: SQLiteConnection, _ member: MusicSyncMember, binding: MusicSyncBinding?) throws -> String? {
        if let id = binding?.map[member.occurrenceID] { return id }
        guard let song = member.song else { throw MusicServiceError.upstreamInvalid }
        if !song.songID.isEmpty { return song.songID }
        var owners = Set<String>()
        for source in song.sources {
            if let id = try db.queryOne("SELECT song_id FROM music_song_sources WHERE source_key=?", [.text(source.sourceKey)], map: { try $0.text(0) }) {
                owners.insert(id)
            }
        }
        guard owners.count <= 1 else { throw MusicServiceError.songIDConflict }
        if let id = owners.first { return id }
        guard let key = song.recording.lookupKey else { return nil }
        let candidates = try db.query("SELECT song_id FROM music_songs WHERE match_key=?", [.text(key)]) { try $0.text(0) }
        return candidates.count == 1 ? candidates[0] : nil
    }

    static func targets(_ db: SQLiteConnection, scope: String, platform: MusicAccountPlatform,
                        snapshot: MusicSyncSnapshot, kinds: [MusicLibrarySyncKind], overwrite: Bool) throws -> [MusicSyncCollectionTarget] {
        let bindings = try MusicSyncBinding.read(db, scope: scope, platform: platform, accountID: snapshot.accountID)
        let ids = try db.query("SELECT collection_id FROM music_collections WHERE scope=? ORDER BY collection_id", [.text(scope)]) { try $0.text(0) }
        var result: [MusicSyncCollectionTarget] = []
        var seen = Set<String>()
        for id in ids {
            guard let local = try MusicCollectionsStore.collection(db, scope: scope, id: id),
                  let kind = MusicLibrarySyncKind(rawValue: local.kind), kinds.contains(kind) else { continue }
            let binding = bindings.first { $0.localID == id }
            let remote = snapshot.collections.first { kind == .favorites ? $0.kind == .favorites : $0.id == binding?.remoteID }
            if let remote { seen.insert(remote.id) }
            if remote == nil {
                if let binding, snapshot.directoryIDs.contains(binding.remoteID) { continue }
                if local.deleted || kind == .favorites { continue }
            }
            result.append(try .build(db, scope: scope, platform: platform, local: local, remote: remote, binding: binding))
        }
        if overwrite && kinds.contains(.playlist) {
            for remote in snapshot.collections.sorted(by: { $0.id < $1.id }) where remote.kind == .playlist && !seen.contains(remote.id) {
                if remote.systemDefault && remote.members.isEmpty { continue }
                result.append(try .build(db, scope: scope, platform: platform, local: nil, remote: remote, binding: nil))
            }
        }
        return result
    }

    static func relationships(_ db: SQLiteConnection, scope: String, platform: MusicAccountPlatform, snapshot: MusicSyncSnapshot,
                              overwrite: Bool) throws -> [MusicSyncRelationshipTarget] {
        let rows = try db.query("SELECT ref_id,remote_id,name,revision,present,intent_account_id,intent_present,rel_relation_id FROM ios_music_network_references WHERE scope=? AND platform=? ORDER BY remote_id", [.text(scope), .text(platform.rawValue)]) {
            (try $0.text(0), try $0.text(1), try $0.text(2), try $0.integer(3), try $0.bool(4), try $0.optionalText(5), try $0.optionalBool(6), try $0.optionalText(7))
        }
        var result: [MusicSyncRelationshipTarget] = []
        for row in rows {
            let before = snapshot.subscriptions.first { $0.remoteID == row.1 }
            guard row.4 != (before != nil) else { continue }
            if !overwrite {
                guard row.5 == snapshot.accountID, row.6 == row.4 else { continue }
                if let before, row.7 != before.relationID { throw MusicServiceError.targetChanged }
            }
            guard !snapshot.ownedCollectionIDs.contains(row.1) else { throw MusicServiceError.targetChanged }
            result.append(.init(localID: row.0, revision: row.3, remoteID: row.1, title: before?.name ?? row.2, before: before))
        }
        if overwrite {
            let ids = Set(rows.map { $0.1 })
            for remote in snapshot.subscriptions where !ids.contains(remote.remoteID) {
                let ref = MusicNetworkPlaylistReference(platform: .init(accountPlatform: platform), remoteID: remote.remoteID)
                result.append(.init(localID: MusicCollectionsStore.networkID(ref), revision: 0, remoteID: remote.remoteID, title: remote.name, before: remote))
            }
        }
        return result.sorted { $0.remoteID < $1.remoteID }
    }

    static func overwrite(platform: MusicAccountPlatform, accountScope: String, kind: MusicLibrarySyncKind, snapshot: MusicSyncSnapshot,
                          collections: [MusicSyncCollectionTarget], relationships: [MusicSyncRelationshipTarget]) throws -> OverwriteExecutionPlan {
        var groups = collections.compactMap { $0.diff(platform) }
        var evidence: [String] = []
        for row in snapshot.directory where row["kind"].stringValue == kind.rawValue {
            evidence.append("directory:" + musicSHA256Hex(try RuntimeJSON.encode(row)))
        }
        for remote in snapshot.collections where remote.kind == kind { evidence.append("collection:" + remote.revision) }
        if kind == .playlist {
            for row in snapshot.rawSubscriptions { evidence.append("subscription:" + musicSHA256Hex(try RuntimeJSON.encode(row))) }
        }
        for target in collections {
            let action = target.delete ? "delete" : target.remote == nil ? "create" : target.rename ? "rename" : "update"
            evidence.append(MusicWireCodec.canonicalStrings([action, target.localID, target.remote?.id ?? "", target.title] + target.desired.map(\.nativeID)))
        }
        for item in relationships {
            let subscribe = item.before == nil
            let signature = try item.locator.map { musicSHA256Hex(try RuntimeJSON.encode($0["locator"])) } ?? ""
            evidence.append(MusicWireCodec.canonicalStrings([subscribe ? "subscribe" : "unsubscribe", item.remoteID, item.title, signature]))
            groups.append(.init(id: item.localID, title: item.title, action: subscribe ? .subscribeNetwork : .unsubscribeNetwork,
                                targetPlatform: platform, badgeText: subscribe ? "订阅歌单" : "退订歌单", summaryText: platform.title))
        }
        let digest = musicSHA256Hex(MusicWireCodec.canonicalStrings([platform.rawValue, snapshot.accountID, accountScope, kind.rawValue] + evidence.sorted()))
        let preview = MusicSyncConfirmationPreview(mode: .overwriteRemote, platform: platform, accountID: snapshot.accountID, accountScope: accountScope,
            kind: kind == .favorites ? .favorites : .playlists, planDigest: digest, warningText: "将以本地内容覆盖平台，可能删除歌单、退订或清空平台歌曲。", groups: groups)
        return .init(preview: preview, collections: collections, relationships: relationships)
    }

    static func warning(_ db: SQLiteConnection, scope: String, selection: MusicLibrarySyncSelection, snapshot: MusicSyncSnapshot) throws
        -> (MusicLibrarySyncConfirmation, MusicSyncConfirmationPreview)? {
        let platform = selection.platform
        guard let accountScope = selection.accountScope, selection.accountID == snapshot.accountID else { throw MusicServiceError.confirmationExpired }
        let bindings = try MusicSyncBinding.read(db, scope: scope, platform: platform, accountID: snapshot.accountID)
        var known: [(MusicSyncBinding, MusicCollection)] = []
        for binding in bindings where binding.writable {
            guard let local = try MusicCollectionsStore.collection(db, scope: scope, id: binding.localID), !local.deleted,
                  let kind = MusicLibrarySyncKind(rawValue: local.kind), selection.pushKinds.contains(kind) else { continue }
            known.append((binding, local))
        }
        let missing = known.filter { !snapshot.directoryIDs.contains($0.0.remoteID) }.count
        var empty = missing > 0 && missing == known.count
        var groups: [MusicSyncDiffGroup] = []
        var evidence: [String] = []
        var count = 0
        for (binding, local) in known {
            let remote = snapshot.collections.first { $0.id == binding.remoteID }
            let removed: [String]
            if let remote {
                let present = Set(try remote.members.compactMap { try match(db, $0, binding: binding) })
                removed = Set(binding.baseline.compactMap { binding.map[$0] }).subtracting(present).sorted()
                let cleared = !binding.baseline.isEmpty && remote.members.isEmpty
                guard cleared || removed.count >= 20 else { continue }
                empty = empty || cleared
                count += removed.count
            } else {
                guard !snapshot.directoryIDs.contains(binding.remoteID), missing == known.count || missing >= 20 else { continue }
                removed = local.order
                count += 1
            }
            let rows = try MusicSongStore.readSongs(db, ids: Set(removed))
            let songs = try removed.map { id -> MusicSyncDiffSong in
                guard let song = rows[id] else { throw MusicServiceError.corruptStorage }
                return .init(id: id, songID: id, title: song.title, artist: song.artistText, action: remote == nil ? .deleteWithPlaylist : .remove, targetPlatform: platform)
            }
            let others = try db.queryOne("SELECT 1 FROM music_collection_bindings WHERE scope=? AND collection_id=? AND platform<>? LIMIT 1", [.text(scope), .text(local.id), .text(platform.rawValue)]) { _ in true } == true
            let badge = remote == nil ? (others ? "平台歌单缺失" : "删除本地歌单") : "平台移出歌曲"
            groups.append(.init(id: local.id, title: local.title, action: remote == nil ? .deleteLocalPlaylist : .bulkRemoteRemove,
                                targetPlatform: platform, badgeText: badge, summaryText: "\(songs.count) 首", songs: songs))
            evidence.append(MusicWireCodec.canonicalStrings([binding.remoteID, remote?.revision ?? "", local.id, String(local.revision)] + removed.sorted()))
        }
        guard !groups.isEmpty else { return nil }
        let code = empty ? "emptyRemote" : "bulkRemoteDelete"
        let digest = musicSHA256Hex(MusicWireCodec.canonicalStrings([platform.rawValue, snapshot.accountID, accountScope, code] + evidence.sorted()))
        return (.init(token: digest, code: code, count: count, platform: platform, accountID: snapshot.accountID, accountScope: accountScope),
                .init(mode: .destructiveSync, platform: platform, accountID: snapshot.accountID, accountScope: accountScope,
                      kind: .all, planDigest: digest, warningText: "平台内容异常减少，继续同步可能移除本地及其他同步平台的内容。", groups: groups))
    }
}
