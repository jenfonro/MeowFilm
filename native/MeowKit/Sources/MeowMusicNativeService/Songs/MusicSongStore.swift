import Foundation
import MeowMusicPlatform
import MeowStorage

enum MusicSongStore {
    static func filterPersistedSongIDs(_ db: SQLiteConnection, ids: Set<String>) throws -> Set<String> {
        var found = Set<String>()
        let values = Array(ids)
        for start in stride(from: 0, to: values.count, by: 500) {
            let batch = Array(values[start..<min(start + 500, values.count)])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            try db.scan("SELECT song_id FROM music_songs WHERE song_id IN (\(placeholders))", batch.map(SQLiteValue.text)) {
                found.insert(try $0.text(0))
            }
        }
        return found
    }

    static func read(_ db: SQLiteConnection, id: String) throws -> MusicSong? {
        try readSongs(db, ids: [id])[id]
    }

    static func readSongs(_ db: SQLiteConnection, ids: Set<String>) throws -> [String: MusicSong] {
        var songs: [String: MusicSong] = [:]
        let values = Array(ids)
        for start in stride(from: 0, to: values.count, by: 500) {
            let batch = Array(values[start..<min(start + 500, values.count)])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let args = batch.map(SQLiteValue.text)
            try db.scan("SELECT song_id,title,artist,album,duration,baseline_duration,cover_url,artwork_source_key,artwork_source_image FROM music_songs WHERE song_id IN (\(placeholders))", args) { c in
                let id = try c.text(0)
                songs[id] = MusicSong(songID: id, title: try c.text(1), artistText: try c.text(2),
                    album: try c.text(3), durationSeconds: try c.optionalDouble(4) ?? 0,
                    baselineDuration: try c.optionalDouble(5), coverURL: MusicArtworkURL.normalized(try c.text(6)),
                    artworkSourceKey: try c.optionalText(7), artworkSourceImage: try c.optionalText(8))
            }
            try db.scan("SELECT song_id,name FROM music_song_artists WHERE song_id IN (\(placeholders)) ORDER BY song_id,position", args) {
                songs[try $0.text(0)]?.artists.append(try $0.text(1))
            }
            var extras: [String: [SQLiteTreeNodeRow]] = [:]
            try db.scan("SELECT source_key,node_id,parent_id,prop_key,item_index,kind,bool_value,int_value,real_value,text_value FROM music_song_source_extras WHERE song_id IN (\(placeholders)) ORDER BY source_key,node_id", args) {
                extras[try $0.text(0), default: []].append(try SQLiteValueTree.readNodeRow($0, offset: 1))
            }
            var artists: [String: [String]] = [:]
            try db.scan("SELECT source_key,name FROM music_song_source_artists WHERE song_id IN (\(placeholders)) ORDER BY source_key,position", args) {
                artists[try $0.text(0), default: []].append(try $0.text(1))
            }
            try db.scan("SELECT song_id,source_key,platform,info_source,songmid,mid,native_id,hash,name,singer,album_name,duration,img,quality_known FROM music_song_sources WHERE song_id IN (\(placeholders)) ORDER BY song_id,position", args) { c in
                let key = try c.text(1)
                let source = try decodeSource(c, artists: artists[key], extras: extras[key])
                songs[try c.text(0)]?.sources.append(source)
            }
        }
        return songs
    }

    static func decodeSource(_ c: SQLiteCursor, artists: [String]?, extras: [SQLiteTreeNodeRow]?) throws -> MusicSongSource {
        let key = try c.text(1)
        var fields = [SQLiteTreeField("source", .text(try c.text(3)))]
        for (name, column) in [("songmid", 4), ("mid", 5), ("id", 6), ("hash", 7),
                               ("name", 8), ("singer", 9), ("albumName", 10), ("img", 12)] {
            if let value = try c.optionalText(Int32(column)) { fields.append(.init(name, .text(value))) }
        }
        if let duration = try c.optionalDouble(11) { fields.append(.init("duration", .number(duration))) }
        if let known = try c.optionalBool(13) { fields.append(.init("qualityKnown", .boolean(known))) }
        if let names = artists { fields.append(.init("artistNames", .array(names.map(SQLiteTreeValue.text)))) }
        let tree = try extras.map(SQLiteValueTree.decode)
        if case .object(let overrides)? = tree.flatMap({ MusicWireCodec.field("musicInfo", in: $0) }) {
            for field in overrides { MusicWireCodec.setField(field.name, field.value, in: &fields) }
        }
        return MusicSongSource(sourceKey: key, platform: try c.text(2), musicInfo: .object(fields),
            extras: tree.flatMap { MusicWireCodec.field("source", in: $0) })
    }

    static func sourcePayload(_ source: MusicSongSource) throws -> SQLiteTreeValue {
        let info = source.musicInfo
        let scalarKeys: Set<String> = ["source", "hash", "name", "singer", "albumName", "duration", "img", "qualityKnown", "artistNames"]
        guard case .object(let fields) = info else { throw MusicServiceError.invalidResponse }
        return SQLiteTreeValue.object([.init("musicInfo", .object(fields.filter { !scalarKeys.contains($0.name) })),
            .init("source", source.extras ?? .object([]))])
    }

    static func sourceValues(_ source: MusicSongSource) -> [SQLiteValue] {
        let info = source.musicInfo
        let known: Bool?
        if case .boolean(let value)? = MusicWireCodec.field("qualityKnown", in: info) { known = value }
        else { known = nil }
        return [
            .text(source.platform), .text(source.platform),
            .text(source.identity), .optional(source.optionalText("mid")),
            .optional(MusicWireCodec.field("id", in: info).map { MusicWireCodec.exactID($0) }),
            .optional(source.optionalText("hash")), .optional(source.optionalText("name")),
            .optional(source.optionalText("singer")), .optional(source.optionalText("albumName")),
            source.durationSeconds > 0 ? .real(source.durationSeconds) : .null,
            .optional(source.optionalText("img")), .optional(known)
        ]
    }

