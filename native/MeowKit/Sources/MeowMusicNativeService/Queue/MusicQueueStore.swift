import Foundation
import CryptoKit
import MeowMusicPlatform
import MeowStorage

func ensureQueueStateRow(_ db: SQLiteConnection, scope: String) throws {
    try db.execute("INSERT OR IGNORE INTO music_queue_state(scope) VALUES(?)", [.text(scope)])
}

enum MusicQueueStore {
    static func sanitized(_ context: MusicPlayContext, persistedSongIDs: Set<String>) -> MusicPlayContext {
        var value = context
        if let id = value.similarBasedOnSongId, !persistedSongIDs.contains(id) { value.similarBasedOnSongId = nil }
        return value
    }

    static func save(_ db: SQLiteConnection, scope: String, state: MusicQueueState, expectedRevision: Int) throws {
        try ensureQueueStateRow(db, scope: scope)
        var next = state
        var referenced = Set(state.entries.map(\.songID))
        for entry in state.entries {
            if let id = entry.context.similarBasedOnSongId { referenced.insert(id) }
        }
        if let similar = state.similar {
            if let seed = similar.seedSongID { referenced.insert(seed) }
            if let restore = similar.returnQueue {
                for entry in restore.entries {
                    referenced.insert(entry.songID)
                    if let id = entry.context.similarBasedOnSongId { referenced.insert(id) }
                }
            }
            for batch in similar.batches {
                if let id = batch.basedOnSongID { referenced.insert(id) }
            }
        }
        let persistedSongIDs = try MusicSongStore.filterPersistedSongIDs(db, ids: referenced)
        if state.source?.sourceType == "fm" {
            next.entries = []
            next.source = nil
        } else {
            next.entries = next.entries.filter { persistedSongIDs.contains($0.songID) }.map {
                MusicQueueEntry(id: $0.id, songID: $0.songID, context: sanitized($0.context, persistedSongIDs: persistedSongIDs))
            }
        }
        let entryIDs = Set(next.entries.map(\.id))
        if !next.entries.isEmpty && next.currentID.map({ entryIDs.contains($0) }) != true {
            next.currentID = next.entries.first?.id
        }
        next.priority.removeAll { !entryIDs.contains($0) }
        next.history.removeAll { !entryIDs.contains($0) }
        next.failed.removeAll { !entryIDs.contains($0) }
        if var similar = next.similar {
            var ids = Set<String>()
            if let seed = similar.seedSongID { ids.insert(seed) }
            if let restore = similar.returnQueue {
                for entry in restore.entries { ids.insert(entry.songID) }
            }
            for batch in similar.batches {
                if let id = batch.basedOnSongID { ids.insert(id) }
            }
            if !ids.isSubset(of: persistedSongIDs) { next.similar = nil }
            else {
                if var restore = similar.returnQueue {
                    restore.entries = restore.entries.map {
                        .init(id: $0.id, songID: $0.songID, context: sanitized($0.context, persistedSongIDs: persistedSongIDs))
                    }
                    similar.returnQueue = restore
                }
                next.similar = similar
            }
        }
        let source = next.source ?? .empty
        guard try db.execute("UPDATE music_queue_state SET current_id=?,serial=?,revision=?,source_id=?,source_title=?,source_platform=? WHERE scope=? AND revision=?",
            [.optional(next.currentID), .integer(next.serial), .integer(next.revision)] + source.sourceSQLiteValues + [.text(scope), .integer(expectedRevision)]) == 1 else {
            throw MusicServiceError.staleRevision
        }
        try db.upsert("ios_music_queue_extras", columns: ["scope", "run_id"] + MusicPlayContext.sourceExtrasColumns(prefix: "source_"),
            values: [.text(scope), .optional(next.runID)] + source.sourceExtrasSQLiteValues, key: ["scope"])
        try db.execute("DELETE FROM music_queue_entries WHERE scope=?", [.text(scope)])
        try writeEntries(db, table: "music_queue_entries", scope: scope, entries: next.entries)
        try db.execute("DELETE FROM music_queue_list_items WHERE scope=?", [.text(scope)])
        try writeLists(db, table: "music_queue_list_items", scope: scope, lists: [("priority", next.priority), ("history", next.history), ("failed", next.failed)])
        try db.execute("DELETE FROM ios_music_queue_similar_state WHERE scope=?", [.text(scope)])
        if let similar = next.similar { try writeSimilar(db, scope: scope, similar: similar) }
        try MusicPlayContextStore.pruneOrphans(db)
        try MusicSongStore.pruneOrphans(db)
    }

