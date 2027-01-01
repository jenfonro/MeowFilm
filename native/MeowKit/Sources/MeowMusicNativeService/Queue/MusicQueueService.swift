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

    public func reloadFromDatabase() throws -> MusicQueueState {
        guard !closed else { throw MusicServiceError.closed }
        current = nil
        return try state()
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
        let target = entries[startIndex].songID
        var seen = Set<String>()
        let unique = entries.filter { seen.insert($0.songID).inserted }
        let ids = Dictionary(uniqueKeysWithValues: unique.map { ($0.songID, $0.id) })
        let remap = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, ids[$0.songID]!) })
        let currentID = ids[target]!
        var queued = Set<String>()
        let next = MusicQueueState(currentID: currentID, serial: serial ?? old.serial, revision: expectedRevision + 1,
            runID: songs.runID, source: source, entries: unique,
            priority: priority.compactMap { remap[$0] }.filter { $0 != currentID && queued.insert($0).inserted },
            history: history.compactMap { remap[$0] })
        let archived = old.entries.isEmpty || old.source?.sourceType == "fm" ? nil : MusicHistoryPlaylist(queue: old)
        try dataDatabase.transactionSync { db in
            if let archived { try MusicHistoryStore.archivePlaylist(db, scope: scope, playlist: archived) }
            try MusicQueueStore.save(db, scope: scope, state: next, expectedRevision: expectedRevision)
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
        guard value.revision == expectedRevision else { throw MusicServiceError.staleRevision }
        guard value.entries.contains(where: { $0.id == id }) else { throw MusicServiceError.notFound }
        let appendedHistory = value.currentID
        if let previous = appendedHistory { value.history.append(previous) }
        let removedPriority = value.priority.contains(id)
        let removedFailed = value.failed.contains(id)
        value.currentID = id
        value.priority.removeAll { $0 == id }
        value.failed.removeAll { $0 == id }
        value.revision = expectedRevision + 1
        value.runID = songs.runID
        try dataDatabase.transactionSync {
            try MusicQueueStore.selectCurrent(
                $0, scope: scope, state: value, expectedRevision: expectedRevision,
                appendedHistoryID: appendedHistory,
                removedPriorityID: removedPriority ? id : nil,
                removedFailedID: removedFailed ? id : nil
            )
        }
        current = value
        return value
    }

    public func advanceSelection(to id: String, poppedHistoryCount: Int = 0, appendingHistory: Bool = true,
                                 expectedRevision: Int) throws -> MusicQueueState {
        var value = try state()
        guard value.revision == expectedRevision else { throw MusicServiceError.staleRevision }
        guard value.entries.contains(where: { $0.id == id }) else { throw MusicServiceError.notFound }
        let actualPopped = min(max(0, poppedHistoryCount), value.history.count)
        if actualPopped > 0 {
            value.history.removeLast(actualPopped)
        }
        let appendedHistory: String?
        if appendingHistory, let previous = value.currentID, previous != id {
            value.history.append(previous)
            appendedHistory = previous
        } else {
            appendedHistory = nil
        }
        let removedPriority = value.priority.contains(id)
        value.currentID = id
        value.priority.removeAll { $0 == id }
        value.revision = expectedRevision + 1
        value.runID = songs.runID
        try dataDatabase.transactionSync {
            try MusicQueueStore.selectCurrent(
                $0, scope: scope, state: value, expectedRevision: expectedRevision,
                appendedHistoryID: appendedHistory,
                poppedHistoryCount: actualPopped,
                removedPriorityID: removedPriority ? id : nil
            )
        }
        current = value
        return value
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
        let existing = Dictionary(uniqueKeysWithValues: value.entries.map { ($0.songID, $0) })
        var seen = Set<String>()
        var entries = [MusicQueueEntry]()
        for row in rows where seen.insert(row.songID).inserted {
            if let entry = existing[row.songID] {
                if priority && entry.id != value.currentID { entries.append(entry) }
            } else {
                value.serial += 1
                entries.append(.init(id: "entry-\(value.serial)", songID: row.songID, context: context))
            }
        }
        guard !entries.isEmpty else { return value }
        if priority {
            let ids = Set(entries.map(\.id))
            value.entries.removeAll { ids.contains($0.id) }
            let index = value.entries.firstIndex { $0.id == value.currentID } ?? -1
            value.entries.insert(contentsOf: entries, at: index + 1)
            value.priority.removeAll { ids.contains($0) }
            value.priority.insert(contentsOf: entries.map(\.id), at: 0)
            value.failed.removeAll { ids.contains($0) }
        } else {
            value.entries += entries
        }
        if value.currentID == nil {
            value.currentID = entries.first?.id
            value.priority.removeAll { $0 == entries.first?.id }
        }
        if priority {
            return try intent.perform { try updateState(value, expectedRevision: expectedRevision) }
        }
        value.revision = expectedRevision + 1
        value.runID = songs.runID
        return try intent.perform {
            try dataDatabase.transactionSync {
                try MusicQueueStore.appendEntries($0, scope: scope, entries: entries, state: value, expectedRevision: expectedRevision)
            }
            current = value
            return value
        }
    }

    public func reorderEntries(_ ids: [String], expectedRevision: Int) throws -> MusicQueueState {
        var value = try state()
        guard ids.count == value.entries.count, Set(ids).count == ids.count,
              Set(ids) == Set(value.entries.map(\.id)) else { throw MusicServiceError.invalidRequest }
        let entries = Dictionary(uniqueKeysWithValues: value.entries.map { ($0.id, $0) })
        value.entries = ids.map { entries[$0]! }
        value.priority = []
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
        guard value.revision == expectedRevision else { throw MusicServiceError.staleRevision }
        guard value.entries.contains(where: { $0.id == id }) else { throw MusicServiceError.notFound }
        let inserted = !value.failed.contains(id)
        if inserted { value.failed.append(id) }
        value.revision = expectedRevision + 1
        value.runID = songs.runID
        try dataDatabase.transactionSync {
            try MusicQueueStore.setFailed($0, scope: scope, entryID: id, failed: inserted ? true : nil, state: value, expectedRevision: expectedRevision)
        }
        current = value
        return value
    }

    /// A confirmed play clears any earlier transient failure for the occurrence.
    public func clearFailed(_ id: String) async throws -> MusicQueueState {
        let value = try state()
        guard value.failed.contains(id) else { return value }
        var next = value
        next.failed.removeAll { $0 == id }
        next.revision = value.revision + 1
        next.runID = songs.runID
        try dataDatabase.transactionSync {
            try MusicQueueStore.setFailed($0, scope: scope, entryID: id, failed: false, state: next, expectedRevision: value.revision)
        }
        current = next
        return next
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