    static func upsert(_ db: SQLiteConnection, song: MusicSong) throws {
        let id = song.songID
        try db.upsert("music_songs", columns: ["song_id", "title", "artist", "album", "duration", "baseline_duration",
            "cover_url", "artwork_source_key", "artwork_source_image", "match_key", "search_query"], values: [
                .text(id), .text(song.title), .text(song.artistText), .text(song.album),
                song.durationSeconds > 0 ? .real(song.durationSeconds) : .null, .optional(song.baselineDuration),
                .text(song.coverURL?.absoluteString ?? ""), .optional(song.artworkSourceKey), .optional(song.artworkSourceImage),
                .optional(song.recording.lookupKey), .text(MusicRecordingIdentity.normalize(song.title + " " + song.artistText))
            ], key: ["song_id"])
        try db.execute("DELETE FROM music_song_artists WHERE song_id=?", [.text(id)])
        for (position, name) in song.artists.enumerated() {
            try db.execute("INSERT INTO music_song_artists(song_id,position,name) VALUES(?,?,?)", [.text(id), .integer(position), .text(name)])
        }
        for (position, source) in song.sources.enumerated() {
            if let owner = try db.queryOne("SELECT song_id FROM music_song_sources WHERE source_key=?", [.text(source.sourceKey)], map: { try $0.text(0) }), owner != id {
                throw MusicServiceError.nativeIDConflict
            }
            let info = source.musicInfo
            try db.upsert("music_song_sources", columns: ["song_id", "source_key", "position", "platform", "info_source",
                "songmid", "mid", "native_id", "hash", "name", "singer", "album_name", "duration", "img", "quality_known"], values: [
                    .text(id), .text(source.sourceKey), .integer(position)
                ] + sourceValues(source), key: ["song_id", "source_key"])
            try db.execute("DELETE FROM music_song_source_artists WHERE song_id=? AND source_key=?", [.text(id), .text(source.sourceKey)])
            if case .array(let names)? = MusicWireCodec.field("artistNames", in: info) {
                for (index, name) in names.enumerated() {
                    guard case .text(let name) = name else { throw MusicServiceError.invalidResponse }
                    try db.execute("INSERT INTO music_song_source_artists(song_id,source_key,position,name) VALUES(?,?,?,?)",
                        [.text(id), .text(source.sourceKey), .integer(index), .text(name)])
                }
            }
            let payload = try sourcePayload(source)
            try db.execute("DELETE FROM music_song_source_extras WHERE song_id=? AND source_key=?", [.text(id), .text(source.sourceKey)])
            let columns = ["song_id", "source_key"] + SQLiteValueTree.columns
            let placeholders = Array(repeating: "?", count: columns.count).joined(separator: ",")
            for row in try SQLiteValueTree.rows(payload) {
                try db.execute("INSERT INTO music_song_source_extras(\(columns.joined(separator: ","))) VALUES(\(placeholders))", [.text(id), .text(source.sourceKey)] + row)
            }
        }
    }

    static func updateDuration(_ db: SQLiteConnection, songID: String, duration: Double) throws {
        try db.execute(
            "UPDATE music_songs SET duration=?,baseline_duration=COALESCE(baseline_duration,?) WHERE song_id=?",
            [.real(duration), .real(duration), .text(songID)]
        )
    }

    static func updateArtwork(_ db: SQLiteConnection, songID: String, coverURL: URL?, sourceKey: String?) throws {
        try db.execute(
            "UPDATE music_songs SET cover_url=?,artwork_source_key=? WHERE song_id=?",
            [.text(coverURL?.absoluteString ?? ""), .optional(sourceKey), .text(songID)]
        )
    }

    /// Removes durable `music_songs` rows no longer referenced by any collection, queue, history, or exclusion table.
    static func pruneOrphans(_ db: SQLiteConnection) throws {
        try db.execute(
            "DELETE FROM music_songs " +
            "WHERE NOT EXISTS (SELECT 1 FROM music_collection_songs WHERE song_id=music_songs.song_id) " +
            "AND NOT EXISTS (SELECT 1 FROM music_collection_binding_map WHERE song_id=music_songs.song_id) " +
            "AND NOT EXISTS (SELECT 1 FROM music_queue_entries WHERE song_id=music_songs.song_id) " +
            "AND NOT EXISTS (SELECT 1 FROM music_history_playlist_entries WHERE song_id=music_songs.song_id) " +
            "AND NOT EXISTS (SELECT 1 FROM music_history_day_songs WHERE song_id=music_songs.song_id) " +
            "AND NOT EXISTS (SELECT 1 FROM ios_music_play_context_extras WHERE similar_based_on_song_id=music_songs.song_id) " +
            "AND NOT EXISTS (SELECT 1 FROM ios_music_queue_similar_state WHERE seed_song_id=music_songs.song_id) " +
            "AND NOT EXISTS (SELECT 1 FROM ios_music_queue_similar_return_entries WHERE song_id=music_songs.song_id) " +
            "AND NOT EXISTS (SELECT 1 FROM ios_music_queue_similar_batches WHERE based_on_song_id=music_songs.song_id) " +
            "AND NOT EXISTS (SELECT 1 FROM music_source_exclusions WHERE song_id=music_songs.song_id)"
        )
    }
}
