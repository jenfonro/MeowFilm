// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowMusicPlatform
import MeowRuntime
import Synchronization

struct MusicSyncMember: Equatable, Sendable {
    let nativeID: String
    let occurrenceID: String
    let hasMetadata: Bool
    var song: MusicSong?
}

struct MusicSyncCollection: Equatable, Sendable {
    let id: String
    let name: String
    let kind: MusicLibrarySyncKind
    let writable: Bool
    let canRename: Bool
    let canDelete: Bool
    let canOrder: Bool
    let systemDefault: Bool
    var members: [MusicSyncMember]
    let revision: String
}

struct MusicSyncSubscription: Equatable, Sendable {
    let remoteID: String
    let relationID: String
    let name: String
    let creator: String
    let artwork: String
    let count: Int?
}

struct MusicSyncSnapshot: Sendable {
    let accountID: String
    var collections: [MusicSyncCollection]
    var subscriptions: [MusicSyncSubscription]
    var revision: String
    var ownedCollectionIDs: [String]
    var directoryIDs: [String]
    var directory: [RuntimeValue]
    var includesSubscriptions: Bool
    var rawCollections: [String: RuntimeValue]
    var rawSubscriptions: [RuntimeValue]

    mutating func patch(_ readback: Self, collectionID: String?) {
        directory = readback.directory
        revision = readback.revision
        directoryIDs = readback.directoryIDs
        ownedCollectionIDs = readback.ownedCollectionIDs
        if let collectionID {
            collections.removeAll { $0.id == collectionID }
            collections += readback.collections.filter { $0.id == collectionID }
            rawCollections[collectionID] = readback.rawCollections[collectionID]
        } else {
            subscriptions = readback.subscriptions
            rawSubscriptions = readback.rawSubscriptions
            includesSubscriptions = true
        }
    }
}

struct MusicSyncMutation: Sendable {
    enum Action: String, Sendable {
        case create, rename, delete, add, remove, order, subscribe, unsubscribe
        var isSubscription: Bool { self == .subscribe || self == .unsubscribe }
    }
    let id: UUID
    let action: Action
    var collectionID: String?
    var name: String?
    var before: MusicSyncCollection?
    var beforeSubscription: MusicSyncSubscription?
    var subscriptionTarget: RuntimeValue?
    var directoryRevision: String
    var members: [MusicSyncMember]
    init(id: UUID = UUID(), action: Action, collectionID: String? = nil, name: String? = nil,
         before: MusicSyncCollection? = nil, beforeSubscription: MusicSyncSubscription? = nil,
         directoryRevision: String = "", members: [MusicSyncMember] = []) {
        self.id = id
        self.action = action
        self.collectionID = collectionID
        self.name = name
        self.before = before
        self.beforeSubscription = beforeSubscription
        self.directoryRevision = directoryRevision
        self.members = members
    }
}

enum MusicSyncWriteResult: Sendable {
    case acknowledged(id: String?, name: String?, dirID: String?)
    case notDispatched(MusicServiceError)
    case rejected(MusicServiceError)
    case unconfirmed
}

struct MusicSyncAdapter: Sendable {
    let accountSessions: MusicAccountSessionService
    let client: MusicPlatformClient

    static func collectionRevision(for row: RuntimeValue) throws -> String {
        let signature = RuntimeValue.object([
            "id": row[music: "id"], "name": row[music: "name"], "kind": row[music: "kind"],
            "writable": row[music: "writable"], "owner": row[music: "owner"],
            "systemDefault": row[music: "systemDefault"], "locator": row[music: "locator"],
            "members": .array(row[music: "members"].musicArray.map {
                .object(["id": $0[music: "id"], "key": $0[music: "key"], "sort": $0[music: "sort"]])
            })
        ])
        return musicSHA256Hex(try RuntimeJSON.encode(signature))
    }

    static func directoryRevision(for directory: [RuntimeValue]) throws -> String {
        let facts = RuntimeValue.array(directory.map { row in
            .object([
                "id": row[music: "id"], "name": row[music: "name"],
                "kind": row[music: "kind"], "owned": row[music: "owned"], "writable": row[music: "writable"],
                "ownerId": row[music: "ownerId"], "count": row[music: "count"], "locator": row[music: "locator"]
            ])
        })
        return musicSHA256Hex(try RuntimeJSON.encode(facts))
    }

    static func occurrenceKey(nativeID: String, occurrence: Int) throws -> String {
        let encoded = String(decoding: try RuntimeJSON.encode(.string(nativeID)), as: UTF8.self)
        return "[\(encoded),\(occurrence)]"
    }

    func call(_ account: MusicAccountSnapshot, _ operation: String, _ parameters: RuntimeObject = [:],
              authorization: MusicQueueAuthorization) async throws -> RuntimeValue {
        try authorization.check()
        return try await accountSessions.perform(account: account) {
            try await client.request(platform: account.platform.rawValue, operation: operation, parameters: parameters,
                authorize: { try authorization.check() })
        }
    }

