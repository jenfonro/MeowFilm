import Foundation
import MeowContracts
import MeowJSON
import MeowMusicPlatform
import MeowRuntime
import MeowStorage
import Synchronization

enum MusicExclusionRevocation: Sendable {
    case source(songID: String, provider: String, platform: String)
    case recording(songID: String, sourceKey: String)
    case imported
}

public final class MusicExclusionService: Sendable {
    private struct State {
        var sourceExclusions: [MusicSourceExclusion]?
    }
    private let state = Mutex(State())
    public var cachedSourceExclusions: [MusicSourceExclusion]? { state.withLock { $0.sourceExclusions } }

    private let changeObservers = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])
    private let revocationHandler = Mutex<(@Sendable (MusicExclusionRevocation) async -> Void)?>(nil)
    private let dataDatabase: SQLiteDatabase
    private let songs: MusicSongService
    private let scope: String
    public init(dataDatabase: SQLiteDatabase, songs: MusicSongService, scope: String = "device") {
        self.dataDatabase = dataDatabase
        self.songs = songs
        self.scope = scope
    }

    func setRevocationHandler(_ handler: (@Sendable (MusicExclusionRevocation) async -> Void)?) {
        revocationHandler.withLock { $0 = handler }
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
        try db.query("SELECT exclusion_id,song_id,provider,platform,source_key,title,artist,provider_name,excluded_at_ms FROM music_source_exclusions WHERE scope=? ORDER BY position", [.text(scope)]) {
            .init(exclusionID: try $0.text(0), songID: try $0.text(1), provider: try $0.text(2), platform: try $0.text(3),
                sourceKey: try $0.optionalText(4), title: try $0.text(5), artist: try $0.text(6), providerName: try $0.text(7), createdAt: try $0.dateFromMillis(8))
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

    public func excludeSource(songID: String, provider: String, platform: String, providerName: String = "") async throws {
        let song = try await songs.readSong(songID)
        guard !provider.isEmpty, MusicPlatformID(rawValue: platform) != nil else { throw MusicServiceError.invalidRequest }
        try await dataDatabase.transaction { [self] db in
            try self.songs.persistTemporaryInTransaction(db, ids: [song.songID])
            let normalizedProvider = MusicSourceExclusion.providerID(provider, platform: platform)
            let name = normalizedProvider.hasPrefix("official:") ? "官方音源" : providerName
            try insertAndRevise(db, song: song, provider: normalizedProvider, platform: platform, sourceKey: nil, providerName: name)
            try SyncOutboxWriter.recordUpsert(db, domain: "music_settings", entityKey: "singleton")
        }
        try await dataDatabase.write { try self.songs.didCommit($0, ids: [song.songID]) }
        _ = try await sourceExclusions()
        if let handler = revocationHandler.withLock({ $0 }) {
            let normalizedProvider = MusicSourceExclusion.providerID(provider, platform: platform)
            await handler(.source(songID: song.songID, provider: normalizedProvider, platform: platform))
        }
        publishChange()
        SyncOutboxWriter.notifyReady(domain: "music_settings")
    }

    public func excludeSources(songID: String, items: [(provider: String, platform: String, providerName: String)]) async throws {
        let song = try await songs.readSong(songID)
        try await dataDatabase.transaction { [self] db in
            try self.songs.persistTemporaryInTransaction(db, ids: [song.songID])
            var changed = false
            for item in items {
                guard !item.provider.isEmpty, MusicPlatformID(rawValue: item.platform) != nil else { throw MusicServiceError.invalidRequest }
                let provider = MusicSourceExclusion.providerID(item.provider, platform: item.platform)
                let name = provider.hasPrefix("official:") ? "官方音源" : item.providerName
                let before = try db.queryOne("SELECT 1 FROM music_source_exclusions WHERE scope=? AND song_id=? AND platform=? AND source_key IS NULL AND provider=?", [.text(scope), .text(song.songID), .text(item.platform), .text(provider)]) { _ in true }
                try insert(db, song: song, provider: provider, platform: item.platform, sourceKey: nil, providerName: name)
                changed = changed || before != true
            }
            if changed { try ensurePlaybackSettingsRow(db, scope: scope); try db.execute("UPDATE music_playback_settings SET revision=revision+1 WHERE scope=?", [.text(scope)]) }
            if changed { try SyncOutboxWriter.recordUpsert(db, domain: "music_settings", entityKey: "singleton") }
        }
        try await dataDatabase.write { try self.songs.didCommit($0, ids: [song.songID]) }
        _ = try await sourceExclusions()
        if let handler = revocationHandler.withLock({ $0 }) {
            for item in items {
                let normalizedProvider = MusicSourceExclusion.providerID(item.provider, platform: item.platform)
                await handler(.source(songID: song.songID, provider: normalizedProvider, platform: item.platform))
            }
        }
        publishChange(); SyncOutboxWriter.notifyReady(domain: "music_settings")
    }

    public func restoreSongExclusions(songID: String) async throws {
        try await dataDatabase.transaction { [self] db in
            try ensurePlaybackSettingsRow(db, scope: scope)
            let count = try db.queryOne("SELECT count(*) FROM music_source_exclusions WHERE scope=? AND song_id=?", [.text(scope), .text(songID)]) { try $0.int64(0) } ?? 0
            if count > 0 {
                try db.execute("DELETE FROM music_source_exclusions WHERE scope=? AND song_id=?", [.text(scope), .text(songID)])
                try db.execute("UPDATE music_playback_settings SET revision=revision+1 WHERE scope=?", [.text(scope)])
                try SyncOutboxWriter.recordUpsert(db, domain: "music_settings", entityKey: "singleton")
            }
        }
        _ = try await sourceExclusions(); publishChange(); SyncOutboxWriter.notifyReady(domain: "music_settings")
    }

    public func excludeRecordingSource(songID: String, sourceKey: String) async throws {
        let song = try await songs.readSong(songID)
        try await dataDatabase.transaction { [self] db in
            try self.songs.persistTemporaryInTransaction(db, ids: [song.songID])
            try excludeRecordingSource(db, song: song, sourceKey: sourceKey, revise: true)
            try SyncOutboxWriter.recordUpsert(db, domain: "music_settings", entityKey: "singleton")
        }
        try await dataDatabase.write { try self.songs.didCommit($0, ids: [song.songID]) }
        _ = try await sourceExclusions()
        if let handler = revocationHandler.withLock({ $0 }) {
            await handler(.recording(songID: song.songID, sourceKey: sourceKey))
        }
        publishChange()
        SyncOutboxWriter.notifyReady(domain: "music_settings")
    }

    func excludeRecordingSourceSync(songID: String, sourceKey: String) throws {
        let song = try songs.readSongSync(songID)
        try dataDatabase.transactionSync { db in
            try self.songs.persistTemporaryInTransaction(db, ids: [song.songID])
            try excludeRecordingSource(db, song: song, sourceKey: sourceKey, revise: true)
            try SyncOutboxWriter.recordUpsert(db, domain: "music_settings", entityKey: "singleton")
        }
        try dataDatabase.writeSync { try self.songs.didCommit($0, ids: [song.songID]) }
        _ = try sourceExclusionsSync()
        if let handler = revocationHandler.withLock({ $0 }) {
            Task { await handler(.recording(songID: song.songID, sourceKey: sourceKey)) }
        }
        publishChange()
        SyncOutboxWriter.notifyReady(domain: "music_settings")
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
        try await dataDatabase.transaction { [self] db in
            try restore(db, id: id)
            try SyncOutboxWriter.recordUpsert(db, domain: "music_settings", entityKey: "singleton")
        }
        _ = try await sourceExclusions()
        publishChange()
        SyncOutboxWriter.notifyReady(domain: "music_settings")
    }

    private func restore(_ db: SQLiteConnection, id: String) throws {
        try ensurePlaybackSettingsRow(db, scope: scope)
        try db.execute("DELETE FROM music_source_exclusions WHERE scope=? AND exclusion_id=?", [.text(scope), .text(id)])
        try db.execute("UPDATE music_playback_settings SET revision=revision+1 WHERE scope=?", [.text(scope)])
    }

    private struct TransferRow: Sendable, Equatable {
        let songID, provider, platform, providerName, title, artist: String
        let sourceKey: String?
        let excludedAtMs: Int64
        let position: Int
        let id: String?
    }

    public func exportSourceExclusionsTransferFields() async throws -> [[String: Any]] {
        let rows = try await dataDatabase.read { [self] db in try exportFields(db) }
        return rows.map { row in
            ["songId": row.songID, "provider": row.provider, "platform": row.platform, "providerName": row.providerName,
                "title": row.title, "artist": row.artist, "sourceKey": row.sourceKey as Any? ?? NSNull(), "excludedAtMs": row.excludedAtMs]
        }
    }

    private func exportFields(_ db: SQLiteConnection) throws -> [TransferRow] {
        try db.query("SELECT exclusion_id,position,song_id,provider,platform,provider_name,title,artist,source_key,excluded_at_ms FROM music_source_exclusions WHERE scope=? ORDER BY position", [.text(scope)]) {
            .init(songID: try $0.text(2), provider: try $0.text(3), platform: try $0.text(4), providerName: try $0.text(5),
                title: try $0.text(6), artist: try $0.text(7), sourceKey: try $0.optionalText(8), excludedAtMs: try $0.int64(9),
                position: Int(try $0.int64(1)), id: try $0.text(0))
        }
    }

    public func importSourceExclusionsTransferFields(_ rows: [Any]) async throws -> SettingsTransferGroupResult {
        let parsed = Self.parseTransferFields(rows)
        let inputWasEmpty = rows.isEmpty
        let result = try await dataDatabase.transaction { [self] db in
            let old = try exportFields(db)
            let oldMap = Dictionary(old.map { (Self.transferKey($0), $0) }, uniquingKeysWith: { first, _ in first })
            let normalized = parsed.items.map { row in
                if let existing = oldMap[Self.transferKey(row)] {
                    return TransferRow(songID: row.songID, provider: row.provider, platform: row.platform,
                        providerName: row.providerName, title: row.title, artist: row.artist,
                        sourceKey: row.sourceKey, excludedAtMs: row.excludedAtMs, position: row.position, id: existing.id)
                }
                return TransferRow(songID: row.songID, provider: row.provider, platform: row.platform,
                    providerName: row.providerName, title: row.title, artist: row.artist,
                    sourceKey: row.sourceKey, excludedAtMs: row.excludedAtMs, position: row.position,
                    id: UUID().uuidString.lowercased())
            }
            let plan = SettingsTransferListPlanner.plan(inputWasEmpty: inputWasEmpty, validItems: parsed.items,
                unadoptedCount: parsed.invalid, transferableExisting: oldMap, keyOf: Self.transferKey,
                contentEquals: Self.sameTransferValue)
            let desired: [TransferRow]
            switch plan.mode {
            case .clearTransferable: desired = []
            case .rejectAllInvalid: desired = old
            case .replaceTransferable: desired = normalized
            case .upsertPreserveExisting:
                let incoming = Dictionary(normalized.map { (Self.transferKey($0), $0) }, uniquingKeysWith: { first, _ in first })
                let existingKeys = Set(old.map(Self.transferKey))
                let retained = old.map { existing -> TransferRow in
                    guard let replacement = incoming[Self.transferKey(existing)], oldMap[Self.transferKey(existing)]?.id == existing.id else { return existing }
                    return .init(songID: replacement.songID, provider: replacement.provider, platform: replacement.platform,
                        providerName: replacement.providerName, title: replacement.title, artist: replacement.artist,
                        sourceKey: replacement.sourceKey, excludedAtMs: replacement.excludedAtMs,
                        position: existing.position, id: existing.id)
                }
                let nextPosition = (old.map(\.position).max() ?? -1) + 1
                let appended = normalized.filter { !existingKeys.contains(Self.transferKey($0)) }.enumerated().map { offset, row in
                    TransferRow(songID: row.songID, provider: row.provider, platform: row.platform,
                        providerName: row.providerName, title: row.title, artist: row.artist,
                        sourceKey: row.sourceKey, excludedAtMs: row.excludedAtMs,
                        position: nextPosition + offset, id: row.id)
                }
                desired = retained + appended
            }
            let retainedIDs = plan.mode == .replaceTransferable
                ? Set(normalized.compactMap { oldMap[Self.transferKey($0)]?.id }) : Set<String>()
            let removedRows = switch plan.mode {
            case .clearTransferable: old.count
            case .replaceTransferable: old.filter { !retainedIDs.contains($0.id ?? "") }.count
            default: 0
            }
            let survivingOld = old.filter { plan.mode != .replaceTransferable || retainedIDs.contains($0.id ?? "") }
            let changed: Bool
            if plan.mode == .replaceTransferable {
                changed = removedRows > 0 || desired.count != survivingOld.count || !zip(desired, survivingOld).allSatisfy {
                    $0.0.id == $0.1.id && Self.sameTransferValue($0.0, $0.1)
                }
            } else {
                changed = desired.count != old.count || !zip(desired, old).allSatisfy {
                    $0.0.id == $0.1.id && Self.sameTransferValue($0.0, $0.1) && $0.0.position == $0.1.position
                }
            }
            let pureReorder = plan.mode == .replaceTransferable && changed && plan.added.isEmpty && plan.updated.isEmpty && removedRows == 0
            let oldSequence = Dictionary(survivingOld.enumerated().map { ($0.element.id ?? "", $0.offset) }, uniquingKeysWith: { first, _ in first })
            let movedUnchanged = pureReorder ? desired.enumerated().filter { oldSequence[$0.element.id ?? ""] != $0.offset }.count : 0
            if changed {
                try ensurePlaybackSettingsRow(db, scope: scope)
                let currentByID = Dictionary(old.compactMap { row in row.id.map { ($0, row) } }, uniquingKeysWith: { first, _ in first })
                let desiredIDs = Set(desired.compactMap(\.id))
                for row in old where !desiredIDs.contains(row.id ?? "") {
                    try db.execute("DELETE FROM music_source_exclusions WHERE scope=? AND exclusion_id=?", [.text(scope), .text(row.id!)])
                }
                for (ordinal, row) in desired.enumerated() {
                    let targetPosition = plan.mode == .replaceTransferable ? ordinal : row.position
                    if let id = row.id, let existing = currentByID[id] {
                        if Self.sameTransferValue(existing, row) && existing.position == targetPosition { continue }
                        try db.execute("UPDATE music_source_exclusions SET position=?,song_id=?,provider=?,platform=?,provider_name=?,title=?,artist=?,excluded_at_ms=?,source_key=? WHERE scope=? AND exclusion_id=?",
                            [.integer(Int64(targetPosition)), .text(row.songID), .text(row.provider), .text(row.platform), .text(row.providerName), .text(row.title), .text(row.artist), .integer(row.excludedAtMs), .optional(row.sourceKey), .text(scope), .text(id)])
                    } else {
                        try db.execute("INSERT INTO music_source_exclusions(scope,exclusion_id,position,song_id,provider,platform,provider_name,title,artist,excluded_at_ms,source_key) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                            [.text(scope), .text(row.id ?? UUID().uuidString.lowercased()), .integer(Int64(targetPosition)), .text(row.songID), .text(row.provider), .text(row.platform), .text(row.providerName), .text(row.title), .text(row.artist), .integer(row.excludedAtMs), .optional(row.sourceKey)])
                    }
                }
                try db.execute("UPDATE music_playback_settings SET revision=revision+1 WHERE scope=?", [.text(scope)])
            }
            let receipt = SettingsTransferGroupResult(domain: "music", group: "sourceExclusions",
                applied: plan.added.count + plan.updated.count + movedUnchanged, removed: removedRows,
                unchanged: plan.unchanged.count - movedUnchanged, unadopted: parsed.invalid,
                explicitlyCleared: plan.explicitlyCleared, touched: changed)
            return (receipt, changed)
        }
        if result.1 {
            _ = try await sourceExclusions()
            if let handler = revocationHandler.withLock({ $0 }) {
                await handler(.imported)
            }
            publishChange()
        }
        return result.0
    }

    private static func transferKey(_ row: TransferRow) -> String {
        row.sourceKey.map { MusicWireCodec.canonicalStrings(["recording", row.songID, row.platform, $0]) }
            ?? MusicWireCodec.canonicalStrings(["provider", row.songID, row.platform, row.provider])
    }

    private static func sameTransferValue(_ lhs: TransferRow, _ rhs: TransferRow) -> Bool {
        lhs.songID == rhs.songID && lhs.provider == rhs.provider && lhs.platform == rhs.platform &&
            lhs.providerName == rhs.providerName && lhs.title == rhs.title && lhs.artist == rhs.artist &&
            lhs.sourceKey == rhs.sourceKey && lhs.excludedAtMs == rhs.excludedAtMs
    }

    private static func parseTransferFields(_ rows: [Any]) -> (items: [TransferRow], invalid: Int) {
        var parsed: [TransferRow] = []
        var seen = Set<String>()
        var invalid = 0
        for raw in rows {
            guard let fields = raw as? JSONObject.Fields, let rawID = fields.string("songId"),
                  let platform = fields.string("platform"), MusicPlatformID(rawValue: platform) != nil else { invalid += 1; continue }
            let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { invalid += 1; continue }
            let rawProvider = (fields.string("provider") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let provider = rawProvider.isEmpty ? "" : MusicSourceExclusion.providerID(rawProvider, platform: platform)
            let sourceKey: String?
            if fields["sourceKey"] == nil || fields["sourceKey"] is NSNull {
                guard !provider.isEmpty else { invalid += 1; continue }
                sourceKey = nil
            } else {
                guard let key = fields.string("sourceKey")?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { invalid += 1; continue }
                sourceKey = key
            }
            let key = sourceKey.map { MusicWireCodec.canonicalStrings(["recording", id, platform, $0]) }
                ?? MusicWireCodec.canonicalStrings(["provider", id, platform, provider])
            guard seen.insert(key).inserted else { invalid += 1; continue }
            parsed.append(.init(songID: id, provider: provider, platform: platform,
                providerName: fields.string("providerName") ?? "", title: fields.string("title") ?? "", artist: fields.string("artist") ?? "",
                sourceKey: sourceKey, excludedAtMs: fields.int64("excludedAtMs") ?? 0, position: parsed.count, id: nil))
        }
        return (parsed, invalid)
    }

    private func insertAndRevise(_ db: SQLiteConnection, song: MusicSong, provider: String, platform: String, sourceKey: Optional<String>, providerName: String = "") throws {
        let before = try db.queryOne("SELECT count(*) FROM music_source_exclusions WHERE scope=? AND song_id=? AND platform=? AND source_key IS ? AND (? IS NOT NULL OR provider=?)", [.text(scope), .text(song.songID), .text(platform), .optional(sourceKey), .optional(sourceKey), .text(provider)]) { try $0.int64(0) } ?? 0
        try insert(db, song: song, provider: provider, platform: platform, sourceKey: sourceKey, providerName: providerName)
        if before == 0 { try db.execute("UPDATE music_playback_settings SET revision=revision+1 WHERE scope=?", [.text(scope)]) }
    }
}
