import Foundation
import MeowDebug
import MeowStorage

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
    private static let memoryLifetime: TimeInterval = 300
    private var memory: [String: (result: MusicLyricsResult, expires: Date)] = [:]
    private var automaticReads: [String: MusicQueueAuthorization] = [:]

    private static func pruneInTransaction(_ db: SQLiteConnection, at: Date) throws {
        let cutoff = SQLiteValue.epochMillis(at.addingTimeInterval(-Self.lifetime))
        try db.execute("""
            DELETE FROM cached_music_lyrics WHERE updated_at_ms<=?
            AND NOT EXISTS (SELECT 1 FROM ios_music_audio_files WHERE song_id=cached_music_lyrics.song_id)
            """, [cutoff])
    }

    public func lyrics(songID: String, authorization: MusicQueueAuthorization, automatic: Bool = false) throws -> MusicLyricsResult? {
        guard !closed else { throw MusicServiceError.closed }
        try authorization.check()
        if automatic { automaticReads[songID] = authorization }
        guard database.isAvailable else { return nil }
        let now = Date()
        if let entry = memory[songID], entry.expires > now {
            return try authorization.perform { entry.result }
        }
        memory[songID] = nil
        var expiry = now.addingTimeInterval(Self.memoryLifetime)
        let value = try database.readSync { db in
            try SQLiteDatabase.readSnapshot(db) { db -> MusicLyricsResult? in
                guard let sourceKey = try db.queryOne(
                    "SELECT source_key,provider_label,updated_at_ms FROM cached_music_lyrics WHERE song_id=? AND (updated_at_ms>? OR EXISTS (SELECT 1 FROM ios_music_audio_files WHERE song_id=cached_music_lyrics.song_id))",
                    [.text(songID), .epochMillis(now.addingTimeInterval(-Self.lifetime))],
                    map: { (try $0.text(0), try $0.text(1), try $0.dateFromMillis(2)) }
                ) else { return nil }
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
                return .init(songID: songID, sourceKey: sourceKey.0, providerLabel: sourceKey.1, lines: lines)
            }
        }
        return try authorization.perform {
            if let value { remember(value, until: expiry) }
            return value
        }
    }

    public func finishAutomaticRead(songID: String, authorization: MusicQueueAuthorization) {
        if automaticReads[songID] === authorization { automaticReads[songID] = nil }
    }

    private func remember(_ result: MusicLyricsResult, until expiry: Date) {
        memory[result.songID] = (result, expiry)
        if memory.count > Self.capacity, let oldest = memory.min(by: { $0.value.expires < $1.value.expires }) {
            memory[oldest.key] = nil
        }
    }

    public func storeLyrics(_ result: MusicLyricsResult, authorization: MusicQueueAuthorization, automatic: Bool) throws {
        guard !closed else { throw MusicServiceError.closed }
        try authorization.check()
        let songID = result.songID, sourceKey = result.sourceKey, providerLabel = result.providerLabel
        let lines = result.lines
        guard !lines.isEmpty, Self.usableLyrics(lines) else { throw MusicServiceError.invalidLyricResponse }
        let bytes = lines.reduce(songID.utf8.count + sourceKey.utf8.count + providerLabel.utf8.count) {
            $0 + 96 + $1.text.utf8.count + $1.translation.utf8.count + $1.romanization.utf8.count +
                $1.words.reduce(0) { $0 + 48 + $1.text.utf8.count }
        }
        guard database.isAvailable, bytes <= Self.maximumLyricBytes else {
            if automatic { return }
            throw MusicServiceError.storageFailed
        }
        try database.writeSync { db in
            let at = Date()
            try SQLiteDatabase.transaction(db, commit: { action in
                try authorization.perform { try action() }
            }) { db in
                try db.execute("DELETE FROM cached_music_lyrics WHERE song_id=?", [.text(songID)])
                try Self.pruneInTransaction(db, at: at)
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
            }
        }
        if !automatic { automaticReads.removeValue(forKey: songID)?.revoke() }
        remember(result, until: Date().addingTimeInterval(Self.memoryLifetime))
    }

    private static func usableLyrics(_ lines: [MusicLyricLine]) -> Bool {
        var previous = -Double.infinity
        return lines.allSatisfy { line in
            defer { previous = line.time }
            return line.time.isFinite && line.end.isFinite && line.time >= 0 && line.end >= line.time &&
                line.time >= previous &&
                line.words.allSatisfy { $0.time.isFinite && $0.duration.isFinite && $0.duration >= 0 }
        }
    }

    public func played(songID: String, confirmedAt: Date) throws {
        guard !closed, !Task.isCancelled, database.isAvailable, confirmedAt.timeIntervalSince1970.isFinite,
              confirmedAt.timeIntervalSince1970 > 0 else { return }
        let confirmedMs = SQLiteValue.epochMillis(confirmedAt)
        try database.transactionSync { db in
            try Self.pruneInTransaction(db, at: Date())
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
            invalidateAll()
        } else {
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
