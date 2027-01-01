import Foundation
import MeowMusicPlatform
import MeowStorage

public struct MusicSearchStore: Sendable {
    public struct Key: Sendable {
        let bindings: [SQLiteValue]
        let lifetime: TimeInterval
        public init(scope: String, songs: Bool, query: String, policy: String, minutes: Int) {
            bindings = [.text(scope), .text(songs ? "songs" : "playlists"), .text(query), .text(policy)]
            lifetime = TimeInterval(minutes) * 60
        }
    }

    // The provider key remains stable when adoption changes a song ID or merges sources.
    public typealias SongItem = (key: String, track: MusicSong)
    public struct Page: Sendable {
        public fileprivate(set) var songs: [SongItem] = []
        public fileprivate(set) var playlists: [MusicPublicBrowseCollection] = []
        public fileprivate(set) var fusedRanks: [String: Int] = [:]
        public let next: Int?
    }

    let database: SQLiteDatabase
    let songs: MusicSongService
    let preferences: MusicPreferencesService
    private static let predicate = "scope=? AND kind=? AND query_text=? AND policy_signature=?"

    // A skipped song still occupies its physical position. Use the same
    // eligibility predicate when reading a page and counting its saved prefix.
    private static let eligibleItem = """
        (i.kind='playlists' OR EXISTS (
            SELECT 1 FROM cached_music_search_item_sources AS s
            WHERE s.scope=i.scope AND s.kind=i.kind AND s.query_text=i.query_text
              AND s.policy_signature=i.policy_signature AND s.platform=i.platform
              AND s.item_position=i.position
        ))
        """

    public func purge(all: Bool = false) async throws {
        try await database.transaction { db in
            if all { _ = try db.execute("DELETE FROM cached_music_search_queries") }
            else { _ = try db.execute("DELETE FROM cached_music_search_queries WHERE expires_at_ms<=?", [.epochMillis(Date())]) }
        }
    }

