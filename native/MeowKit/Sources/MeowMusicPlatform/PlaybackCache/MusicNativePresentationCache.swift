import Foundation
import MeowDebug
import MeowStorage

public struct MusicLyricPolicy: Equatable, Sendable {
    public let order: [MusicLyricPriority]
    public let origin: String?

    public init(order: [MusicLyricPriority], origin: String?) {
        self.order = order
        self.origin = origin
    }
    fileprivate var signature: String { order.map(\.rawValue).joined(separator: "-") + "-" + (origin ?? "") }
}

/// Typed lyric lines/words cache in the evictable cache database (`cached_music_lyrics*`).
/// Retains 30-day TTL and 1 MiB per-lyric entry cap.
public actor MusicNativePresentationCache {
    public static let lifetime: TimeInterval = 30 * 86_400
    public static let maximumLyricBytes = 1024 * 1024

    private let database: SQLiteDatabase
    private var closed = false

    public init(database: SQLiteDatabase) {
        self.database = database
    }

    private static let capacity = 64
    private static let maximumStoredEntries = 1024
    private static let maximumStoredBytes: Int64 = 67_108_864
    private static let memoryLifetime: TimeInterval = 300
    private var memory: [String: (result: MusicLyricsResult, signature: String, expires: Date)] = [:]
    private var automaticReads: [String: MusicQueueAuthorization] = [:]
    private var prunedOnStart = false
    private var trackedCount: Int?
    private var trackedBytes: Int64?

    private static func pruneInTransaction(_ db: SQLiteConnection, at: Date) throws {
        let cutoff = SQLiteValue.epochMillis(at.addingTimeInterval(-Self.lifetime))
        try db.execute("""
            DELETE FROM cached_music_lyrics WHERE updated_at_ms<=?
            AND NOT EXISTS (SELECT 1 FROM ios_music_audio_files WHERE song_id=cached_music_lyrics.song_id)
            """, [cutoff])
    }

    private static func evictOverflowInTransaction(_ db: SQLiteConnection) throws {
        try db.execute("""
            DELETE FROM cached_music_lyrics WHERE song_id IN (
                SELECT song_id FROM (
                    SELECT song_id, row_number() OVER recent AS ordinal, sum(stored_bytes) OVER recent AS bytes
                    FROM cached_music_lyrics WINDOW recent AS (ORDER BY updated_at_ms DESC, song_id)
                ) WHERE ordinal > ? OR bytes > ?
            )
            """, [.integer(Self.maximumStoredEntries), .integer(Self.maximumStoredBytes)])
    }

    private static func readTotals(_ db: SQLiteConnection) throws -> (count: Int, bytes: Int64) {
        try db.queryOne("SELECT count(*),coalesce(sum(stored_bytes),0) FROM cached_music_lyrics") {
            (try $0.integer(0), try $0.int64(1))
        } ?? (0, 0)
    }

    public func lyrics(songID: String, authorization: MusicQueueAuthorization, policy: MusicLyricPolicy? = nil) throws -> MusicLyricsResult? {
        guard !closed else { throw MusicServiceError.closed }
        try authorization.check()
        if policy != nil { automaticReads[songID] = authorization }
        func accepts(_ signature: String) -> Bool {
            policy == nil || signature == "manual" || signature == policy?.signature
        }
        guard database.isAvailable else { return nil }
        let now = Date()
        if let entry = memory[songID], entry.expires > now {
            return try authorization.perform { accepts(entry.signature) ? entry.result : nil }
        }
        memory[songID] = nil
        var expiry = now.addingTimeInterval(Self.memoryLifetime)
        var signature = ""
        let value = try database.readSync { db in
            try SQLiteDatabase.readSnapshot(db) { db -> MusicLyricsResult? in
                guard let sourceKey = try db.queryOne(
                    "SELECT source_key,provider_label,updated_at_ms FROM cached_music_lyrics WHERE song_id=? AND (updated_at_ms>? OR EXISTS (SELECT 1 FROM ios_music_audio_files WHERE song_id=cached_music_lyrics.song_id))",
                    [.text(songID), .epochMillis(now.addingTimeInterval(-Self.lifetime))],
                    map: { (try $0.text(0), try $0.text(1), try $0.dateFromMillis(2)) }
                ) else { return nil }
                let parts = sourceKey.0.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { throw MusicServiceError.corruptStorage }
                signature = String(parts[0])
                guard accepts(signature) else { return nil }
                expiry = min(expiry, sourceKey.2.addingTimeInterval(Self.lifetime))
                var grouped: [Int: [MusicLyricWord]] = [:]
                try db.scan(
                    "SELECT line_position, time_sec, duration_sec, text FROM cached_music_lyric_words WHERE song_id=? ORDER BY line_position, position",
                    [.text(songID)]
                ) { cursor in
                    let line = try cursor.integer(0)
                    grouped[line, default: []].append(.init(
                        time: try cursor.double(1),
                        duration: try cursor.double(2),
                        text: try cursor.text(3)
                    ))
                }
                var lines: [MusicLyricLine] = []
                try db.scan(
                    "SELECT position, line_index, time_sec, end_sec, text, translation, romanization FROM cached_music_lyric_lines WHERE song_id=? ORDER BY position",
                    [.text(songID)]
                ) { cursor in
                    let position = try cursor.integer(0)
                    let time = try cursor.double(2)
                    let end = try cursor.optionalDouble(3) ?? time
                    let words = grouped[position] ?? []
                    lines.append(.init(
                        index: try cursor.integer(1),
                        time: time,
                        end: end,
                        text: try cursor.text(4),
                        translation: try cursor.optionalText(5) ?? "",
                        romanization: try cursor.optionalText(6) ?? "",
                        words: words
                    ))
                }
                guard !lines.isEmpty else { return nil }
                return .init(songID: songID, sourceKey: String(parts[1]), providerLabel: sourceKey.1, lines: lines)
            }
        }
        return try authorization.perform {
            if let value { remember(value, signature: signature, until: expiry) }
            return value
        }
    }

    public func finishAutomaticRead(songID: String, authorization: MusicQueueAuthorization) {
        if automaticReads[songID] === authorization { automaticReads[songID] = nil }
    }

    private func remember(_ result: MusicLyricsResult, signature: String, until expiry: Date) {
        memory[result.songID] = (result, signature, expiry)
        if memory.count > Self.capacity, let oldest = memory.min(by: { $0.value.expires < $1.value.expires }) {
            memory[oldest.key] = nil
        }
    }

    public func storeLyrics(_ result: MusicLyricsResult, authorization: MusicQueueAuthorization, policy: MusicLyricPolicy?) throws {
        guard !closed else { throw MusicServiceError.closed }
        try authorization.check()
        let signature = policy?.signature ?? "manual"
        let songID = result.songID, sourceKey = signature + ":" + result.sourceKey, providerLabel = result.providerLabel
        if policy != nil, automaticReads[songID] !== authorization { throw CancellationError() }
        let lines = result.lines
        guard !lines.isEmpty else { throw MusicServiceError.invalidLyricResponse }
        let bytes = lines.reduce(songID.utf8.count + sourceKey.utf8.count + providerLabel.utf8.count) {
            $0 + 96 + $1.text.utf8.count + $1.translation.utf8.count + $1.romanization.utf8.count +
                $1.words.reduce(0) { $0 + 48 + $1.text.utf8.count }
        }
        guard database.isAvailable, bytes <= Self.maximumLyricBytes else {
            if policy != nil { return }
            throw MusicServiceError.storageFailed
        }
        let needsStartupPrune = !prunedOnStart || trackedCount == nil || trackedBytes == nil
        let priorCount = trackedCount ?? 0
        let priorBytes = trackedBytes ?? 0
        let nextTotals = try database.writeSync { db -> (count: Int, bytes: Int64) in
            let at = Date()
            return try SQLiteDatabase.transaction(db, commit: { action in
                try authorization.perform { try action() }
            }) { db in
                let replaced = try db.execute("DELETE FROM cached_music_lyrics WHERE song_id=?", [.text(songID)])
                try db.execute(
                    "INSERT INTO cached_music_lyrics(song_id, source_key, provider_label, updated_at_ms, stored_bytes) VALUES(?,?,?,?,?)",
                    [.text(songID), .text(sourceKey), .text(providerLabel), .epochMillis(at), .integer(bytes)]
                )
                for (position, line) in lines.enumerated() {
                    try db.execute(
                        "INSERT INTO cached_music_lyric_lines(song_id, position, line_index, time_sec, end_sec, text, translation, romanization) VALUES(?,?,?,?,?,?,?,?)",
                        [.text(songID), .integer(position), .integer(line.index), .real(line.time), .real(line.end),
                         .text(line.text), .optional(line.translation.isEmpty ? nil : line.translation),
                         .optional(line.romanization.isEmpty ? nil : line.romanization)]
                    )
                    for (index, word) in line.words.enumerated() {
                        try db.execute(
                            "INSERT INTO cached_music_lyric_words(song_id, line_position, position, time_sec, duration_sec, text) VALUES(?,?,?,?,?,?)",
                            [.text(songID), .integer(position), .integer(index), .real(word.time), .real(word.duration), .text(word.text)]
                        )
                    }
                }
                if needsStartupPrune {
                    try Self.pruneInTransaction(db, at: at)
                    var totals = try Self.readTotals(db)
                    if totals.count > Self.maximumStoredEntries || totals.bytes > Self.maximumStoredBytes {
                        try Self.evictOverflowInTransaction(db)
                        totals = try Self.readTotals(db)
                    }
                    return totals
                }
                let estimatedCount = priorCount + (replaced == 0 ? 1 : 0)
                let estimatedBytes = priorBytes + Int64(bytes)
                if estimatedCount > Self.maximumStoredEntries || estimatedBytes > Self.maximumStoredBytes {
                    try Self.pruneInTransaction(db, at: at)
                    try Self.evictOverflowInTransaction(db)
                    return try Self.readTotals(db)
                }
                return (estimatedCount, estimatedBytes)
            }
        }
        prunedOnStart = true
        trackedCount = nextTotals.count
        trackedBytes = nextTotals.bytes
        if policy == nil { automaticReads.removeValue(forKey: songID)?.revoke() }
        remember(result, signature: signature, until: Date().addingTimeInterval(Self.memoryLifetime))
    }

    public func played(songID: String, confirmedAt: Date) throws {
        guard !closed, !Task.isCancelled, database.isAvailable, confirmedAt.timeIntervalSince1970.isFinite,
              confirmedAt.timeIntervalSince1970 > 0 else { return }
        let confirmedMs = SQLiteValue.epochMillis(confirmedAt)
        try database.transactionSync { db in
            try db.execute(
                "UPDATE cached_music_lyrics SET updated_at_ms=? WHERE song_id=? AND updated_at_ms<?",
                [confirmedMs, .text(songID), confirmedMs]
            )
        }
    }

    // Serialize index eviction with lyric admission, replacement and memory publication.
    func removeAudio(clearAll: Bool, _ remove: @Sendable (SQLiteConnection) throws
                     -> ([(String, Int64)], Set<String>)) throws -> [(String, Int64)] {
        let (files, removed) = try database.transactionSync { db in
            let (files, songs) = try remove(db)
            if clearAll {
                try db.execute("DELETE FROM cached_music_lyrics")
            } else {
                for songID in songs {
                    try db.execute("DELETE FROM cached_music_lyrics WHERE song_id=?", [.text(songID)])
                }
            }
            return (files, songs)
        }
        if clearAll {
            trackedCount = 0
            trackedBytes = 0
            invalidateAll()
        } else {
            if !removed.isEmpty {
                trackedCount = nil
                trackedBytes = nil
            }
            for songID in removed {
                memory[songID] = nil
                automaticReads.removeValue(forKey: songID)?.revoke()
            }
        }
        return files
    }

    private func invalidateAll() {
        memory.removeAll()
        for access in automaticReads.values { access.revoke() }
        automaticReads.removeAll()
    }

    public func clear() throws {
        guard !closed else { return }
        if database.isAvailable {
            _ = try database.transactionSync { try $0.execute("DELETE FROM cached_music_lyrics") }
        }
        trackedCount = 0
        trackedBytes = 0
        invalidateAll()
    }

    public func clearMemory() { memory.removeAll() }

    public func memoryStats() -> DebugJSONValue {
        .object(["entryCount": .int(memory.count), "inFlightCount": .int(automaticReads.count),
                 "totalCost": .int(memory.count), "capacity": .int(Self.capacity), "maximumCost": .int(Int.max)])
    }

    public func debugStats() throws -> DebugJSONValue {
        guard database.isAvailable else {
            return .object(["available": .bool(false), "lyricCount": .int(0), "lyricBytes": .integer(0), "totalBytes": .integer(0), "closed": .bool(closed)])
        }
        let row = try database.readSync { db in
            try db.queryOne("SELECT count(*),coalesce(sum(stored_bytes),0) FROM cached_music_lyrics") {
                (try $0.integer(0), try $0.int64(1))
            }!
        }
        return .object(["lyricCount": .int(row.0), "lyricBytes": .integer(row.1), "totalBytes": .integer(row.1), "closed": .bool(closed)])
    }

    public func close() {
        invalidateAll()
        closed = true
    }
}