    func read(_ account: MusicAccountSnapshot, kinds: [MusicLibrarySyncKind], subscriptionsOnly: Bool = false, collectionID: String? = nil,
              authorization: MusicQueueAuthorization) async throws -> MusicSyncSnapshot {
        var parameters: RuntimeObject = ["kinds": .array(kinds.map { .string($0.rawValue) })]
        if subscriptionsOnly { parameters = ["subscriptionsOnly": .bool(true)] }
        if let collectionID { parameters = ["collectionId": .string(collectionID)] }
        let value = try await call(account, "sync.read", parameters, authorization: authorization)
        let accountID = try value[music: "accountId"].musicRequiredText()
        guard accountID == account.userID else { throw MusicServiceError.targetChanged }
        var rawCollections: [String: RuntimeValue] = [:]
        let collections = try value[music: "collections"].musicRequiredArray().map { row -> MusicSyncCollection in
            guard let kind = MusicLibrarySyncKind(rawValue: try row[music: "kind"].musicRequiredText()) else { throw MusicServiceError.upstreamInvalid }
            let id = try row[music: "id"].musicRequiredText()
            rawCollections[id] = row
            let writable = row[music: "writable"].musicBool
            let members = try row[music: "members"].musicRequiredArray().map {
                MusicSyncMember(nativeID: try $0[music: "id"].musicRequiredText(), occurrenceID: try $0[music: "key"].musicRequiredText(),
                                hasMetadata: $0[music: "hasMetadata"].musicBool, song: try MusicWireCodec.song($0[music: "song"]))
            }
            return .init(id: id, name: row[music: "name"].musicText, kind: kind,
                writable: writable, canRename: writable && kind == .playlist && !row[music: "systemDefault"].musicBool, canDelete: writable && kind == .playlist,
                canOrder: writable && account.platform != .qq, systemDefault: row[music: "systemDefault"].musicBool, members: members, revision: try Self.collectionRevision(for: row))
        }
        let subscriptions = try value[music: "subscriptions"].musicRequiredArray().map {
            MusicSyncSubscription(remoteID: try $0[music: "remoteId"].musicRequiredText(), relationID: try $0[music: "relationId"].musicRequiredText(),
                name: $0[music: "name"].musicText, creator: $0[music: "creator"].musicText, artwork: $0[music: "cover"].musicText,
                count: $0[music: "count"].intValue)
        }
        let directory = try value[music: "directory"].musicRequiredArray()
        if collectionID == nil, !subscriptionsOnly, kinds.contains(.favorites), collections.filter({ $0.kind == .favorites }).count != 1 { throw MusicServiceError.upstreamInvalid }
        return .init(accountID: accountID, collections: collections, subscriptions: subscriptions,
            revision: try Self.directoryRevision(for: directory), ownedCollectionIDs: try directory.filter { $0[music: "owned"].musicBool }.map { try $0[music: "id"].musicRequiredText() }, directoryIDs: try directory.map { try $0[music: "id"].musicRequiredText() }, directory: directory,
            includesSubscriptions: subscriptionsOnly || (collectionID == nil && kinds.contains(.playlist)), rawCollections: rawCollections,
            rawSubscriptions: value[music: "subscriptions"].musicArray)
    }

    private final class DispatchReceipt: Sendable {
        let dispatched = Mutex(false)
    }

