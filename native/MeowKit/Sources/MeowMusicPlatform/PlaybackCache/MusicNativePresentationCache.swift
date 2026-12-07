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

    private func pruneInTransaction(_ db: SQLiteConnection, at: Date) throws {
        let cutoff = SQLiteValue.epochMillis(at.addingTimeInterval(-Self.lifetime))
        try db.execute("DELETE FROM cached_music_lyrics WHERE updated_at_ms<=?", [cutoff])
    }

    public func lyrics(songID: String, authorization: MusicQueueAuthorization) -> MusicLyricDisplaySnapshot? {
        guard !closed, !Task.isCancelled, authorization.isActive else { return nil }
        do {
            let value = try database.readSync { db in
                try SQLiteDatabase.readSnapshot(db) { db -> MusicLyricDisplaySnapshot? in
                    let now = Date()
                    guard let sourceKey = try db.queryOne(
                        "SELECT source_key FROM cached_music_lyrics WHERE song_id=? AND updated_at_ms>?",
                        [.text(songID), .epochMillis(now.addingTimeInterval(-Self.lifetime))],
                        map: { try $0.text(0) }
                    ) else { return nil }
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
                    return .init(songID: songID, sourceKey: sourceKey, lines: lines)
                }
            }
            return try authorization.perform { !Task.isCancelled ? value : nil }
        } catch {
            if !(error is CancellationError) {
                DebugRuntime.logError(.storage, sub: "music.presentationCache", event: "readLyrics.error", error: error)
            }
            return nil
        }
    }

    public func storeLyrics(_ lines: [MusicLyricLine], sourceKey: String, songID: String,
                            authorization: MusicQueueAuthorization) {
        guard !closed, !Task.isCancelled, authorization.isActive,
              !lines.isEmpty, Self.usableLyrics(lines) else { return }
        let bytes = lines.reduce(songID.utf8.count + sourceKey.utf8.count) {
            $0 + 96 + $1.text.utf8.count + $1.translation.utf8.count + $1.romanization.utf8.count +
                $1.words.reduce(0) { $0 + 48 + $1.text.utf8.count }
        }
        guard bytes <= Self.maximumLyricBytes else { return }

        do {
            try database.writeSync { db in
                let at = Date()
                try SQLiteDatabase.transaction(db, commit: { action in
                    try authorization.perform { try action() }
                }) { db in
                    try db.execute("DELETE FROM cached_music_lyrics WHERE song_id=?", [.text(songID)])
                    try pruneInTransaction(db, at: at)
                    try db.execute(
                        "INSERT INTO cached_music_lyrics(song_id, source_key, updated_at_ms, stored_bytes) VALUES(?,?,?,?)",
                        [.text(songID), .text(sourceKey), .epochMillis(at), .integer(bytes)]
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
        } catch {
            if !(error is CancellationError) {
                DebugRuntime.logError(.storage, sub: "music.presentationCache", event: "storeLyrics.error", error: error)
            }
        }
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

    public func played(songID: String, confirmedAt: Date) {
        guard !closed, !Task.isCancelled, confirmedAt.timeIntervalSince1970.isFinite,
              confirmedAt.timeIntervalSince1970 > 0 else { return }
        let oldest = Date().addingTimeInterval(-Self.lifetime)
        let confirmedMs = SQLiteValue.epochMillis(confirmedAt)
        let oldestMs = SQLiteValue.epochMillis(oldest)
        do {
            try database.writeSync { db in
                if !closed {
                    try SQLiteDatabase.transaction(db, commit: { try $0() }) { db in
                        try db.execute(
                            "UPDATE cached_music_lyrics SET updated_at_ms=? WHERE song_id=? AND updated_at_ms<? AND updated_at_ms>?",
                            [confirmedMs, .text(songID), confirmedMs, oldestMs]
                        )
                    }
                }
            }
        } catch {
            if !(error is CancellationError) {
                DebugRuntime.logError(.storage, sub: "music.presentationCache", event: "played.error", error: error)
            }
        }
    }

    public func clear() throws {
        try removeCleared()
    }

    private func removeCleared() throws {
        guard !closed else { return }
        try database.transactionSync { db in
            try db.execute("DELETE FROM cached_music_lyrics")
        }
    }

    public func stats() -> MusicPresentationCacheStats {
        if closed {
            return MusicPresentationCacheStats(
                imageCount: 0,
                imageBytes: 0,
                lyricCount: 0,
                lyricBytes: 0,
                totalBytes: 0,
                capacityBytes: 0,
                diskFileCount: 0,
                diskBytes: 0,
                closed: true
            )
        }
        let lyricRow: (Int, Int64) = (try? database.readSync { db in
            try db.queryOne(
                "SELECT count(*), coalesce(sum(stored_bytes), 0) FROM cached_music_lyrics"
            ) { (try $0.integer(0), try $0.int64(1)) } ?? (0, 0)
        }) ?? (0, 0)
        return MusicPresentationCacheStats(
            imageCount: 0,
            imageBytes: 0,
            lyricCount: lyricRow.0,
            lyricBytes: lyricRow.1,
            totalBytes: lyricRow.1,
            capacityBytes: 0,
            diskFileCount: 0,
            diskBytes: 0,
            closed: closed
        )
    }

    public func debugStats() -> DebugJSONValue {
        let s = stats()
        return .object([
            "imageCount": .int(s.imageCount),
            "imageBytes": .integer(s.imageBytes),
            "lyricCount": .int(s.lyricCount),
            "lyricBytes": .integer(s.lyricBytes),
            "totalBytes": .integer(s.totalBytes),
            "capacityBytes": .integer(s.capacityBytes),
            "diskFileCount": .int(s.diskFileCount),
            "diskBytes": .integer(s.diskBytes),
            "closed": .bool(s.closed)
        ])
    }

    public func close() {
        closed = true
    }
}