    static func appendEntries(
        _ db: SQLiteConnection,
        scope: String,
        entries: [MusicQueueEntry],
        state: MusicQueueState,
        expectedRevision: Int
    ) throws {
        try ensureQueueStateRow(db, scope: scope)
        let isFM = state.source?.sourceType == "fm"
        var persistedEntries: [MusicQueueEntry] = []
        if !isFM, !entries.isEmpty {
            var referenced = Set(entries.map(\.songID))
            for entry in entries {
                if let id = entry.context.similarBasedOnSongId { referenced.insert(id) }
            }
            let persistedSongIDs = try MusicSongStore.filterPersistedSongIDs(db, ids: referenced)
            persistedEntries = entries.filter { persistedSongIDs.contains($0.songID) }.map {
                MusicQueueEntry(id: $0.id, songID: $0.songID, context: sanitized($0.context, persistedSongIDs: persistedSongIDs))
            }
        }
        guard try db.execute(
            "UPDATE music_queue_state SET current_id=?,serial=?,revision=? WHERE scope=? AND revision=?",
            [.optional(state.currentID), .integer(state.serial), .integer(state.revision), .text(scope), .integer(expectedRevision)]
        ) == 1 else {
            throw MusicServiceError.staleRevision
        }
        try upsertRunID(db, scope: scope, runID: state.runID)
        guard !isFM, !persistedEntries.isEmpty else { return }
        let startPosition = try db.queryOne(
            "SELECT COALESCE(MAX(position) + 1, 0) FROM music_queue_entries WHERE scope=?",
            [.text(scope)],
            map: { try $0.integer(0) }
        ) ?? 0
        try writeEntries(db, table: "music_queue_entries", scope: scope, entries: persistedEntries, startPosition: startPosition)
    }

    static func selectCurrent(
        _ db: SQLiteConnection,
        scope: String,
        state: MusicQueueState,
        expectedRevision: Int,
        appendedHistoryID: String? = nil,
        poppedHistoryCount: Int = 0,
        removedPriorityID: String? = nil,
        removedFailedID: String? = nil
    ) throws {
        try ensureQueueStateRow(db, scope: scope)
        guard try db.execute(
            "UPDATE music_queue_state SET current_id=?,revision=? WHERE scope=? AND revision=?",
            [.optional(state.currentID), .integer(state.revision), .text(scope), .integer(expectedRevision)]
        ) == 1 else {
            throw MusicServiceError.staleRevision
        }
        try upsertRunID(db, scope: scope, runID: state.runID)
        guard state.source?.sourceType != "fm" else { return }
        if poppedHistoryCount > 0 {
            try db.execute(
                "DELETE FROM music_queue_list_items WHERE scope=? AND list_kind='history' AND position IN (" +
                "SELECT position FROM music_queue_list_items WHERE scope=? AND list_kind='history' ORDER BY position DESC LIMIT ?)",
                [.text(scope), .text(scope), .integer(poppedHistoryCount)]
            )
        }
        if let appendedHistoryID {
            try appendListItem(db, scope: scope, kind: "history", value: appendedHistoryID)
        }
        if let removedPriorityID {
            try deleteListItem(db, scope: scope, kind: "priority", value: removedPriorityID)
        }
        if let removedFailedID {
            try deleteListItem(db, scope: scope, kind: "failed", value: removedFailedID)
        }
    }

