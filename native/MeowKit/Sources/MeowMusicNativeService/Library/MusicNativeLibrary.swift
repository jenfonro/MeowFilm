// SPDX-License-Identifier: GPL-3.0-only
// Native port of music-core/library.js; local mutations originate in iWebPlus.
import Foundation
import MeowMusicPlatform

extension MusicCollectionService {
    func upsert(_ input: [MusicSongRecord], library: inout MusicLibraryState) throws -> [String] {
        var seen = Set<String>()
        guard let writer = activeSongWriter else { throw MusicServiceError.storageConflict }
        return try songs.registerSongs(input, writer: writer, playback: read().playback, durable: true).filter { seen.insert($0).inserted }
    }

    func saveCollection(_ c: MusicCollectionRecord, _ d: inout MusicDomainState) throws {
        try musicRequire((0...musicMaxSafeInteger).contains(c.revision), .limit)
        if let i = d.library.collections.firstIndex(where: { $0.id == c.id }) { d.library.collections[i] = c }
        else { d.library.collections.append(c) }
        d.library.libraryRevision += 1
        d.library.revision += 1
    }

    public func collections() async throws -> [MusicCollection] {
        let state = try read()
        let validRows = state.library.collections.filter { !$0.deleted && !$0.id.isEmpty }
        let coverSongIDs = Set(validRows.compactMap(\.order.first).filter { !$0.isEmpty })
        let coverSongs = coverSongIDs.isEmpty ? [:] : try state.songRows.songs(ids: coverSongIDs)
        let managed: [MusicCollection] = validRows.map { row in
            let first = row.order.first.flatMap { coverSongs[$0] }
            return .init(
                id: row.id,
                title: row.name,
                kind: row.kind,
                count: row.order.count,
                revision: row.revision,
                artwork: first.flatMap { MusicModel.artworkURL($0.coverURL) }
            )
        }
        let network = state.library.networkReferences.filter(\.present).compactMap { try? networkCollectionDTO($0) }
        return managed + network
    }

    public func tracks(in requested: MusicCollection) async throws -> [MusicRemoteTrack] {
        try musicRequire(requested.networkReference == nil, .unsupported)
        let d = try read(), c = try collection(requested.id, d)
        try musicRequire(c.revision == requested.revision, .staleRevision)
        let songsByID = try d.projectSongs(c.order)
        return try c.order.map { id in
            guard let song = songsByID[id] else { throw MusicServiceError.notFound }
            return MusicModel.track(song, .init(kind: .library, id: id))
        }
    }

    public func createPlaylist(name: String, refs: [MusicReference]) async throws -> MusicCollection {
        _ = try musicText(name)
        let refs = try await resolvedCollectionReferences(refs)
        let result = try transaction([.library]) { d in
            try musicRequire(d.library.nextID < musicMaxSafeInteger, .limit)
            let newID = "playlist:\(d.library.nextID)"
            let ids = try collectionSongIDs(refs, state: d)
            var c = MusicModel.freshCollection(newID, name)
            d.library.nextID += 1
            c.order = ids
            c.manualOrder = true
            c.locallyCreated = true
            c.revision = 1
            c.intents = ids.map {
                MusicCollectionIntentRecord(intentKey: $0, present: true, pending: true, origin: "local", acknowledged: [])
            }.sorted { $0.intentKey < $1.intentKey }
            try saveCollection(c, &d)
            try recordAutomaticLibraryMutation(&d, collectionID: c.id)
            return collectionDTO(c)
        }
        publishAutomaticLibrarySync(.localMutation)
        return result
    }

    public func editPlaylist(_ requested: MusicCollection, name: String?, refs: [MusicReference]?, order: [String]?) async throws -> MusicCollection {
        try musicRequire(requested.networkReference == nil, .unsupported)
        let resolved: [MusicReference]?
        if let refs { resolved = try await resolvedCollectionReferences(refs) } else { resolved = nil }
        let result = try transaction([.library]) { d in
            var c = try collection(requested.id, d)
            try musicRequire(c.revision == requested.revision, .revisionConflict)
            var next = try resolved.map { try collectionSongIDs($0, state: d) } ?? c.order
            if let order {
                try musicRequire(order.count == next.count && Set(order).count == order.count && Set(order) == Set(next))
                next = order
            }
            try finishCollectionEdit(&c, next: next, name: name, state: &d)
            return collectionDTO(c)
        }
        publishAutomaticLibrarySync(.localMutation)
        return result
    }

    public func collectionReferences(in requested: MusicCollection) async throws -> [MusicReference] {
        try musicRequire(requested.networkReference == nil, .unsupported)
        let d = try read(), c = try collection(requested.id, d)
        try musicRequire(c.revision == requested.revision, .staleRevision)
        return c.order.map { .init(kind: .library, id: $0) }
    }

