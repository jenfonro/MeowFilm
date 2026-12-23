import Foundation
import MeowJSON
import MeowMusicPlatform
import MeowStorage
import Synchronization

public final class MusicExclusionService: Sendable {
    private struct State {
        var sourceExclusions: [MusicSourceExclusion]?
    }
    private let state = Mutex(State())
    public var cachedSourceExclusions: [MusicSourceExclusion]? { state.withLock { $0.sourceExclusions } }

    private let changeObservers = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])
    private let dataDatabase: SQLiteDatabase
    private let songs: MusicSongService
    private let scope: String
    public init(dataDatabase: SQLiteDatabase, songs: MusicSongService, scope: String = "device") {
        self.dataDatabase = dataDatabase
        self.songs = songs
        self.scope = scope
    }

    public func changes() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream { continuation in
            changeObservers.withLock { $0[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.changeObservers.withLock { $0.removeValue(forKey: id) }
            }
        }
    }

    private func publishChange() {
        let active = changeObservers.withLock { Array($0.values) }
        for observer in active { observer.yield(()) }
    }

    public func sourceExclusions() async throws -> [MusicSourceExclusion] {
        try await dataDatabase.read { [self] db in try readSourceExclusions(db) }
    }

    func sourceExclusionsSync() throws -> [MusicSourceExclusion] {
        try dataDatabase.readSync { db in try readSourceExclusions(db) }
    }

    private func readSourceExclusions(_ db: SQLiteConnection) throws -> [MusicSourceExclusion] {
        let value = try Self.read(db, scope: scope)
        state.withLock { $0.sourceExclusions = value }
        return value
    }

    static func read(_ db: SQLiteConnection, scope: String) throws -> [MusicSourceExclusion] {
        try db.query("SELECT exclusion_id,song_id,provider,platform,source_key,title,artist,excluded_at_ms FROM music_source_exclusions WHERE scope=? ORDER BY position", [.text(scope)]) {
            .init(exclusionID: try $0.text(0), songID: try $0.text(1), provider: try $0.text(2), platform: try $0.text(3),
                sourceKey: try $0.optionalText(4), title: try $0.text(5), artist: try $0.text(6), createdAt: try $0.dateFromMillis(7))
        }
    }

    public func isSourceExcluded(songID: String, provider: String, platform: String) async throws -> Bool {
        try await dataDatabase.read { [self] db in try readSourceExcluded(db, songID: songID, provider: provider, platform: platform) }
    }

    func isSourceExcludedSync(songID: String, provider: String, platform: String) throws -> Bool {
        try dataDatabase.readSync { db in try readSourceExcluded(db, songID: songID, provider: provider, platform: platform) }
    }

    private func readSourceExcluded(_ db: SQLiteConnection, songID: String, provider: String, platform: String) throws -> Bool {
        try db.queryOne("SELECT 1 FROM music_source_exclusions WHERE scope=? AND song_id=? AND provider=? AND platform=? AND source_key IS NULL",
            [.text(scope), .text(songID), .text(MusicSourceExclusion.providerID(provider, platform: platform)), .text(platform)]) { _ in true } == true
    }

    public func recordingExclusions(for song: MusicSong) async throws -> Set<String> {
        try await dataDatabase.read { [self] db in try readRecordingExclusions(db, song: song) }
    }

    func recordingExclusionsSync(for song: MusicSong) throws -> Set<String> {
        try dataDatabase.readSync { db in try readRecordingExclusions(db, song: song) }
    }

    private func readRecordingExclusions(_ db: SQLiteConnection, song: MusicSong) throws -> Set<String> {
        var keys = Set(
            try db.query("SELECT source_key FROM music_source_exclusions WHERE scope=? AND song_id=? AND source_key IS NOT NULL", [.text(scope), .text(song.songID)]) { try $0.text(0) }
        )
        if let primary = song.sources.first?.sourceKey, song.sources.allSatisfy({ keys.contains($0.sourceKey) }) { keys.remove(primary) }
        return keys
    }

    public func excludeSource(songID: String, provider: String, platform: String) async throws {
        let song = try await songs.readSong(songID)
        guard !provider.isEmpty, MusicPlatformID(rawValue: platform) != nil else { throw MusicServiceError.invalidRequest }
        try await dataDatabase.transaction { [self] db in
            try insertAndRevise(db, song: song, provider: MusicSourceExclusion.providerID(provider, platform: platform), platform: platform, sourceKey: nil)
        }
        _ = try await sourceExclusions()
        publishChange()
    }

    public func excludeRecordingSource(songID: String, sourceKey: String) async throws {
        let song = try await songs.readSong(songID)
        try await dataDatabase.transaction { [self] db in try excludeRecordingSource(db, song: song, sourceKey: sourceKey, revise: true) }
        _ = try await sourceExclusions()
        publishChange()
    }

    func excludeRecordingSourceSync(songID: String, sourceKey: String) throws {
        let song = try songs.readSongSync(songID)
        try dataDatabase.transactionSync { db in try excludeRecordingSource(db, song: song, sourceKey: sourceKey, revise: true) }
        _ = try sourceExclusionsSync()
        publishChange()
    }

    private func excludeRecordingSource(_ db: SQLiteConnection, song: MusicSong, sourceKey: String, revise: Bool = false) throws {
        guard let source = song.sources.first(where: { $0.sourceKey == sourceKey }) else { throw MusicServiceError.notFound }
        let excluded = try readRecordingExclusions(db, song: song)
        guard song.sources.contains(where: { $0.sourceKey != sourceKey && !excluded.contains($0.sourceKey) }) else { throw MusicServiceError.invalidRequest }
        if revise { try insertAndRevise(db, song: song, provider: "", platform: source.platform, sourceKey: sourceKey) }
        else { try insert(db, song: song, provider: "", platform: source.platform, sourceKey: sourceKey) }
    }

    private func insert(_ db: SQLiteConnection, song: MusicSong, provider: String, platform: String, sourceKey: String?, at: Date = Date(), providerName: String = "") throws {
        try ensurePlaybackSettingsRow(db, scope: scope)
        let exists = try db.queryOne("SELECT 1 FROM music_source_exclusions WHERE scope=? AND song_id=? AND platform=? AND source_key IS ? AND (? IS NOT NULL OR provider=?)",
            [.text(scope), .text(song.songID), .text(platform), .optional(sourceKey), .optional(sourceKey), .text(provider)]) { _ in true }
        guard exists != true else { return }
        try db.execute("INSERT INTO music_source_exclusions(scope,exclusion_id,position,song_id,provider,platform,provider_name,title,artist,excluded_at_ms,source_key) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM music_source_exclusions WHERE scope=?),?,?,?,?,?,?,?,?)",
            [.text(scope), .text(UUID().uuidString.lowercased()), .text(scope), .text(song.songID), .text(provider),
                .text(platform), .text(providerName), .text(song.title), .text(song.artistText), .epochMillis(at), .optional(sourceKey)])
    }

    public func restoreSourceExclusion(id: String) async throws {
        try await dataDatabase.transaction { [self] db in try restore(db, id: id) }
        _ = try await sourceExclusions()
        publishChange()
    }

    private func restore(_ db: SQLiteConnection, id: String) throws {
        try ensurePlaybackSettingsRow(db, scope: scope)
        try db.execute("DELETE FROM music_source_exclusions WHERE scope=? AND exclusion_id=?", [.text(scope), .text(id)])
        try db.execute("UPDATE music_playback_settings SET revision=revision+1 WHERE scope=?", [.text(scope)])
    }

    private struct TransferRow: Sendable {
        let songID, provider, platform, providerName, title, artist: String
        let sourceKey: String?
        let excludedAtMs: Int64
    }

    public func exportSourceExclusionsTransferFields() async throws -> [[String: Any]] {
        let rows = try await dataDatabase.read { [self] db in try exportFields(db) }
        return rows.map { row in
            ["songId": row.songID, "provider": row.provider, "platform": row.platform, "providerName": row.providerName,
                "title": row.title, "artist": row.artist, "sourceKey": row.sourceKey as Any? ?? NSNull(), "excludedAtMs": row.excludedAtMs]
        }
    }

    private func exportFields(_ db: SQLiteConnection) throws -> [TransferRow] {
        try db.query("SELECT song_id,provider,platform,provider_name,title,artist,source_key,excluded_at_ms FROM music_source_exclusions WHERE scope=? ORDER BY position", [.text(scope)]) {
            .init(songID: try $0.text(0), provider: try $0.text(1), platform: try $0.text(2), providerName: try $0.text(3),
                title: try $0.text(4), artist: try $0.text(5), sourceKey: try $0.optionalText(6), excludedAtMs: try $0.int64(7))
        }
    }

    public func importSourceExclusionsTransferFields(_ rows: [Any]) async throws {
        let parsed = Self.parseTransferFields(rows)
        try await dataDatabase.transaction { [self] db in try importFields(db, rows: parsed) }
        _ = try await sourceExclusions()
        publishChange()
    }

    private static func parseTransferFields(_ rows: [Any]) -> [TransferRow] {
        var parsed: [TransferRow] = []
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
            parsed.append(.init(songID: id, provider: provider, platform: platform,
                providerName: fields.string("providerName") ?? "", title: fields.string("title") ?? "", artist: fields.string("artist") ?? "",
                sourceKey: sourceKey, excludedAtMs: fields.int64("excludedAtMs") ?? 0))
        }
        return parsed
    }

    private func importFields(_ db: SQLiteConnection, rows: [TransferRow]) throws {
        try ensurePlaybackSettingsRow(db, scope: scope)
        try db.execute("DELETE FROM music_source_exclusions WHERE scope=?", [.text(scope)])
        for (position, row) in rows.enumerated() {
            try db.execute("INSERT INTO music_source_exclusions(scope,exclusion_id,position,song_id,provider,platform,provider_name,title,artist,excluded_at_ms,source_key) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                [.text(scope), .text(UUID().uuidString.lowercased()), .integer(position), .text(row.songID), .text(row.provider), .text(row.platform),
                    .text(row.providerName), .text(row.title), .text(row.artist), .integer(row.excludedAtMs), .optional(row.sourceKey)])
        }
        try db.execute("UPDATE music_playback_settings SET revision=revision+1 WHERE scope=?", [.text(scope)])
    }

    private func insertAndRevise(_ db: SQLiteConnection, song: MusicSong, provider: String, platform: String, sourceKey: String?) throws {
        let before = try db.queryOne("SELECT count(*) FROM music_source_exclusions WHERE scope=? AND song_id=? AND platform=? AND source_key IS ? AND (? IS NOT NULL OR provider=?)", [.text(scope), .text(song.songID), .text(platform), .optional(sourceKey), .optional(sourceKey), .text(provider)]) { try $0.int64(0) } ?? 0
        try insert(db, song: song, provider: provider, platform: platform, sourceKey: sourceKey)
        if before == 0 { try db.execute("UPDATE music_playback_settings SET revision=revision+1 WHERE scope=?", [.text(scope)]) }
    }
}