    func write(_ account: MusicAccountSnapshot, mutation: MusicSyncMutation, snapshot: MusicSyncSnapshot, authorization: MusicQueueAuthorization) async -> MusicSyncWriteResult {
        var parameters: RuntimeObject = ["action": .string(mutation.action.rawValue)]
        do {
            try authorization.check()
            guard snapshot.accountID == account.userID else { throw MusicServiceError.targetChanged }
            if let name = mutation.name { parameters["name"] = .string(name) }
            if let id = mutation.collectionID { parameters["id"] = .string(id) }
            var members = mutation.members
            if mutation.action.isSubscription {
                try preflightSubscription(mutation, snapshot: snapshot)
                if mutation.action == .subscribe {
                    guard let target = mutation.subscriptionTarget, target["id"].stringValue == mutation.collectionID else { throw MusicServiceError.targetChanged }
                    if account.platform == .kugou, target[music: "locator"][music: "creatorId"].musicText == snapshot.accountID { throw MusicServiceError.revisionConflict }
                    parameters["remote"] = target
                } else {
                    parameters["remote"] = snapshot.rawSubscriptions.first { $0[music: "remoteId"].musicText == mutation.collectionID }
                }
            } else if let row = try preflightCollection(mutation, snapshot: snapshot) {
                parameters["remote"] = snapshot.rawCollections[row.id]
                if account.platform == .kugou, mutation.action == .remove { members = row.members.filter { Set(mutation.members.map(\.nativeID)).contains($0.nativeID) } }
            }
            if case .object(let remote)? = parameters["remote"] {
                parameters["remote"] = .object(RuntimeObject(uniqueKeysWithValues: remote.filter {
                    ["id", "name", "kind", "locator", "relationId"].contains($0.key)
                }))
            }
            if [.add, .remove, .order].contains(mutation.action) {
                if account.platform == .kugou, mutation.action != .add {
                    parameters["members"] = .array(members.map { .object(["key": .string($0.occurrenceID)]) })
                } else { parameters["ids"] = .array(members.map { .string($0.nativeID) }) }
                if account.platform == .kugou, mutation.action == .add {
                    var songs: RuntimeObject = [:]
                    for member in members {
                        guard let song = member.song, let source = song.sources.first(where: { $0.platform == account.platform.rawValue && $0.nativeID == member.nativeID }) else { throw MusicServiceError.invalidRequest }
                        songs[member.nativeID] = try MusicWireCodec.toRuntimeValue(source.musicInfo)
                    }
                    parameters["songs"] = .object(songs)
                }
            }
            if account.platform == .netease, mutation.action.isSubscription {
                let preparation = try await call(account, "sync.prepare", ["action": .string(mutation.action.rawValue), "id": .string(mutation.collectionID ?? "")], authorization: authorization)
                parameters["preparationId"] = preparation[music: "preparationId"]
            }
        } catch { return .notDispatched(MusicServiceError.sanitized(error)) }
        let receipt = DispatchReceipt()
        let payload = parameters
        let value: RuntimeValue
        do {
            value = try await accountSessions.perform(account: account) {
                try await client.request(platform: account.platform.rawValue, operation: "sync.write", parameters: payload, authorize: {
                    try authorization.check()
                    receipt.dispatched.withLock { $0 = true }
                })
            }
        } catch {
            return receipt.dispatched.withLock { $0 } ? .unconfirmed : .notDispatched(MusicServiceError.sanitized(error))
        }
        switch value[music: "status"].musicText {
        case "confirmed":
            if mutation.action == .delete, mutation.before?.systemDefault == true, !value[music: "clearedDefaultCollection"].musicBool { return .unconfirmed }
            return .acknowledged(
                id: value[music: "createdId"].stringValue,
                name: value[music: "createdName"].stringValue,
                dirID: value[music: "createdDirId"].stringValue
            )
        case "notSent": return .notDispatched(MusicPlatformClient.error(RuntimeHTTPError.remote(value[music: "errorCode"].musicText)))
        case "rejected": return .rejected(MusicPlatformClient.error(RuntimeHTTPError.remote(value[music: "errorCode"].musicText)))
        default: return .unconfirmed
        }
    }

    private func preflightSubscription(_ mutation: MusicSyncMutation, snapshot: MusicSyncSnapshot) throws {
        guard let id = mutation.collectionID, mutation.directoryRevision == snapshot.revision, mutation.before == nil,
              mutation.members.isEmpty, !snapshot.ownedCollectionIDs.contains(id), !snapshot.collections.contains(where: { $0.id == id }) else { throw MusicServiceError.revisionConflict }
        let fresh = snapshot.subscriptions.first { $0.remoteID == id }
        if mutation.action == .subscribe {
            guard fresh == nil, mutation.beforeSubscription == nil else { throw MusicServiceError.revisionConflict }
        } else { guard let fresh, fresh == mutation.beforeSubscription else { throw MusicServiceError.revisionConflict } }
    }

    private func preflightCollection(_ mutation: MusicSyncMutation, snapshot: MusicSyncSnapshot) throws -> MusicSyncCollection? {
        if mutation.action == .create {
            guard mutation.before == nil, mutation.collectionID == nil, mutation.members.isEmpty,
                  mutation.directoryRevision == snapshot.revision else { throw MusicServiceError.revisionConflict }
            return nil
        }
        guard let before = mutation.before, mutation.collectionID == before.id,
              let directory = snapshot.directory.first(where: { $0["id"].stringValue == before.id }),
              directory["owned"].musicBool, directory["writable"].musicBool || before.kind == .favorites,
              directory["systemDefault"].musicBool == before.systemDefault,
              let fresh = snapshot.collections.first(where: { $0.id == before.id }), fresh.revision == before.revision, fresh.writable else { throw MusicServiceError.revisionConflict }
        switch mutation.action {
        case .delete: guard fresh.canDelete else { throw MusicServiceError.favoritesProtected }
        case .rename: guard fresh.canRename else { throw MusicServiceError.favoritesProtected }
        case .order:
            guard fresh.canOrder else { throw MusicServiceError.unsupported }
            guard Set(mutation.members.map(\.occurrenceID)).count == mutation.members.count,
                  Set(fresh.members.map(\.occurrenceID)).count == fresh.members.count,
                  mutation.members.map(\.occurrenceID).sorted() == fresh.members.map(\.occurrenceID).sorted(),
                  Dictionary(uniqueKeysWithValues: mutation.members.map { ($0.occurrenceID, $0.nativeID) }) == Dictionary(uniqueKeysWithValues: fresh.members.map { ($0.occurrenceID, $0.nativeID) }) else { throw MusicServiceError.revisionConflict }
        case .add, .remove:
            let ids = Set(fresh.members.map(\.nativeID))
            guard !mutation.members.isEmpty, Set(mutation.members.map(\.nativeID)).count == mutation.members.count,
                  mutation.members.allSatisfy({ ids.contains($0.nativeID) == (mutation.action == .remove) }) else { throw MusicServiceError.revisionConflict }
        default: break
        }
        return fresh
    }
}