    public func read(_ key: Key) async throws -> (round: Int, pages: [MusicPlatformID: Page]) {
        guard database.isAvailable, key.lifetime > 0 else { return (0, [:]) }
        let (round, saved) = try await database.transaction { db -> (Int, [MusicPlatformID: Page]) in
            let now = SQLiteValue.epochMillis(Date())
            let whereKey = Self.predicate
            _ = try db.execute("DELETE FROM cached_music_search_queries WHERE \(whereKey) AND expires_at_ms<=?", key.bindings + [now])
            guard let round = try db.queryOne("SELECT round FROM cached_music_search_queries WHERE \(whereKey)",
                                              key.bindings, map: { try $0.integer(0) }) else { return (0, [:]) }
            _ = try db.execute("UPDATE cached_music_search_queries SET last_used_at_ms=? WHERE \(whereKey)", [now] + key.bindings)
            var pages: [MusicPlatformID: Page] = [:]
            try db.scan("SELECT platform,next_page,has_more FROM cached_music_search_providers WHERE \(whereKey) AND completed=1", key.bindings) { c in
                guard let platform = MusicPlatformID(rawValue: try c.text(0)) else { throw MusicServiceError.invalidResponse }
                pages[platform] = Page(next: try c.bool(2) ? c.integer(1) : nil)
            }
            guard !pages.isEmpty else { return (round, pages) }

            struct ItemLocator: Hashable {
                let platform: String
                let position: Int
            }
            struct SourceLocator: Hashable {
                let platform: String
                let itemPosition: Int
                let sourcePosition: Int
            }

            let isSongs = key.bindings[1] == .text("songs")
            var itemArtists: [ItemLocator: [String]] = [:]
            var itemSources: [ItemLocator: [MusicSongSource]] = [:]

            if isSongs {
                try db.scan("""
                    SELECT platform,item_position,name
                    FROM cached_music_search_item_artists
                    WHERE \(whereKey)
                    ORDER BY platform,item_position,artist_position
                    """, key.bindings) { c in
                    itemArtists[ItemLocator(platform: try c.text(0), position: try c.integer(1)), default: []].append(try c.text(2))
                }

                var sourceArtists: [SourceLocator: [String]] = [:]
                try db.scan("""
                    SELECT platform,item_position,source_position,name
                    FROM cached_music_search_item_source_artists
                    WHERE \(whereKey)
                    ORDER BY platform,item_position,source_position,artist_position
                    """, key.bindings) { c in
                    let locator = SourceLocator(platform: try c.text(0), itemPosition: try c.integer(1), sourcePosition: try c.integer(2))
                    sourceArtists[locator, default: []].append(try c.text(3))
                }

                var sourceExtras: [SourceLocator: [SQLiteTreeNodeRow]] = [:]
                try db.scan("""
                    SELECT platform,item_position,source_position,node_id,parent_id,prop_key,item_index,value_kind,bool_value,int_value,real_value,text_value
                    FROM cached_music_search_item_source_extras
                    WHERE \(whereKey)
                    ORDER BY platform,item_position,source_position,node_id
                    """, key.bindings) { c in
                    let locator = SourceLocator(platform: try c.text(0), itemPosition: try c.integer(1), sourcePosition: try c.integer(2))
                    sourceExtras[locator, default: []].append(try SQLiteValueTree.readNodeRow(c, offset: 3))
                }

                try db.scan("""
                    SELECT source_position,source_key,source_platform,info_source,songmid,mid,native_id,hash,name,singer,album_name,duration,img,quality_known,platform,item_position
                    FROM cached_music_search_item_sources
                    WHERE \(whereKey)
                    ORDER BY platform,item_position,source_position
                    """, key.bindings) { c in
                    let sourcePosition = try c.integer(0)
                    let platform = try c.text(14)
                    let itemPosition = try c.integer(15)
                    let locator = SourceLocator(platform: platform, itemPosition: itemPosition, sourcePosition: sourcePosition)
                    let names = sourceArtists[locator]
                    let extras = sourceExtras[locator]
                    let decoded = try MusicSongStore.decodeSource(
                        c,
                        artists: names.flatMap { $0.isEmpty ? nil : $0 },
                        extras: extras.flatMap { $0.isEmpty ? nil : $0 }
                    )
                    itemSources[ItemLocator(platform: platform, position: itemPosition), default: []].append(decoded)
                }
            }

            try db.scan("""
                SELECT platform,position,rank,item_key,song_id,remote_id,title,artist,album,duration_sec,cover_url,creator,song_count,play_count
                FROM cached_music_search_items AS i WHERE \(whereKey) AND \(Self.eligibleItem) ORDER BY platform,position
                """, key.bindings) { item in
                let rawPlatform = try item.text(0)
                guard let platform = MusicPlatformID(rawValue: rawPlatform), pages[platform] != nil else { return }
                let position = try item.integer(1)
                let itemKey = try item.text(3)
                pages[platform]?.fusedRanks[itemKey] = try item.integer(2)
                let cover = MusicArtworkURL.normalized(try item.text(10))
                if let id = try item.optionalText(4) {
                    let locator = ItemLocator(platform: rawPlatform, position: position)
                    let track = try MusicSong(
                        songID: id,
                        title: item.text(6),
                        artists: itemArtists[locator] ?? [],
                        artistText: item.text(7),
                        album: item.text(8),
                        durationSeconds: item.optionalDouble(9) ?? 0,
                        coverURL: cover,
                        sources: itemSources[locator] ?? []
                    )
                    pages[platform]?.songs.append((itemKey, track))
                } else {
                    pages[platform]?.playlists.append(try MusicPublicBrowseCollection(
                        platform: platform,
                        nativeID: item.text(5),
                        title: item.text(6),
                        creator: item.text(11),
                        artwork: cover,
                        count: item.optionalInteger(12),
                        playCount: item.optionalInteger(13)
                    ))
                }
            }
            return (round, pages)
        }
        var pages = saved
        for (platform, page) in saved where !page.songs.isEmpty {
            let adopted = try await songs.adoptSongs(page.songs.map { $0.track }, authoritative: true, durable: false,
                metadataPolicy: preferences.metadataPreferencesSync())
            pages[platform]?.songs = zip(page.songs, adopted).map { item, track in (item.key, track) }
        }
        return (round, pages)
    }

