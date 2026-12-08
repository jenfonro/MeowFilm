import Foundation
import MeowMusicPlatform
import MeowStorage

enum MusicSongMatchStore {
    static func record(_ db: SQLiteConnection, songID: String, observation: MusicSearchObservation, sourceKeys: [String]) throws {
        let now = Int64(observation.checkedAt.rounded())
        let latest = try db.queryOne("SELECT started_at_ms,sort_order FROM ios_music_source_discovery_observations WHERE song_id=? AND platform=? AND position=0", [.text(songID), .text(observation.platform)]) {
            (try $0.int64(0), try $0.int64(1))
        }
        if let latest, latest.0 > Int64(observation.startedAt) || latest.0 == Int64(observation.startedAt) && latest.1 > Int64(bitPattern: observation.order) { return }
        try db.upsert("ios_music_source_discovery", columns: ["song_id", "updated_at_ms", "stored_bytes"], values: [.text(songID), .integer(now), .integer(sourceKeys.reduce(0) { $0 + $1.utf8.count })], key: ["song_id"])
        try db.upsert("ios_music_source_discovery_platforms", columns: ["song_id", "platform", "checked_at_ms"],
            values: [.text(songID), .text(observation.platform), .integer(now)], key: ["song_id", "platform"])
        try db.execute("DELETE FROM ios_music_source_discovery_keys WHERE song_id=? AND platform=?", [.text(songID), .text(observation.platform)])
        for (position, key) in Array(Set(sourceKeys)).sorted().enumerated() {
            try db.execute("INSERT INTO ios_music_source_discovery_keys(song_id,platform,position,source_key) VALUES(?,?,?,?)", [.text(songID), .text(observation.platform), .integer(position), .text(key)])
        }
        let columns = ["song_id", "platform", "position", "request_id", "started_at_ms", "sort_order", "checked_at_ms", "obs_platform", "query_text", "context", "page", "limit_count", "obs_scope", "outcome", "failure_code"]
        try db.upsert("ios_music_source_discovery_observations", columns: columns, values: [.text(songID), .text(observation.platform), .integer(0), .text(observation.requestID.uuidString), .integer(Int64(observation.startedAt)), .integer(Int64(bitPattern: observation.order)), .integer(now), .text(observation.platform), .text(observation.query), .text(observation.context), .integer(observation.page), .integer(observation.limit), .text(observation.scope.rawValue), .text(observation.outcome.rawValue), .optional(observation.failureCode)], key: ["song_id", "platform", "position"])
        try db.execute("UPDATE ios_music_source_discovery SET stored_bytes=(SELECT coalesce(sum(length(source_key)),0) FROM ios_music_source_discovery_keys WHERE song_id=?)+(SELECT coalesce(sum(length(query_text)+length(context)+256),0) FROM ios_music_source_discovery_observations WHERE song_id=?) WHERE song_id=?", [.text(songID), .text(songID), .text(songID)])
        try db.execute("DELETE FROM ios_music_source_discovery WHERE updated_at_ms<?", [.integer(now - 30 * 24 * 60 * 60 * 1000)])
        try db.execute("DELETE FROM ios_music_source_discovery WHERE song_id IN (SELECT song_id FROM (SELECT song_id,sum(stored_bytes) OVER (ORDER BY updated_at_ms DESC,song_id) AS total FROM ios_music_source_discovery) WHERE total>?)", [.integer(4 * 1024 * 1024)])
    }

    static func observations(_ db: SQLiteConnection, songID: String) throws -> [MusicSearchObservation] {
        return try db.query("SELECT request_id,started_at_ms,sort_order,checked_at_ms,obs_platform,query_text,context,page,limit_count,obs_scope,outcome,failure_code FROM ios_music_source_discovery_observations WHERE song_id=? ORDER BY checked_at_ms DESC", [.text(songID)]) { c in
            guard let requestID = UUID(uuidString: try c.text(0)), let scope = MusicSearchObservation.Scope(rawValue: try c.text(9)), let outcome = MusicSearchObservation.Outcome(rawValue: try c.text(10)) else { throw MusicServiceError.corruptStorage }
            return .init(requestID: requestID, startedAt: Double(try c.int64(1)), order: UInt64(bitPattern: try c.int64(2)), checkedAt: Double(try c.int64(3)), platform: try c.text(4), query: try c.text(5), context: try c.text(6), page: try c.integer(7), limit: try c.integer(8), scope: scope, outcome: outcome, failure: try c.optionalText(11).flatMap(MusicServiceError.init(rawValue:)))
        }
    }

    static func clear(_ db: SQLiteConnection) throws { try db.execute("DELETE FROM ios_music_source_discovery", []) }
    static func stats(_ db: SQLiteConnection) throws -> (Int, Int64) { try db.queryOne("SELECT count(*),coalesce(sum(stored_bytes),0) FROM ios_music_source_discovery") { (try $0.integer(0), try $0.int64(1)) } ?? (0, 0) }
}