    static func setFailed(
        _ db: SQLiteConnection,
        scope: String,
        entryID: String,
        failed: Bool?,
        state: MusicQueueState,
        expectedRevision: Int
    ) throws {
        try ensureQueueStateRow(db, scope: scope)
        guard try db.execute(
            "UPDATE music_queue_state SET revision=? WHERE scope=? AND revision=?",
            [.integer(state.revision), .text(scope), .integer(expectedRevision)]
        ) == 1 else {
            throw MusicServiceError.staleRevision
        }
        try upsertRunID(db, scope: scope, runID: state.runID)
        guard state.source?.sourceType != "fm", let failed else { return }
        if failed {
            try appendListItem(db, scope: scope, kind: "failed", value: entryID)
        } else {
            try deleteListItem(db, scope: scope, kind: "failed", value: entryID)
        }
    }

    private static func upsertRunID(_ db: SQLiteConnection, scope: String, runID: String?) throws {
        try db.execute(
            "INSERT INTO ios_music_queue_extras(scope,run_id) VALUES(?,?) ON CONFLICT(scope) DO UPDATE SET run_id=excluded.run_id",
            [.text(scope), .optional(runID)]
        )
    }

    private static func appendListItem(_ db: SQLiteConnection, scope: String, kind: String, value: String) throws {
        let nextPosition = try db.queryOne(
            "SELECT COALESCE(MAX(position) + 1, 0) FROM music_queue_list_items WHERE scope=? AND list_kind=?",
            [.text(scope), .text(kind)],
            map: { try $0.integer(0) }
        ) ?? 0
        try db.execute(
            "INSERT INTO music_queue_list_items(scope,list_kind,position,item_value) VALUES(?,?,?,?)",
            [.text(scope), .text(kind), .integer(nextPosition), .text(value)]
        )
    }

    private static func deleteListItem(_ db: SQLiteConnection, scope: String, kind: String, value: String) throws {
        try db.execute(
            "DELETE FROM music_queue_list_items WHERE scope=? AND list_kind=? AND item_value=?",
            [.text(scope), .text(kind), .text(value)]
        )
    }

    private static func writeEntries(_ db: SQLiteConnection, table: String, scope: String, entries: [MusicQueueEntry], startPosition: Int = 0) throws {
        for (offset, entry) in entries.enumerated() {
            let contextID = try MusicPlayContextStore.upsert(db, context: entry.context)
            try db.execute("INSERT INTO \(table)(scope,entry_id,position,song_id,context_id) VALUES(?,?,?,?,?)",
                [.text(scope), .text(entry.id), .integer(startPosition + offset), .text(entry.songID), .optional(contextID)])
        }
    }

    private static func writeLists(_ db: SQLiteConnection, table: String, scope: String, lists: [(String, [String])]) throws {
        for (kind, values) in lists {
            for (position, value) in values.enumerated() {
                try db.execute("INSERT INTO \(table)(scope,list_kind,position,item_value) VALUES(?,?,?,?)",
                    [.text(scope), .text(kind), .integer(position), .text(value)])
            }
        }
    }

