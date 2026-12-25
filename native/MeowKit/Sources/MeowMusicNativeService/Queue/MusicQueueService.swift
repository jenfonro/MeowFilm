// SPDX-License-Identifier: Apache-2.0
// Queue replacement and history semantics adapted from iWebPlus queue.js.
import Foundation
import MeowMusicPlatform
import MeowStorage

public actor MusicQueueService {
    private let dataDatabase: SQLiteDatabase
    private let songs: MusicSongService
    private let preferences: MusicPreferencesService
    private let historyStore: MusicHistoryStore
    private let scope: String
    private var current: MusicQueueState?
    private var closed = false
    public init(dataDatabase: SQLiteDatabase, songs: MusicSongService, preferences: MusicPreferencesService,
                historyStore: MusicHistoryStore, scope: String = "device") {
        self.dataDatabase = dataDatabase
        self.songs = songs
        self.preferences = preferences
        self.historyStore = historyStore
        self.scope = scope
    }

    public func state() throws -> MusicQueueState {
        guard !closed else { throw MusicServiceError.closed }
        if let current { return current }
        let saved = try dataDatabase.readSync { try SQLiteDatabase.readSnapshot($0) { try MusicQueueStore.read($0, scope: scope) } } ?? .default
        current = saved
        return saved
    }

    public func flushDurableState() throws {
        let value = try state()
        try dataDatabase.transactionSync { try MusicQueueStore.save($0, scope: scope, state: value, expectedRevision: value.revision) }
    }

    public func updateState(_ value: MusicQueueState, expectedRevision: Int) throws -> MusicQueueState {
        guard try state().revision == expectedRevision else { throw MusicServiceError.staleRevision }
        var next = value
        next.revision = expectedRevision + 1
        next.runID = songs.runID
        try dataDatabase.transactionSync { try MusicQueueStore.save($0, scope: scope, state: next, expectedRevision: expectedRevision) }
        current = next
        return next
    }

    /// Every complete replacement enters here, including archived playlists.
    func replaceEntries(_ entries: [MusicQueueEntry], startIndex: Int, source: MusicPlayContext?, expectedRevision: Int,
                        serial: Int? = nil, priority: [String] = [], history: [String] = []) throws -> MusicQueueState {
        let old = try state()
        guard old.revision == expectedRevision else { throw MusicServiceError.staleRevision }
        guard entries.indices.contains(startIndex) else { throw MusicServiceError.invalidRequest }
        let next = MusicQueueState(currentID: entries[startIndex].id, serial: serial ?? old.serial, revision: expectedRevision + 1,
            runID: songs.runID, source: source, entries: entries, priority: priority.filter { $0 != entries[startIndex].id }, history: history)
        let archived = old.entries.isEmpty || old.source?.sourceType == "fm" ? nil : MusicHistoryPlaylist(queue: old)
        try dataDatabase.transactionSync { db in
            if let archived { try MusicHistoryStore.archivePlaylist(db, scope: scope, playlist: archived) }
            try MusicQueueStore.save(db, scope: scope, state: next, expectedRevision: expectedRevision)
            if next.currentID != old.currentID { try preferences.saveDurablePosition(db, occurrenceID: next.currentID, seconds: 0) }
        }
        if let archived { try historyStore.remember(archived) }
        current = next
        return next
    }

    public func replace(songs input: [MusicSong], startIndex: Int = 0, context: MusicPlayContext = .empty,
                        expectedRevision: Int, intent: MusicQueueAuthorization) throws -> MusicQueueState {
        try intent.check()
        guard try state().revision == expectedRevision else { throw MusicServiceError.staleRevision }
        let durable = context.sourceType != "fm"
        let adopted = try songs.adoptSongsSync(input, durable: durable, metadataPolicy: preferences.metadataPreferencesSync())
        let old = try state()
        let entries = adopted.enumerated().map {
            MusicQueueEntry(id: "entry-\(old.serial + $0.offset + 1)", songID: $0.element.songID, context: context)
        }
        return try intent.perform {
            try replaceEntries(entries, startIndex: startIndex, source: context.isEmpty ? nil : context,
                expectedRevision: expectedRevision, serial: old.serial + entries.count)
        }
    }

    public func replaceCollection(_ collection: MusicCollection, songs: [MusicSong], startIndex: Int = 0,
                                  expectedRevision: Int, intent: MusicQueueAuthorization) throws -> MusicQueueState {
        try replace(songs: songs, startIndex: startIndex, context: .init(id: collection.id, title: collection.title,
            collectionId: collection.id, sourceTitle: collection.title, playlist: collection.title, sourceType: "collection", sourceId: collection.id),
            expectedRevision: expectedRevision, intent: intent)
    }

    public func replaceDisplayedQueue(_ songs: [MusicSong], title: String, startIndex: Int,
                                      expectedRevision: Int, intent: MusicQueueAuthorization) throws -> MusicQueueState {
        try replace(songs: songs, startIndex: startIndex, context: .init(title: title, sourceTitle: title, sourceType: "displayed"),
            expectedRevision: expectedRevision, intent: intent)
    }

    public func replaceSearchBatch(_ songs: [MusicSong], query: String, startIndex: Int,
                                   expectedRevision: Int, intent: MusicQueueAuthorization) throws -> MusicQueueState {
        let old = try state()
        let context = MusicPlayContext(seedEntryId: songs.count == 1 ? "entry-\(old.serial + 1)" : nil,
            sourceTitle: "搜索", sourceType: "search-song", searchKeyword: query)
        return try replace(songs: songs, startIndex: startIndex, context: context, expectedRevision: expectedRevision, intent: intent)
    }

    public func replaceRemoteSongs(_ songs: [MusicSong], title: String, reference: MusicNetworkPlaylistReference?, startIndex: Int,
                                   sourceType: String = "playlist", dailyBranch: String? = nil,
                                   expectedRevision: Int, intent: MusicQueueAuthorization) throws -> MusicQueueState {
        try replace(songs: songs, startIndex: startIndex, context: .init(title: title, sourceTitle: title, playlist: title,
            sourceType: sourceType, sourceId: reference?.remoteID, platform: reference?.platform.rawValue, dailyBranch: dailyBranch), expectedRevision: expectedRevision, intent: intent)
    }

    public func resolveReferences(_ references: [MusicReference]) throws -> [MusicSong] {
        let value = try state()
        return try references.map { reference in
            let id: String
            if reference.kind == .queue {
                guard let entry = value.entries.first(where: { $0.id == reference.id || $0.id == reference.occurrence }) else { throw MusicServiceError.notFound }
                id = entry.songID
            } else { id = reference.id }
            return try songs.readSongSync(id)
        }
    }

    public func selectEntry(_ id: String, expectedRevision: Int) throws -> MusicQueueState {
        var value = try state()
        guard value.entries.contains(where: { $0.id == id }) else { throw MusicServiceError.notFound }
        if let previous = value.currentID { value.history.append(previous) }
        value.currentID = id
        value.priority.removeAll { $0 == id }
        value.failed.removeAll { $0 == id }
        return try updateState(value, expectedRevision: expectedRevision)
    }

    public func removeEntries(_ ids: Set<String>, expectedRevision: Int) throws -> MusicQueueState {
        var value = try state()
        value.entries.removeAll { ids.contains($0.id) }
        value.priority.removeAll { ids.contains($0) }
        value.history.removeAll { ids.contains($0) }
        value.failed.removeAll { ids.contains($0) }
        if let id = value.currentID, ids.contains(id) { value.currentID = value.entries.first?.id }
        return try updateState(value, expectedRevision: expectedRevision)
    }

    public func append(songs input: [MusicSong], context: MusicPlayContext = .empty, priority: Bool = false,
                       expectedRevision: Int, intent: MusicQueueAuthorization) throws -> MusicQueueState {
        try intent.check()
        var value = try state()
        guard value.revision == expectedRevision else { throw MusicServiceError.staleRevision }
        let durable = value.source?.sourceType != "fm" && context.sourceType != "fm"
        let rows = try songs.adoptSongsSync(input, durable: durable, metadataPolicy: preferences.metadataPreferencesSync())
        let entries = rows.enumerated().map {
            MusicQueueEntry(id: "entry-\(value.serial + $0.offset + 1)", songID: $0.element.songID, context: context)
        }
        value.entries += entries
        value.serial += entries.count
        if priority { value.priority += entries.map(\.id) }
        if value.currentID == nil { value.currentID = entries.first?.id }
        return try intent.perform { try updateState(value, expectedRevision: expectedRevision) }
    }

    public func reorderEntries(_ ids: [String], expectedRevision: Int) throws -> MusicQueueState {
        var value = try state()
        guard ids.count == value.entries.count, Set(ids).count == ids.count,
              Set(ids) == Set(value.entries.map(\.id)) else { throw MusicServiceError.invalidRequest }
        let entries = Dictionary(uniqueKeysWithValues: value.entries.map { ($0.id, $0) })
        value.entries = ids.map { entries[$0]! }
        return try updateState(value, expectedRevision: expectedRevision)
    }

    public func prioritizeEntries(_ ids: [String], expectedRevision: Int) throws -> MusicQueueState {
        var value = try state()
        guard Set(ids).count == ids.count, Set(ids).isSubset(of: Set(value.entries.map(\.id))) else { throw MusicServiceError.invalidRequest }
        value.priority = ids.filter { $0 != value.currentID }
        return try updateState(value, expectedRevision: expectedRevision)
    }

    public func markFailed(_ id: String, expectedRevision: Int) throws -> MusicQueueState {
        var value = try state()
        guard value.entries.contains(where: { $0.id == id }) else { throw MusicServiceError.notFound }
        if !value.failed.contains(id) { value.failed.append(id) }
        return try updateState(value, expectedRevision: expectedRevision)
    }

    /// A confirmed play clears any earlier transient failure for the occurrence.
    public func clearFailed(_ id: String) async throws -> MusicQueueState {
        let value = try state()
        guard value.failed.contains(id) else { return value }
        var next = value
        next.failed.removeAll { $0 == id }
        return try updateState(next, expectedRevision: value.revision)
    }

    /// Replaying the same occurrence starts from the beginning, never a stale
    /// paused or sought position.
    public func resetDurablePosition(for id: String) async throws -> MusicQueueState {
        let value = try state()
        try dataDatabase.transactionSync { db in
            try preferences.saveDurablePosition(db, occurrenceID: id, seconds: 0)
        }
        return value
    }

    public func close() throws {
        guard !closed else { return }
        guard dataDatabase.isAvailable else {
            closed = true
            return
        }
        try flushDurableState()
        closed = true
    }
}