    public func write(_ key: Key, round: Int, platform: MusicPlatformID, number: Int, next: Int?,
                      songs: [SongItem], playlists: [MusicPublicBrowseCollection], fusedRanks: [String: Int]) async throws {
        guard database.isAvailable, key.lifetime > 0 else { return }
        try await database.transaction { db in
            let now = Date()
            var bytes = 0
            func insert(_ table: String, _ args: [SQLiteValue]) throws {
                bytes += args.reduce(0) { $0 + $1.byteCount }
                let slots = Array(repeating: "?", count: args.count).joined(separator: ",")
                _ = try db.execute("INSERT INTO \(table) VALUES(\(slots))", args)
            }
            let provider = key.bindings + [SQLiteValue.text(platform.rawValue)]
            let filter = Self.predicate + " AND platform=?"
            _ = try db.execute("DELETE FROM cached_music_search_queries WHERE expires_at_ms<=?", [.epochMillis(now)])
            if let cursor = try db.queryOne("SELECT next_page,has_more FROM cached_music_search_providers WHERE \(filter)", provider,
                map: { try ($0.integer(0), $0.bool(1)) }), !cursor.1 || cursor.0 > number { return }
            _ = try db.execute("""
                INSERT INTO cached_music_search_queries VALUES(?,?,?,?,?,?,?,?,0)
                ON CONFLICT(scope,kind,query_text,policy_signature) DO UPDATE SET
                    round=max(round,excluded.round),updated_at_ms=excluded.updated_at_ms,
                    last_used_at_ms=excluded.last_used_at_ms,expires_at_ms=excluded.expires_at_ms
                """, key.bindings + [.integer(round), .epochMillis(now), .epochMillis(now),
                    .epochMillis(now.addingTimeInterval(key.lifetime))])
            _ = try db.execute("""
                INSERT INTO cached_music_search_providers VALUES(?,?,?,?,?,?,?,1,NULL)
                ON CONFLICT(scope,kind,query_text,policy_signature,platform) DO UPDATE SET
                    next_page=excluded.next_page,has_more=excluded.has_more
                """, provider + [.integer(next ?? number + 1), .bool(next != nil)])
            // A new platform can reorder any earlier provider in the first round.
            let existing = try db.query("""
                SELECT platform,position,item_key,rank FROM cached_music_search_items WHERE \(Self.predicate)
                """, key.bindings) { row in
                try (row.text(0), row.integer(1), row.text(2), row.integer(3))
            }
            for (source, position, id, previous) in existing {
                guard let rank = fusedRanks[id], rank != previous else { continue }
                _ = try db.execute("UPDATE cached_music_search_items SET rank=? WHERE \(filter) AND position=?",
                    [.integer(rank)] + key.bindings + [.text(source), .integer(position)])
            }
            let prefix = try db.queryOne("""
                SELECT count(*) FILTER (WHERE \(Self.eligibleItem)), coalesce(max(position)+1,0)
                FROM cached_music_search_items AS i WHERE \(filter)
                """, provider) { try ($0.integer(0), $0.integer(1)) }!
            let (count, nextPosition) = prefix
            if nextPosition == 0 { bytes += provider.reduce(32) { $0 + $1.byteCount } }
            for (i, item) in songs.lazy.filter({ !$0.track.sources.isEmpty }).enumerated().dropFirst(count) {
                let (id, song) = item
                let row = provider + [SQLiteValue.integer(nextPosition + i - count)]
                guard let rank = fusedRanks[id] else { throw MusicServiceError.invalidResponse }
                let values: [SQLiteValue] = [.integer(rank), .text(id), .text(song.songID),
                    .null, .text(song.title), .text(song.artistText), .text(song.album), .real(song.durationSeconds),
                    .text(song.coverURL?.absoluteString ?? ""), .text(""), .null, .null]
                try insert("cached_music_search_items", row + values)
                for (index, name) in song.artists.enumerated() {
                    try insert("cached_music_search_item_artists", row + [.integer(index), .text(name)])
                }
                for (position, source) in song.sources.enumerated() {
                    let prefix = row + [SQLiteValue.integer(position)]
                    try insert("cached_music_search_item_sources", prefix + [.text(source.sourceKey)] + MusicSongStore.sourceValues(source))
                    if case .array(let names)? = MusicWireCodec.field("artistNames", in: source.musicInfo) {
                        for (index, name) in names.enumerated() {
                            guard case .text(let text) = name else { throw MusicServiceError.invalidResponse }
                            try insert("cached_music_search_item_source_artists", prefix + [.integer(index), .text(text)])
                        }
                    }
                    for node in try SQLiteValueTree.rows(MusicSongStore.sourcePayload(source)) {
                        try insert("cached_music_search_item_source_extras", prefix + node)
                    }
                }
            }
            for (i, list) in playlists.enumerated().dropFirst(count) {
                guard let rank = fusedRanks[list.id] else { throw MusicServiceError.invalidResponse }
                let values: [SQLiteValue] = [.integer(i), .integer(rank), .text(list.id),
                    .null, .text(list.nativeID), .text(list.title), .text(""), .text(""), .null,
                    .text(list.artwork?.absoluteString ?? ""), .text(list.creator), .optional(list.count), .optional(list.playCount)]
                try insert("cached_music_search_items", provider + values)
            }
            _ = try db.execute("UPDATE cached_music_search_queries SET estimated_bytes=estimated_bytes+? WHERE \(Self.predicate)", [.integer(bytes)] + key.bindings)
            _ = try db.execute("""
                DELETE FROM cached_music_search_queries WHERE rowid IN (
                    SELECT rowid FROM (
                        SELECT rowid, row_number() OVER w AS n, sum(estimated_bytes) OVER w AS used
                        FROM cached_music_search_queries WINDOW w AS (ORDER BY last_used_at_ms DESC, rowid DESC)
                    ) WHERE n > 64 OR used > 16777216)
                """)
        }
    }
}