    private static func writeSimilar(_ db: SQLiteConnection, scope: String, similar: MusicQueueSimilarState) throws {
        let source = similar.returnQueue?.source ?? .empty
        let columns = ["scope", "seed_song_id", "seed_title", "seed_entry_id", "from_home", "provider", "continue_enabled",
            "offset_val", "exhausted", "similar_scope", "status", "provider_pid", "provider_sid", "provider_count", "has_return_queue", "return_current_id"] +
            MusicPlayContext.sourceColumns(prefix: "return_source_") + MusicPlayContext.sourceExtrasColumns(prefix: "return_source_")
        let values: [SQLiteValue] = [.text(scope), .optional(similar.seedSongID), .text(similar.seedTitle), .optional(similar.seedEntryID),
            .bool(similar.fromHome), .text(similar.provider), .bool(similar.continueEnabled), .integer(similar.offsetVal), .bool(similar.exhausted),
            .text(similar.similarScope), .text(similar.status), .optional(similar.providerPID), .optional(similar.providerSID),
            .optional(similar.providerCount), .bool(similar.returnQueue != nil), .optional(similar.returnQueue?.currentID)] + source.sourceSQLiteValues + source.sourceExtrasSQLiteValues
        try db.upsert("ios_music_queue_similar_state", columns: columns, values: values, key: ["scope"])
        try writeEntries(db, table: "ios_music_queue_similar_return_entries", scope: scope, entries: similar.returnQueue?.entries ?? [])
        try writeLists(db, table: "ios_music_queue_similar_list_items", scope: scope, lists: [
            ("return_priority", similar.returnQueue?.priority ?? []), ("return_history", similar.returnQueue?.history ?? []),
            ("source_ids", similar.sourceIDs), ("attempted", similar.attempted)])
        for (position, batch) in similar.batches.enumerated() {
            try db.execute("INSERT INTO ios_music_queue_similar_batches(scope,batch_id,position,based_on_song_id,based_on_title,provider) VALUES(?,?,?,?,?,?)",
                [.text(scope), .text(batch.id), .integer(position), .optional(batch.basedOnSongID), .text(batch.basedOnTitle), .text(batch.provider)])
            for (position, entryID) in batch.entryIDs.enumerated() {
                try db.execute("INSERT INTO ios_music_queue_similar_batch_entries(scope,batch_id,position,entry_id) VALUES(?,?,?,?)",
                    [.text(scope), .text(batch.id), .integer(position), .text(entryID)])
            }
        }
    }
    private static let entryColumns = ["scope", "entry_id", "position", "song_id", "context_id"]
    private static let stateSelectColumns =
        "q.current_id,q.serial,q.revision,e.run_id," +
        "q.source_id,q.source_title,q.source_platform," +
        "e.source_type,e.source_source_title,e.source_source_id,e.source_playlist," +
        "e.source_seed_entry_id,e.source_remote_session,e.source_daily_branch,e.source_search_keyword"
    private static let similarSelectColumns =
        "seed_song_id,seed_title,seed_entry_id,from_home,provider,continue_enabled,offset_val,exhausted," +
        "similar_scope,status,provider_pid,provider_sid,provider_count,has_return_queue,return_current_id," +
        (MusicPlayContext.sourceColumns(prefix: "return_source_") + MusicPlayContext.sourceExtrasColumns(prefix: "return_source_")).joined(separator: ",")

    static func read(_ db: SQLiteConnection, scope: String) throws -> MusicQueueState? {
        guard let state = try db.queryOne(
            "SELECT \(stateSelectColumns) FROM music_queue_state q " +
            "LEFT JOIN ios_music_queue_extras e ON e.scope=q.scope " +
            "WHERE q.scope=?",
            [.text(scope)],
            map: { c in
                (
                    currentID: try c.optionalText(0),
                    serial: try c.integer(1),
                    revision: try c.integer(2),
                    runID: try c.optionalText(3),
                    source: try MusicPlayContext.readSource(from: c, offset: 4)
                )
            }
        ) else { return nil }

        let rawEntries: [(id: String, songID: String, contextID: String?)] = try db.query(
            "SELECT entry_id,song_id,context_id FROM music_queue_entries WHERE scope=? ORDER BY position", [.text(scope)]
        ) { c in (id: try c.text(0), songID: try c.text(1), contextID: try c.optionalText(2)) }

        var contextIDs = Set(rawEntries.compactMap(\.contextID))
        var lists: [String: [String]] = [:]
        try db.scan("SELECT list_kind,item_value FROM music_queue_list_items WHERE scope=? ORDER BY list_kind,position", [.text(scope)]) { c in
            lists[try c.text(0), default: []].append(try c.text(1))
        }

        let similarRaw = try readSimilar(db, scope: scope, contextIDs: &contextIDs)
        let contexts = try MusicPlayContextStore.loadMap(db, ids: contextIDs)
        let entries = rawEntries.map { row in
            MusicQueueEntry(id: row.id, songID: row.songID, context: row.contextID.flatMap { contexts[$0] } ?? .empty)
        }
        let currentID = state.currentID.flatMap { id in entries.contains(where: { $0.id == id }) ? id : nil } ?? entries.first?.id
        let similar = similarRaw?(contexts)

        return MusicQueueState(
            currentID: currentID,
            serial: state.serial,
            revision: state.revision,
            runID: state.runID,
            source: state.source,
            entries: entries,
            priority: lists["priority"] ?? [],
            history: lists["history"] ?? [],
            failed: lists["failed"] ?? [],
            similar: similar
        )
    }

