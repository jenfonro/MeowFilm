import Foundation
import MeowJSON
import MeowMusicPlatform
import MeowStorage

public final class MusicExclusionService: Sendable {
    private let dataDatabase: SQLiteDatabase
    private let songs: MusicSongService
    private let scope: String
    public init(dataDatabase: SQLiteDatabase, songs: MusicSongService, scope: String = "device") {
        self.dataDatabase = dataDatabase
        self.songs = songs
        self.scope = scope
    }

    public func sourceExclusions() throws -> [MusicSourceExclusion] {
        try dataDatabase.readSync { try Self.read($0, scope: scope) }
    }

    static func read(_ db: SQLiteConnection, scope: String) throws -> [MusicSourceExclusion] {
        try db.query("SELECT exclusion_id,song_id,provider,platform,source_key,title,artist,excluded_at_ms FROM music_source_exclusions WHERE scope=? ORDER BY position", [.text(scope)]) {
            .init(exclusionID: try $0.text(0), songID: try $0.text(1), provider: try $0.text(2), platform: try $0.text(3),
                sourceKey: try $0.optionalText(4), title: try $0.text(5), artist: try $0.text(6), createdAt: try $0.dateFromMillis(7))
        }
    }

    public func isSourceExcluded(songID: String, provider: String, platform: String) throws -> Bool {
        try dataDatabase.readSync { db in
            try db.queryOne("SELECT 1 FROM music_source_exclusions WHERE scope=? AND song_id=? AND provider=? AND platform=? AND source_key IS NULL",
                [.text(scope), .text(songID), .text(MusicSourceExclusion.providerID(provider, platform: platform)), .text(platform)]) { _ in true } == true
        }
    }

    public func recordingExclusions(for song: MusicSong) throws -> Set<String> {
        var keys = Set(try dataDatabase.readSync { db in
            try db.query("SELECT source_key FROM music_source_exclusions WHERE scope=? AND song_id=? AND source_key IS NOT NULL", [.text(scope), .text(song.songID)]) { try $0.text(0) }
        })
        if let primary = song.sources.first?.sourceKey, song.sources.allSatisfy({ keys.contains($0.sourceKey) }) { keys.remove(primary) }
        return keys
    }

    public func excludeSource(songID: String, provider: String, platform: String) throws {
        let song = try songs.readSong(songID)
        guard !provider.isEmpty, MusicPlatformID(rawValue: platform) != nil else { throw MusicServiceError.invalidRequest }
        try insert(song: song, provider: MusicSourceExclusion.providerID(provider, platform: platform), platform: platform, sourceKey: nil)
    }

    public func excludeRecordingSource(songID: String, sourceKey: String) throws {
        let song = try songs.readSong(songID)
        guard let source = song.sources.first(where: { $0.sourceKey == sourceKey }) else { throw MusicServiceError.notFound }
        let excluded = try recordingExclusions(for: song)
        guard song.sources.contains(where: { $0.sourceKey != sourceKey && !excluded.contains($0.sourceKey) }) else { throw MusicServiceError.invalidRequest }
        try insert(song: song, provider: "", platform: source.platform, sourceKey: sourceKey)
    }

    private func insert(song: MusicSong, provider: String, platform: String, sourceKey: String?, at: Date = Date(), providerName: String = "") throws {
        try dataDatabase.transactionSync { db in
            try ensurePlaybackSettingsRow(db, scope: scope)
            let exists = try db.queryOne("SELECT 1 FROM music_source_exclusions WHERE scope=? AND song_id=? AND platform=? AND source_key IS ? AND (? IS NOT NULL OR provider=?)",
                [.text(scope), .text(song.songID), .text(platform), .optional(sourceKey), .optional(sourceKey), .text(provider)]) { _ in true }
            guard exists != true else { return }
            try db.execute("INSERT INTO music_source_exclusions(scope,exclusion_id,position,song_id,provider,platform,provider_name,title,artist,excluded_at_ms,source_key) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM music_source_exclusions WHERE scope=?),?,?,?,?,?,?,?,?)",
                [.text(scope), .text(UUID().uuidString.lowercased()), .text(scope), .text(song.songID), .text(provider),
                    .text(platform), .text(providerName), .text(song.title), .text(song.artistText), .epochMillis(at), .optional(sourceKey)])
        }
    }

    public func restoreSourceExclusion(id: String) throws {
        try dataDatabase.transactionSync { db in
            try ensurePlaybackSettingsRow(db, scope: scope)
            try db.execute("DELETE FROM music_source_exclusions WHERE scope=? AND exclusion_id=?", [.text(scope), .text(id)])
        }
    }

    public func exportSourceExclusionsTransferFields() throws -> [[String: Any]] {
        try dataDatabase.readSync { db in
            try db.query("SELECT song_id,provider,platform,provider_name,title,artist,source_key,excluded_at_ms FROM music_source_exclusions WHERE scope=? ORDER BY position", [.text(scope)]) {
                ["songId": try $0.text(0), "provider": try $0.text(1), "platform": try $0.text(2), "providerName": try $0.text(3),
                    "title": try $0.text(4), "artist": try $0.text(5), "sourceKey": try $0.optionalText(6) as Any? ?? NSNull(), "excludedAtMs": try $0.int64(7)]
            }
        }
    }

    public func importSourceExclusionsTransferFields(_ rows: [Any]) throws {
        try dataDatabase.transactionSync { db in
            try ensurePlaybackSettingsRow(db, scope: scope)
            try db.execute("DELETE FROM music_source_exclusions WHERE scope=?", [.text(scope)])
            var seen = Set<String>()
            for raw in rows {
                guard let fields = raw as? JSONObject.Fields, let rawID = fields.string("songId"),
                      let platform = fields.string("platform"), MusicPlatformID(rawValue: platform) != nil else { continue }
                let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else { continue }
                let rawProvider = (fields.string("provider") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let provider = rawProvider.isEmpty ? "" : MusicSourceExclusion.providerID(rawProvider, platform: platform)
                let sourceKey: String?
                if fields["sourceKey"] == nil || fields["sourceKey"] is NSNull {
                    guard !provider.isEmpty else { continue }
                    sourceKey = nil
                } else {
                    guard let key = fields.string("sourceKey")?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { continue }
                    sourceKey = key
                }
                let key = MusicWireCodec.canonicalStrings([id, platform, sourceKey ?? provider])
                guard seen.insert(key).inserted else { continue }
                try db.execute("INSERT INTO music_source_exclusions(scope,exclusion_id,position,song_id,provider,platform,provider_name,title,artist,excluded_at_ms,source_key) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                    [.text(scope), .text(UUID().uuidString.lowercased()), .integer(seen.count - 1), .text(id), .text(provider), .text(platform),
                        .text(fields.string("providerName") ?? ""), .text(fields.string("title") ?? ""), .text(fields.string("artist") ?? ""),
                        .integer(fields.int64("excludedAtMs") ?? 0), .optional(sourceKey)])
            }
        }
    }
}