    public func collectionMembership(for references: [MusicReference]) async throws -> [String: Set<String>] {
        let references = try await resolvedCollectionReferences(references)
        let state = try read()
        let ids = Set(references.map(\.id))
        var result = Dictionary(uniqueKeysWithValues: ids.map { ($0, Set<String>()) })
        for row in state.library.collections where !row.deleted {
            for id in row.order where ids.contains(id) { result[id, default: []].insert(row.id) }
        }
        return result
    }

    public func changeCollectionMembership(_ requested: MusicCollection, adding: [MusicReference],
                                           removing: [MusicReference]) async throws -> MusicCollection {
        try musicRequire(requested.networkReference == nil, .unsupported)
        let adding = try await resolvedCollectionReferences(adding)
        let removing = try await resolvedCollectionReferences(removing)
        let result = try transaction([.library]) { d in
            var c = try collection(requested.id, d)
            try musicRequire(c.revision == requested.revision, .revisionConflict)
            let added = try collectionSongIDs(adding, state: d)
            let removed = Set(try collectionSongIDs(removing, state: d))
            try musicRequire(removed.isDisjoint(with: added))
            let previous = c.order
            var next = previous.filter { !removed.contains($0) }
            var seen = Set(next)
            next += added.filter { seen.insert($0).inserted }
            guard next != previous else { return collectionDTO(c) }
            try finishCollectionEdit(&c, next: next, name: nil, state: &d)
            return collectionDTO(c)
        }
        publishAutomaticLibrarySync(.localMutation)
        return result
    }

    private func resolvedCollectionReferences(_ refs: [MusicReference]) async throws -> [MusicReference] {
        guard refs.contains(where: { $0.kind == .queue }) else { return refs }
        let snapshot = try await queue.domainSnapshot()
        return try refs.map { ref in
            guard ref.kind == .queue else { return ref }
            let row = try song(ref, snapshot)
            return .init(kind: .library, id: row.songID)
        }
    }

    private func collectionSongIDs(_ refs: [MusicReference], state: MusicDomainState) throws -> [String] {
        var seen = Set<String>()
        var ids: [String] = []
        for ref in refs {
            let id: String
            switch ref.kind {
            case .library:
                id = ref.id
            case .queue:
                guard let entry = state.queue.entries.first(where: { $0.id == ref.id }) else { throw MusicServiceError.notFound }
                id = entry.songID
            }
            guard seen.insert(id).inserted else { continue }
            try musicRequire(UUID(uuidString: id) != nil, .songIDConflict)
            if let row = try songs.song(id: id), let writer = activeSongWriter {
                try songs.saveRepositorySong(row, writer: writer, durable: true)
            }
            ids.append(id)
        }
        if !ids.isEmpty {
            let existing = try songs.containsSongs(ids: Set(ids))
            for id in ids {
                try musicRequire(existing.contains(id), .notFound)
            }
        }
        return ids
    }

    private func finishCollectionEdit(_ c: inout MusicCollectionRecord, next: [String], name: String?, state d: inout MusicDomainState) throws {
        let previous = c.order
        if let name {
            try musicRequire(c.kind != "favorites", .favoritesProtected)
            _ = try musicText(name)
            c.name = name
        }
        let before = Set(previous), after = Set(next)
        let changed = before.symmetricDifference(after)
        if !changed.isEmpty {
            func intent(_ key: String, _ present: Bool) -> MusicCollectionIntentRecord {
                MusicCollectionIntentRecord(intentKey: key, present: present, pending: true, origin: "local", acknowledged: [])
            }
            var remaining = changed
            var updated: [MusicCollectionIntentRecord] = []
            for row in c.intents {
                let key = row.intentKey
                guard remaining.remove(key) != nil else { updated.append(row); continue }
                if after.contains(key) || !c.bindings.isEmpty {
                    updated.append(intent(row.intentKey, after.contains(key)))
                }
            }
            for id in previous + next where remaining.remove(id) != nil {
                let present = after.contains(id)
                if present || !c.bindings.isEmpty {
                    updated.append(intent(id, present))
                }
            }
            updated.sort { $0.intentKey < $1.intentKey }
            c.intents = updated
        }
        c.order = next
        c.manualOrder = true
        c.revision += 1
        try saveCollection(c, &d)
        try recordAutomaticLibraryMutation(&d, collectionID: c.id, orderOnly: before == after)
    }

    public func removePlaylist(_ requested: MusicCollection) async throws {
        try musicRequire(requested.networkReference == nil, .unsupported)
        try transaction([.library]) { d in
            var c = try collection(requested.id, d)
            try musicRequire(c.kind != "favorites", .favoritesProtected)
            try musicRequire(c.revision == requested.revision, .revisionConflict)
            c.deleted = true
            c.revision = requested.revision + 1
            try saveCollection(c, &d)
            try recordAutomaticLibraryMutation(&d, collectionID: c.id)
        }
        publishAutomaticLibrarySync(.localMutation)
    }
}