    private static func readSimilar(
        _ db: SQLiteConnection, scope: String, contextIDs: inout Set<String>
    ) throws -> (([String: MusicPlayContext]) -> MusicQueueSimilarState)? {
        guard let row = try db.queryOne(
            "SELECT \(similarSelectColumns) FROM ios_music_queue_similar_state WHERE scope=?", [.text(scope)],
            map: { c in
                (seedSongID: try c.optionalText(0), seedTitle: try c.optionalText(1) ?? "",
                 seedEntryID: try c.optionalText(2), fromHome: try c.optionalBool(3) ?? false,
                 provider: try c.optionalText(4) ?? "", continueEnabled: try c.optionalBool(5) ?? false,
                 offsetVal: try c.optionalInteger(6) ?? 0, exhausted: try c.optionalBool(7) ?? false,
                 similarScope: try c.optionalText(8) ?? "", status: try c.optionalText(9) ?? "ready",
                 providerPID: try c.optionalText(10), providerSID: try c.optionalText(11),
                 providerCount: try c.optionalInteger(12), hasReturnQueue: try c.bool(13),
                 returnCurrentID: try c.optionalText(14), returnSource: try MusicPlayContext.readSource(from: c, offset: 15))
            }
        ) else { return nil }

        var lists: [String: [String]] = [:]
        try db.scan("SELECT list_kind,item_value FROM ios_music_queue_similar_list_items WHERE scope=? ORDER BY list_kind,position", [.text(scope)]) { c in
            lists[try c.text(0), default: []].append(try c.text(1))
        }
        let returnEntries: [(id: String, songID: String, contextID: String?)] = row.hasReturnQueue
            ? try db.query("SELECT entry_id,song_id,context_id FROM ios_music_queue_similar_return_entries WHERE scope=? ORDER BY position", [.text(scope)]) { c in
                (id: try c.text(0), songID: try c.text(1), contextID: try c.optionalText(2))
            } : []
        for item in returnEntries { if let cid = item.contextID { contextIDs.insert(cid) } }

        var batchEntries: [String: [String]] = [:]
        try db.scan("SELECT batch_id,entry_id FROM ios_music_queue_similar_batch_entries WHERE scope=? ORDER BY batch_id,position", [.text(scope)]) { c in
            batchEntries[try c.text(0), default: []].append(try c.text(1))
        }
        let batches: [MusicQueueSimilarState.Batch] = try db.query(
            "SELECT batch_id,based_on_song_id,based_on_title,provider FROM ios_music_queue_similar_batches WHERE scope=? ORDER BY position", [.text(scope)]
        ) { c in
            let batchID = try c.text(0)
            return MusicQueueSimilarState.Batch(id: batchID, basedOnSongID: try c.optionalText(1),
                basedOnTitle: try c.optionalText(2) ?? "", provider: try c.optionalText(3) ?? "",
                entryIDs: batchEntries[batchID] ?? [])
        }

        return { contexts in
            let returnQueue: MusicQueueSimilarState.ReturnQueue? = row.hasReturnQueue ? MusicQueueSimilarState.ReturnQueue(
                entries: returnEntries.map { MusicQueueEntry(id: $0.id, songID: $0.songID, context: $0.contextID.flatMap { contexts[$0] } ?? .empty) },
                currentID: row.returnCurrentID, priority: lists["return_priority"] ?? [],
                history: lists["return_history"] ?? [], source: row.returnSource
            ) : nil
            return MusicQueueSimilarState(
                seedSongID: row.seedSongID, seedTitle: row.seedTitle, seedEntryID: row.seedEntryID,
                fromHome: row.fromHome, provider: row.provider, continueEnabled: row.continueEnabled,
                offsetVal: row.offsetVal, exhausted: row.exhausted, similarScope: row.similarScope,
                status: row.status, providerPID: row.providerPID, providerSID: row.providerSID,
                providerCount: row.providerCount, returnQueue: returnQueue,
                sourceIDs: lists["source_ids"] ?? [], attempted: lists["attempted"] ?? [], batches: batches
            )
        }
    }

}

enum MusicPlayContextStore {
    private static let insertSharedSQL =
        "INSERT OR IGNORE INTO music_play_contexts(" +
        "context_id,source_title,playlist,source_type,source_id,search_keyword,daily_branch" +
        ") VALUES(?,?,?,?,?,?,?)"

    private static let insertExtrasSQL =
        "INSERT OR IGNORE INTO ios_music_play_context_extras(" +
        "context_id,collection_id,platform,provider,remote_session," +
        "similar_batch_id,similar_based_on_song_id,similar_provider" +
        ") VALUES(?,?,?,?,?,?,?,?)"

    private static let selectColumns =
        "c.context_id,c.source_title,c.playlist,c.source_type,c.source_id,c.search_keyword,c.daily_branch," +
        "e.collection_id,e.platform,e.provider,e.remote_session," +
        "e.similar_batch_id,e.similar_based_on_song_id,e.similar_provider"

    static func contextID(for context: MusicPlayContext) -> String? {
        guard !context.isEmpty else { return nil }
        var hasher = SHA256()
        for field in context.orderedFields {
            if let field {
                hasher.update(data: Data([1]))
                hasher.update(data: Data(field.utf8))
                hasher.update(data: Data([0]))
            } else {
                hasher.update(data: Data([0]))
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func upsert(_ db: SQLiteConnection, context: MusicPlayContext) throws -> String? {
        guard let id = contextID(for: context) else { return nil }
        try db.execute(insertSharedSQL, [.text(id)] + context.sharedSQLiteValues)
        if context.hasIOSExtras {
            try db.execute(insertExtrasSQL, [.text(id)] + context.extrasSQLiteValues)
        }
        return id
    }

    static func loadMap(_ db: SQLiteConnection, ids: Set<String>) throws -> [String: MusicPlayContext] {
        guard !ids.isEmpty else { return [:] }
        var map: [String: MusicPlayContext] = [:]
        map.reserveCapacity(ids.count)
        let values = Array(ids)
        for start in stride(from: 0, to: values.count, by: 500) {
            let batch = Array(values[start..<min(start + 500, values.count)])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            try db.scan(
                "SELECT \(selectColumns) FROM music_play_contexts c " +
                "LEFT JOIN ios_music_play_context_extras e ON e.context_id=c.context_id " +
                "WHERE c.context_id IN (\(placeholders))",
                batch.map(SQLiteValue.text)
            ) { cursor in
                let id = try cursor.text(0)
                map[id] = try MusicPlayContext.read(from: cursor, offset: 1)
            }
        }
        return map
    }

    static func pruneOrphans(_ db: SQLiteConnection) throws {
        try db.execute(
            "DELETE FROM music_play_contexts " +
            "WHERE NOT EXISTS (SELECT 1 FROM music_queue_entries WHERE context_id=music_play_contexts.context_id) " +
            "AND NOT EXISTS (SELECT 1 FROM ios_music_queue_similar_return_entries WHERE context_id=music_play_contexts.context_id) " +
            "AND NOT EXISTS (SELECT 1 FROM ios_music_history_playlist_extras WHERE context_id=music_play_contexts.context_id) " +
            "AND NOT EXISTS (SELECT 1 FROM music_history_playlist_entries WHERE context_id=music_play_contexts.context_id) " +
            "AND NOT EXISTS (SELECT 1 FROM music_history_day_songs WHERE context_id=music_play_contexts.context_id)"
        )
    }
}
