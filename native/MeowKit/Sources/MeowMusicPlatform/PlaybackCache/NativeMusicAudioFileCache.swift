import Foundation
import MeowDebug
import MeowContracts
import MeowStorage

/// SQLite owns the index; only active transfers and read leases live in memory.
public actor NativeMusicAudioFileCache {
    private enum ScanStop: Error { case done }
    public struct CachedAudioMetadata: Sendable, Equatable {
        public let identity: MusicAudioFileCacheIdentity
        public let quality: String
        public let delivery: MusicAudioDelivery
        public init(identity: MusicAudioFileCacheIdentity, quality: String, delivery: MusicAudioDelivery) {
            self.identity = identity
            self.quality = quality
            self.delivery = delivery
        }
    }

    private let rootURL: URL
    private let database: SQLiteDatabase
    private var presentationCache: MusicNativePresentationCache?
    public nonisolated var isDatabaseAvailable: Bool { database.isAvailable }
    private let transport = URLSessionNativeMusicAudioCacheTransport()
    private let inspector: NativeMusicAudioCacheInspector
    private var directory: NativeMusicAudioCacheDirectory?
    private var isOpening = false
    private var openWaiters: [CheckedContinuation<NativeMusicAudioCacheDirectory, Error>] = []
    private var pending: [UUID: Pending] = [:]
    private var detached: [UUID: Pending] = [:]
    private var activeReadLeases: [String: Int] = [:]
    private var pendingDeletes: [String: Int64] = [:]
    private var closed = false
    private static let capacity = NativeMusicAudioCacheHTTPPolicy.maximumBytes
    private static let lifetime: TimeInterval = 30 * 86_400
    private struct Pending {
        let key: String
        let identity: MusicAudioFileCacheIdentity
        let authorization: MusicQueueAuthorization
        let sink: NativeMusicAudioCacheSink
        let url: URL
        let headers: [String: String]
        let delivery: MusicAudioDelivery?
        let expiresAt: Date?
        var task: Task<String?, Never>?
        var reserved: Int64 = 0
    }
    public init(database: SQLiteDatabase, rootURL: URL, validator: any AudioFileValidating) {
        self.database = database; self.rootURL = rootURL; inspector = .init(validator: validator)
    }
    public func latestMetadata(songID: String, scopes: [String], accepts: @escaping @Sendable (MusicAudioFileCacheIdentity) -> Bool) async throws -> CachedAudioMetadata? {
        guard !closed else { throw MusicServiceError.closed }
        guard database.isAvailable else { return nil }
        let fm = FileManager.default
        for entry in try await rows(" WHERE song_id=? AND expires_at_ms>? ORDER BY last_played_at_ms DESC,cache_key DESC", [.text(songID), .epochMillis(Date())])
            where scopes.contains(entry.identity.scope) && accepts(entry.identity) && !entry.quality.isEmpty &&
                entry.fileSize > 0 && entry.fileSize <= Self.capacity && NativeMusicAudioCacheDirectory.isMediaFilename(entry.file) {
            let path = rootURL.appendingPathComponent(entry.file, isDirectory: false).path
            let attrs: [FileAttributeKey: Any]
            do { attrs = try fm.attributesOfItem(atPath: path) }
            catch { continue }
            guard (attrs[.type] as? FileAttributeType) == .typeRegular,
                  (attrs[.size] as? NSNumber)?.int64Value == entry.fileSize else {
                continue
            }
            return CachedAudioMetadata(identity: entry.identity, quality: entry.quality,
                delivery: MusicAudioDelivery(quality: entry.quality, evidence: .decodedFile,
                    bitrate: entry.inspection.bitrate, sampleRate: entry.inspection.sampleRate, duration: entry.inspection.duration))
        }
        return nil
    }
    private func rows(_ clause: String = "", _ values: [SQLiteValue] = []) async throws -> [MusicAudioFileIndexRow] {
        try await database.read { try $0.query(MusicAudioFileIndexRow.selectSQL + clause, values) { try MusicAudioFileIndexRow($0) } }
    }
    private func issueReadLease(_ file: String) -> MusicAudioFileReadLease {
        activeReadLeases[file, default: 0] += 1
        return MusicAudioFileReadLease { [weak self] in Task { await self?.releaseReadLease(file) } }
    }
    private func releaseReadLease(_ file: String) {
        guard let count = activeReadLeases[file] else { return }
        if count > 1 { activeReadLeases[file] = count - 1; return }
        activeReadLeases.removeValue(forKey: file)
        if pendingDeletes[file] != nil {
            do { try directory?.remove(file); pendingDeletes.removeValue(forKey: file) }
            catch { DebugRuntime.logError(.storage, sub: "music.audioCache", event: "deferredDelete.failed", error: error) }
        }
    }
    public func bindPresentationCache(_ cache: MusicNativePresentationCache) {
        presentationCache = cache
    }

    private func removeRows(_ rows: [MusicAudioFileIndexRow], directory: NativeMusicAudioCacheDirectory,
                            clearAll: Bool = false) async throws {
        guard !rows.isEmpty || clearAll else { return }
        guard let presentationCache else { throw MusicServiceError.storageFailed }
        let files: [(String, Int64)] = try await presentationCache.removeAudio(clearAll: clearAll) { db in
            if clearAll {
                let files = try db.query("SELECT file,file_size FROM ios_music_audio_files") {
                    (try $0.text(0), try $0.int64(1))
                }
                try db.execute("DELETE FROM ios_music_audio_files")
                return (files, [])
            }
            var songs = Set<String>()
            var files: [(String, Int64)] = []
            for row in rows {
                if try db.execute("DELETE FROM ios_music_audio_files WHERE cache_key=? AND file=?",
                                  [.text(row.key), .text(row.file)]) > 0 {
                    songs.insert(row.identity.songID)
                    files.append((row.file, row.fileSize))
                }
            }
            let removed = try songs.filter { songID in
                try db.queryOne("SELECT 1 FROM ios_music_audio_files WHERE song_id=? LIMIT 1",
                                [.text(songID)], map: { try $0.integer(0) }) == nil
            }
            return (files, removed)
        }
        for (file, size) in files {
            if activeReadLeases[file, default: 0] > 0 { pendingDeletes[file] = size }
            else { try directory.remove(file) }
        }
    }
    private func open() async throws -> NativeMusicAudioCacheDirectory {
        guard !closed else { throw MusicServiceError.closed }
        if let directory { return directory }
        if isOpening {
            return try await withCheckedThrowingContinuation { openWaiters.append($0) }
        }
        isOpening = true
        do {
            let value = try NativeMusicAudioCacheDirectory(url: rootURL)
            try await prune(value)
            guard !closed else { throw MusicServiceError.closed }
            let files = try await database.read { try $0.query("SELECT file FROM ios_music_audio_files") { try $0.text(0) } }
            let activeTemps = Set(pending.values.map(\.sink.name)).union(detached.values.map(\.sink.name))
            try value.recover(keeping: Set(files), activeTemporaries: activeTemps, strict: true)
            guard !closed else { throw MusicServiceError.closed }
            directory = value
            isOpening = false
            let waiters = openWaiters; openWaiters.removeAll()
            for waiter in waiters { waiter.resume(returning: value) }
            return value
        } catch {
            isOpening = false
            let waiters = openWaiters; openWaiters.removeAll()
            for waiter in waiters { waiter.resume(throwing: error) }
            throw error
        }
    }
    private func prune(_ directory: NativeMusicAudioCacheDirectory) async throws {
        try await removeRows(try await rows(" WHERE expires_at_ms<=?", [.epochMillis(Date())]), directory: directory)
    }
    private func indexedBytes() async throws -> Int64 {
        try await database.read { try $0.queryOne("SELECT coalesce(sum(file_size),0) FROM ios_music_audio_files") { try $0.int64(0) }! }
    }
    private func makeRoom(_ bytes: Int64, excluding key: String, directory: NativeMusicAudioCacheDirectory) async throws {
        let baseTotal = try await indexedBytes() + pendingDeletes.values.reduce(0, +) + bytes
        let pendingKeys = Set(pending.values.map(\.key))
        let leasedFiles = Set(activeReadLeases.compactMap { $0.value > 0 ? $0.key : nil })
        let capacity = Self.capacity
        let (victims, remainingTotal) = try await database.read { db -> ([MusicAudioFileIndexRow], Int64) in
            var total = baseTotal
            var collected: [MusicAudioFileIndexRow] = []
            do {
                try db.scan(MusicAudioFileIndexRow.selectSQL + " ORDER BY last_played_at_ms,cache_key") { cursor in
                    let victim = try MusicAudioFileIndexRow(cursor)
                    guard total > capacity else { throw ScanStop.done }
                    if victim.key == key || pendingKeys.contains(victim.key) || leasedFiles.contains(victim.file) { return }
                    collected.append(victim); total -= victim.fileSize
                }
            } catch ScanStop.done { }
            return (collected, total)
        }
        if !victims.isEmpty { try await removeRows(victims, directory: directory) }
        guard remainingTotal <= Self.capacity else { throw NativeMusicAudioCacheFailure.miss }
    }
    public func lookup(scope: String, songID: String, authorization: MusicQueueAuthorization,
                       accepts: @escaping @Sendable (MusicAudioFileCacheIdentity, String?) -> Bool) async throws -> MusicAudioFileCacheEntry? {
        try authorization.check()
        guard database.isAvailable else { return nil }
        let directory = try await open(); try await prune(directory)
        for entry in try await rows(" WHERE scope=? AND song_id=? ORDER BY last_played_at_ms DESC,cache_key DESC", [.text(scope), .text(songID)]) where accepts(entry.identity, entry.quality) {
            guard directory.matches(entry.file, expectedSize: entry.fileSize) else { try await removeRows([entry], directory: directory); continue }
            try authorization.check()
            return .init(identity: entry.identity, fileURL: directory.url.appendingPathComponent(entry.file),
                duration: entry.inspection.duration, measuredQuality: entry.quality, expiresAt: entry.expiresAt,
                readLease: issueReadLease(entry.file), cacheKey: entry.key, fileSize: entry.fileSize,
                lastPlayedAt: entry.lastPlayedAt, container: entry.inspection.container, codec: entry.inspection.codec,
                decodedFrames: entry.inspection.decodedFrames, sampleRate: entry.inspection.sampleRate,
                channels: entry.inspection.channels, bitrate: entry.inspection.bitrate,
                bitDepth: entry.inspection.bitDepth, lossless: entry.inspection.lossless)
        }
        return nil
    }

    /// Re-attaches a fresh playback reader to an in-flight capture for the same
    /// identity so a repeat play reads from the active sink instead of searching
    /// or downloading again.
    public func pendingPlayback(scope: String, songID: String, authorization: MusicQueueAuthorization,
                                accepts: @escaping @Sendable (MusicAudioFileCacheIdentity, String?) -> Bool) async throws -> NativeMusicAudioPendingPlayback? {
        try authorization.check()
        let candidates = pending.values.filter {
            $0.identity.scope == scope && $0.identity.songID == songID && accepts($0.identity, $0.delivery?.quality)
        }
        for value in candidates {
            if let reader = value.sink.rebindPlayback(authorization) {
                return NativeMusicAudioPendingPlayback(identity: value.identity, url: value.url, headers: value.headers,
                    delivery: value.delivery, expiresAt: value.expiresAt, reader: reader,
                    playbackAuthorization: authorization)
            }
            // Sealing/publishing: wait for the published file so the caller can read it.
            if value.sink.isPublishing, let task = value.task { _ = await task.value }
        }
        return nil
    }
    public func preparePlayback(_ request: MusicAudioFilePlaybackRequest) async throws -> NativeMusicAudioCacheSink {
        try request.authorization.check(); try request.playbackAuthorization.check(); try request.audio.playbackAuthorization?.check()
        let directory = try await open(); try await prune(directory)
        let id = UUID(), authorization = MusicQueueAuthorization(parent: request.authorization)
        let sink = try NativeMusicAudioCacheSink(id: id, directory: directory, access: authorization,
            playbackAuthorization: request.playbackAuthorization,
            released: { [weak self] in Task { await self?.finished(id) } }) { [weak self] bytes in
                guard let self else { throw MusicServiceError.closed }; try await self.reserve(id, bytes: bytes)
            }
        pending[id] = Pending(key: Self.key(request.identity), identity: request.identity, authorization: authorization,
            sink: sink, url: request.audio.url, headers: request.audio.headers,
            delivery: request.audio.delivery, expiresAt: request.audio.expiresAt)
        let transport = transport, inspector = inspector
        let persist = request.audio.fileCachePolicy
        let task = Task<String?, Never> {
            let revocation = Task { for await _ in authorization.revocations() { sink.cancel(); break } }
            sink.observePlayback(request.playbackAuthorization)
            let file: NativeMusicAudioCacheFile
            do {
                try sink.checkReceivingAuthorization()
                try await transport.transfer(.init(url: request.audio.url, headers: request.audio.headers), into: sink)
                file = try await Task.detached(priority: .utility) { try sink.seal() }.value
            } catch {
                DebugRuntime.logError(.storage, sub: "music.audioCache", event: "capture.failed", error: error)
                sink.cancel()
                revocation.cancel(); await revocation.value
                if let observing = sink.stopObservingPlayback() { await observing.value }
                self.finished(id); return nil
            }
            let version: String?
            do {
                if persist {
                    let inspection = try await inspector.inspect(file)
                    try authorization.check()
                    if let confirmed = try await sink.firstPlayback() {
                        let requestedQuality = request.audio.delivery.flatMap { $0.quality.isEmpty ? nil : $0.quality } ?? request.identity.requestedQuality
                        version = try await self.publish(id, confirmedAt: confirmed, inspection: inspection,
                            quality: requestedQuality)
                    } else { version = nil }
                } else { version = nil }
                sink.complete(published: version != nil)
            } catch {
                DebugRuntime.logError(.storage, sub: "music.audioCache", event: "capture.failed", error: error)
                sink.complete(published: false); version = nil
            }
            revocation.cancel(); await revocation.value
            if let observing = sink.stopObservingPlayback() { await observing.value }
            self.finished(id); return version
        }
        pending[id]?.task = task; sink.attach(task); return sink
    }
    private func reserve(_ id: UUID, bytes: Int64) async throws {
        if detached[id] != nil { return }
        guard let value = pending[id], value.reserved == 0, bytes > 0, bytes <= Self.capacity else { throw NativeMusicAudioCacheFailure.miss }
        try value.authorization.check()
        let directory = try await open(); try await prune(directory)
        try await makeRoom(bytes + pending.values.reduce(0) { $0 + $1.reserved }, excluding: value.key, directory: directory)
        if detached[id] != nil { return }
        guard let current = pending[id] else { throw NativeMusicAudioCacheFailure.miss }
        try current.authorization.check()
        pending[id]?.reserved = bytes
    }
    private func publish(_ id: UUID, confirmedAt: Date, inspection: NativeMusicAudioCacheInspection, quality requested: String) async throws -> String? {
        guard let value = pending[id] else { return nil }
        try value.authorization.check()
        let expires = confirmedAt.addingTimeInterval(Self.lifetime)
        guard confirmedAt <= Date(), expires > Date() else { throw NativeMusicAudioCacheFailure.miss }
        let directory = try await open(), quality = try inspection.quality(for: requested)
        let name = UUID().uuidString.lowercased() + "." + inspection.container
        let replaced = try await rows(" WHERE cache_key=?", [.text(value.key)])
        guard pending[id] != nil else { return nil }
        try value.authorization.check()
        let size = try value.sink.publish(as: name)
        let entry = MusicAudioFileIndexRow(key: value.key, identity: value.identity, file: name, fileSize: size,
            inspection: inspection, quality: quality, lastPlayedAt: confirmedAt, expiresAt: expires)
        let entryCells = entry.cells
        let authorization = value.authorization
        do {
            let replacedBytes = replaced.filter { activeReadLeases[$0.file, default: 0] == 0 }.reduce(0) { $0 + $1.fileSize }
            let reserved = pending.filter { $0.key != id }.values.reduce(0) { $0 + $1.reserved }
            try await makeRoom(size - replacedBytes + reserved, excluding: value.key, directory: directory)
            try await database.transaction { db in
                _ = try authorization.perform {
                    try db.upsert("ios_music_audio_files", columns: MusicAudioFileIndexRow.columns, values: entryCells, key: ["cache_key"])
                }
            }
        } catch { try directory.remove(name); throw error }
        for old in replaced {
            if activeReadLeases[old.file, default: 0] > 0 { pendingDeletes[old.file] = old.fileSize }
            else { try directory.remove(old.file) }
        }
        pending[id]?.reserved = 0; return name
    }
    public func touch(_ identity: MusicAudioFileCacheIdentity, version: String, confirmedAt: Date,
                      authorization: MusicQueueAuthorization) async throws {
        guard database.isAvailable else { return }
        let key = Self.key(identity)
        let expiresAt = confirmedAt.addingTimeInterval(Self.lifetime)
        try await database.transaction { db in
            try authorization.perform {
                try db.execute("UPDATE ios_music_audio_files SET last_played_at_ms=max(last_played_at_ms,?),expires_at_ms=max(expires_at_ms,?) WHERE cache_key=? AND file=?",
                    [.epochMillis(confirmedAt), .epochMillis(expiresAt), .text(key), .text(version)])
            }
        }
    }
    public func remove(_ identity: MusicAudioFileCacheIdentity, version: String) async throws {
        guard database.isAvailable else { return }
        let directory = try await open()
        try await removeRows(try await rows(" WHERE cache_key=? AND file=?", [.text(Self.key(identity)), .text(version)]), directory: directory)
    }
    private func finished(_ id: UUID) {
        if let value = pending[id] {
            if value.sink.finishCapture() == false { pending.removeValue(forKey: id) }
        } else if let value = detached[id] {
            if value.sink.finishCapture() == false { detached.removeValue(forKey: id) }
        }
    }
    public func cancelPending() async {
        let active = Array(pending.values) + Array(detached.values)
        for value in active { value.authorization.revoke(); value.sink.cancel(); value.task?.cancel() }
        for value in active { _ = await value.task?.value }
        pending.removeAll()
        detached.removeAll()
    }
    public func clear() async throws {
        for (id, value) in pending {
            detached[id] = value
        }
        pending.removeAll()
        guard database.isAvailable else { return }
        let directory = try await open()
        try await removeRows([], directory: directory, clearAll: true)
        let activeTemps = Set(pending.values.map(\.sink.name)).union(detached.values.map(\.sink.name))
        try directory.recover(keeping: Set(activeReadLeases.keys).union(pendingDeletes.keys), activeTemporaries: activeTemps, strict: true)
    }
    public func clearOfficial() async throws {
        try await clearOfficial(platform: nil)
    }

    /// Clears only official captures for the requested account platform. A nil
    /// platform retains the historical behaviour and clears all official captures.
    public func clearOfficial(platform: MusicAccountPlatform?) async throws {
        for (id, value) in pending where value.identity.isOfficial {
            if let platform, !value.identity.provider.hasPrefix("official:\(platform.rawValue):") { continue }
            detached[id] = value
            pending.removeValue(forKey: id)
        }
        guard database.isAvailable else { return }
        let directory = try await open()
        let clause: String
        let values: [SQLiteValue]
        if let platform {
            clause = " WHERE provider LIKE ?"; values = [.text("official:\(platform.rawValue):%")]
        } else {
            clause = " WHERE provider LIKE 'official:%'"; values = []
        }
        try await removeRows(try await rows(clause, values), directory: directory)
    }
    public func stats() throws -> MusicAudioFileCacheStats {
        guard database.isAvailable else {
            return .init(entryCount: 0, totalDiskBytes: 0, reservedBytes: pending.values.reduce(0) { $0 + $1.reserved },
                pendingDeleteCount: pendingDeletes.count, pendingDeleteBytes: pendingDeletes.values.reduce(0, +),
                activeReadLeases: activeReadLeases.values.reduce(0, +), pendingCaptures: pending.count, capacityBytes: Self.capacity, closed: closed)
        }
        let count = try database.readSync { try $0.queryOne("SELECT count(*) FROM ios_music_audio_files") { try $0.integer(0) }! }
        let diskBytes: Int64
        if FileManager.default.fileExists(atPath: rootURL.path) {
            diskBytes = try FileManager.default.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]).reduce(0) {
                let info = try $1.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                return $0 + (info.isRegularFile == true ? Int64(info.fileSize ?? 0) : 0)
            }
        } else { diskBytes = 0 }
        return .init(entryCount: count, totalDiskBytes: diskBytes, reservedBytes: pending.values.reduce(0) { $0 + $1.reserved },
            pendingDeleteCount: pendingDeletes.count, pendingDeleteBytes: pendingDeletes.values.reduce(0, +),
            activeReadLeases: activeReadLeases.values.reduce(0, +), pendingCaptures: pending.count, capacityBytes: Self.capacity, closed: closed)
    }
    public func debugCacheStats() throws -> DebugJSONValue {
        let s = try stats()
        if !database.isAvailable {
            return .object(["available": .bool(false), "entryCount": .int(s.entryCount), "totalDiskBytes": .integer(s.totalDiskBytes), "reservedBytes": .integer(s.reservedBytes),
                "pendingDeleteCount": .int(s.pendingDeleteCount), "pendingDeleteBytes": .integer(s.pendingDeleteBytes),
                "activeReadLeases": .int(s.activeReadLeases), "pendingCount": .int(s.pendingCaptures),
                "capacityBytes": .integer(s.capacityBytes), "closed": .bool(closed), "rootPath": .string(rootURL.path)])
        }
        return .object(["entryCount": .int(s.entryCount), "totalDiskBytes": .integer(s.totalDiskBytes), "reservedBytes": .integer(s.reservedBytes),
            "pendingDeleteCount": .int(s.pendingDeleteCount), "pendingDeleteBytes": .integer(s.pendingDeleteBytes),
            "activeReadLeases": .int(s.activeReadLeases), "pendingCount": .int(s.pendingCaptures),
            "capacityBytes": .integer(s.capacityBytes), "closed": .bool(closed), "rootPath": .string(rootURL.path)])
    }
    public func close() async throws {
        await cancelPending()
        if let directory {
            for file in Array(pendingDeletes.keys) where activeReadLeases[file, default: 0] == 0 { try directory.remove(file); pendingDeletes.removeValue(forKey: file) }
        }
        closed = true
    }
    private static func key(_ identity: MusicAudioFileCacheIdentity) -> String {
        musicSHA256Hex([identity.scope, identity.songID, identity.provider, identity.platform, identity.sourceKey, identity.requestedQuality]
            .map { "\($0.utf8.count):\($0)" }.joined())
    }
}

private struct MusicAudioFileIndexRow {
    let key: String
    let identity: MusicAudioFileCacheIdentity
    let file: String
    let fileSize: Int64
    let inspection: NativeMusicAudioCacheInspection
    let quality: String
    var lastPlayedAt: Date
    var expiresAt: Date
    static let columns = ["cache_key", "file", "quality", "last_played_at_ms", "expires_at_ms",
        "scope", "song_id", "source_key", "platform", "native_id", "requested_quality", "provider",
        "file_size", "container", "codec", "duration", "decoded_frames", "sample_rate", "channels", "bitrate",
        "bit_depth", "lossless"]
    static let selectSQL = "SELECT " + columns.joined(separator: ",") + " FROM ios_music_audio_files"
    var cells: [SQLiteValue] {
        [.text(key), .text(file), .text(quality), .epochMillis(lastPlayedAt), .epochMillis(expiresAt),
         .text(identity.scope), .text(identity.songID), .text(identity.sourceKey), .text(identity.platform),
         .text(identity.nativeID), .text(identity.requestedQuality), .text(identity.provider),
         .integer(fileSize), .text(inspection.container), .text(inspection.codec), .real(inspection.duration),
         .integer(inspection.decodedFrames), .real(inspection.sampleRate), .integer(inspection.channels),
         .real(inspection.bitrate), .optional(inspection.bitDepth), .bool(inspection.lossless)]
    }
    init(key: String, identity: MusicAudioFileCacheIdentity, file: String, fileSize: Int64,
         inspection: NativeMusicAudioCacheInspection, quality: String, lastPlayedAt: Date, expiresAt: Date) {
        self.key = key; self.identity = identity; self.file = file; self.fileSize = fileSize; self.inspection = inspection
        self.quality = quality; self.lastPlayedAt = lastPlayedAt; self.expiresAt = expiresAt
    }
    init(_ c: SQLiteCursor) throws {
        key = try c.text(0); file = try c.text(1); quality = try c.text(2)
        lastPlayedAt = try c.dateFromMillis(3)
        expiresAt = try c.dateFromMillis(4)
        identity = .init(scope: try c.text(5), songID: try c.text(6), sourceKey: try c.text(7),
            platform: try c.text(8), nativeID: try c.text(9), requestedQuality: try c.text(10),
            provider: try c.text(11))
        fileSize = try c.int64(12)
        inspection = .init(container: try c.text(13), codec: try c.text(14), duration: try c.double(15),
            decodedFrames: try c.int64(16), sampleRate: try c.double(17), channels: try c.integer(18),
            bitrate: try c.double(19), bitDepth: try c.optionalInteger(20), lossless: try c.bool(21))
    }
}

/// An in-flight capture that a new playback can read from without a new search.
public struct NativeMusicAudioPendingPlayback: Sendable {
    public let identity: MusicAudioFileCacheIdentity
    public let url: URL
    public let headers: [String: String]
    public let delivery: MusicAudioDelivery?
    public let expiresAt: Date?
    public let reader: NativeMusicAudioCacheReader
    public let playbackAuthorization: MusicQueueAuthorization
}

/// One playback reader's handle on a capture. Retiring the handle detaches only
/// that reader; a capture confirmed by playback continues under its capture
/// authorization.
public final class NativeMusicAudioCacheReader: PlaybackByteSource, @unchecked Sendable {
    public let id: UUID
    private let sink: NativeMusicAudioCacheSink
    private let generation: UInt64
    private let authorization: MusicQueueAuthorization

    init(sink: NativeMusicAudioCacheSink, generation: UInt64, authorization: MusicQueueAuthorization) {
        self.id = UUID()
        self.sink = sink
        self.generation = generation
        self.authorization = authorization
    }

    public var progress: PlaybackCacheProgress { sink.progress }
    public func information() async throws -> PlaybackByteInformation { try authorization.check(); return try await sink.information() }
    public func readAvailable(offset: Int64, count: Int) throws -> Data? {
        try authorization.check()
        return try sink.readAvailable(offset: offset, count: count)
    }
    public func read(offset: Int64, count: Int) async throws -> Data { try authorization.check(); return try await sink.read(offset: offset, count: count) }
    public func updates() -> AsyncStream<PlaybackCacheProgress> { sink.updates() }
    public func retire() { sink.retireReader(generation) }
    deinit { retire() }
}

/// The transport cannot choose a destination or obtain a path/file handle.
/// Bounds, EOF, disk reservation and cancellation are enforced by this sink.
public final class NativeMusicAudioCacheSink: PlaybackByteSource, @unchecked Sendable {
    public let id: UUID
    private let lock = NSLock()
    private var directory: NativeMusicAudioCacheDirectory?
    private let authorization: MusicQueueAuthorization
    private var playbackAuthorization: MusicQueueAuthorization
    private let reserve: @Sendable (Int64) async throws -> Void
    private let released: @Sendable () -> Void
    let name: String
    private var descriptor: Int32
    private var activePreads: Int = 0
    private var pendingCloseFD: Int32 = -1
    struct TransferSegment: Sendable {
        let rangeStart: Int64?
        let rangeEnd: Int64?
    }
    private var expected: Int64?
    private var mime = "application/octet-stream"
    private var ranges: [(start: Int64, end: Int64)] = []
    private var received: Int64 = 0
    private var hasAcceptedInitial = false
    private var rangeRejected = false
    private var pendingSeekOffset: Int64?
    private var activeSegmentCursor: Int64 = 0
    private var activeSegmentEnd: Int64?
    private var activeSegmentCancel: (@Sendable () -> Void)?
    private var sealed = false
    private var published = false
    private var bodyComplete = false
    private var cancelled = false
    private var sealedSize: Int64?
    private var readerRetired = false
    private var readerGeneration: UInt64 = 0
    private var captureFinished = false
    private var confirmedAt: Date?
    private var publicationDiscarded = false
    private var captureTask: Task<String?, Never>?
    private var playbackRevocationTask: Task<Void, Never>?
    private var byteInformation: PlaybackByteInformation?
    private var cacheProgress = PlaybackCacheProgress(received: 0, length: 0)
    private var changeRevision: UInt64 = 0
    private var changes: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var progressObservers: [UUID: AsyncStream<PlaybackCacheProgress>.Continuation] = [:]
    private static let seekPreemptDistance: Int64 = 262_144

    init(id: UUID = UUID(), directory: NativeMusicAudioCacheDirectory, access: MusicQueueAuthorization,
         playbackAuthorization: MusicQueueAuthorization,
         released: @escaping @Sendable () -> Void = {},
         reserve: @escaping @Sendable (Int64) async throws -> Void) throws {
        self.directory = directory; self.authorization = access
        self.reserve = reserve
        self.id = id
        self.released = released
        self.playbackAuthorization = playbackAuthorization
        let temporary = UUID().uuidString.lowercased() + ".part"
        name = temporary
        descriptor = try directory.create(temporary)
    }

    private func insertRange(start: Int64, end: Int64) {
        guard end > start else { return }
        var merged: [(start: Int64, end: Int64)] = []
        merged.reserveCapacity(ranges.count + 1)
        var pendingStart = start
        var pendingEnd = end
        var inserted = false
        for range in ranges {
            if range.end < pendingStart {
                merged.append(range)
            } else if pendingEnd < range.start {
                if !inserted {
                    merged.append((pendingStart, pendingEnd))
                    inserted = true
                }
                merged.append(range)
            } else {
                pendingStart = min(pendingStart, range.start)
                pendingEnd = max(pendingEnd, range.end)
            }
        }
        if !inserted {
            merged.append((pendingStart, pendingEnd))
        }
        ranges = merged
        received = merged.reduce(0) { $0 + ($1.end - $1.start) }
    }

    private func availableLength(at offset: Int64) -> Int64 {
        for range in ranges {
            if offset < range.start { return 0 }
            if offset < range.end { return range.end - offset }
        }
        return 0
    }

    private func firstMissingGap(total: Int64) -> (start: Int64, end: Int64)? {
        nextMissingGap(from: 0, total: total)
    }

    private func nextMissingGap(from start: Int64, total: Int64) -> (start: Int64, end: Int64)? {
        var cursor = max(0, start)
        for range in ranges where range.end > cursor {
            if range.start > cursor {
                return (cursor, min(range.start, total))
            }
            cursor = max(cursor, range.end)
            if cursor >= total { return nil }
        }
        return cursor < total ? (cursor, total) : nil
    }

    func registerActiveSegmentCancel(_ cancel: (@Sendable () -> Void)?) {
        let shouldPreempt: Bool = lock.withLock {
            activeSegmentCancel = cancel
            if cancel != nil, cancelled { return true }
            if cancel != nil, let seek = pendingSeekOffset,
               hasAcceptedInitial, !rangeRejected, !bodyComplete,
               seek < activeSegmentCursor || seek > activeSegmentCursor + Self.seekPreemptDistance {
                return true
            }
            return false
        }
        if shouldPreempt { cancel?() }
    }

    func nextSegment() throws -> TransferSegment? {
        try authorization.perform {
            lock.lock(); defer { lock.unlock() }
            guard descriptor >= 0, !sealed, !cancelled else { throw NativeMusicAudioCacheFailure.miss }
            if bodyComplete { return nil }
            if !hasAcceptedInitial {
                activeSegmentCursor = 0
                activeSegmentEnd = nil
                return TransferSegment(rangeStart: nil, rangeEnd: nil)
            }
            guard let total = expected else { return nil }
            if !rangeRejected, let seek = pendingSeekOffset {
                pendingSeekOffset = nil
                if let gap = nextMissingGap(from: seek, total: total) {
                    activeSegmentCursor = gap.start
                    activeSegmentEnd = gap.end < total ? gap.end : nil
                    return TransferSegment(rangeStart: gap.start, rangeEnd: gap.end < total ? gap.end - 1 : nil)
                }
            } else {
                pendingSeekOffset = nil
            }
            guard let gap = firstMissingGap(total: total) else { return nil }
            if rangeRejected {
                activeSegmentCursor = 0
                activeSegmentEnd = nil
                return TransferSegment(rangeStart: nil, rangeEnd: nil)
            }
            activeSegmentCursor = gap.start
            activeSegmentEnd = gap.end < total ? gap.end : nil
            return TransferSegment(rangeStart: gap.start, rangeEnd: gap.end < total ? gap.end - 1 : nil)
        }
    }

    func acceptSegment(_ response: NativeMusicAudioCacheHTTPResponse,
                       requestedStart: Int64?) async throws -> (start: Int64, stopAt: Int64?) {
        try checkReceivingAuthorization()
        let info = try NativeMusicAudioCacheHTTPPolicy.contentInfo(response, requestedStart: requestedStart)
        let isInitial = lock.withLock { !hasAcceptedInitial }
        if isInitial {
            try await reserve(info.total ?? 16 * 1024 * 1024)
        }
        let placement: (start: Int64, stopAt: Int64?) = try authorization.perform {
            lock.lock(); defer { lock.unlock() }
            guard descriptor >= 0, !sealed, !cancelled else { throw NativeMusicAudioCacheFailure.miss }
            if !hasAcceptedInitial {
                hasAcceptedInitial = true
                expected = info.total
                mime = info.mime
                rangeRejected = info.rangeRejected
                activeSegmentCursor = info.start
                activeSegmentEnd = nil
                byteInformation = info.total.map { .init(length: $0, mime: info.mime) }
                cacheProgress = .init(received: received, length: info.total ?? 0)
                return (info.start, nil)
            }
            if let existing = expected, let total = info.total, existing != total {
                throw NativeMusicAudioCacheFailure.miss
            }
            if info.rangeRejected {
                rangeRejected = true
                activeSegmentCursor = 0
                activeSegmentEnd = nil
                return (0, nil)
            }
            activeSegmentCursor = info.start
            let stop = activeSegmentEnd.flatMap { end in expected.map { min(end, $0) } ?? end }
            return (info.start, stop)
        }
        notifyChanges()
        return placement
    }

    func checkReceivingAuthorization() throws {
        let state = lock.withLock { (confirmedAt != nil, playbackAuthorization) }
        if state.0 {
            try authorization.check()
        } else {
            try state.1.perform { try authorization.check() }
        }
    }

    func writeSegment(_ data: Data, at offset: Int64) throws -> Bool {
        let done: Bool = try authorization.perform {
            lock.lock(); defer { lock.unlock() }
            guard descriptor >= 0, !sealed, !bodyComplete, !cancelled else {
                throw NativeMusicAudioCacheFailure.miss
            }
            let limit = expected ?? NativeMusicAudioCacheHTTPPolicy.maximumBytes
            guard offset >= 0, offset <= limit, Int64(data.count) <= limit - offset else {
                throw NativeMusicAudioCacheFailure.miss
            }
            if !data.isEmpty {
                try NativeMusicAudioCacheDirectory.pwrite(data, to: descriptor, offset: offset)
                insertRange(start: offset, end: offset + Int64(data.count))
                activeSegmentCursor = offset + Int64(data.count)
                cacheProgress = .init(received: received, length: expected ?? received)
            }
            let reachedLimit = activeSegmentEnd.map { activeSegmentCursor >= $0 } ?? false
            let completeNow = expected.map { firstMissingGap(total: $0) == nil } ?? false
            return reachedLimit || completeNow
        }
        notifyChanges()
        return done
    }

    func finishSegment(start: Int64, writtenEnd: Int64, wasFullRange: Bool) throws {
        let outcome: (finalLength: Int64?, truncated: Bool) = lock.withLock {
            if bodyComplete { return (nil, false) }
            if let total = expected {
                if firstMissingGap(total: total) == nil { return (total, false) }
                if wasFullRange && writtenEnd < total { return (nil, true) }
                if writtenEnd <= start { return (nil, true) }
                return (nil, false)
            }
            return writtenEnd > 0 ? (writtenEnd, false) : (nil, true)
        }
        if outcome.truncated { throw NativeMusicAudioCacheFailure.miss }
        if let finalLength = outcome.finalLength {
            try finishBody(finalLength: finalLength)
        }
    }

    func finishBodyIfComplete() throws {
        let finalLength: Int64? = lock.withLock {
            if bodyComplete { return nil }
            guard let total = expected, firstMissingGap(total: total) == nil else { return nil }
            return total
        }
        if let finalLength {
            try finishBody(finalLength: finalLength)
        } else {
            let alreadyComplete = lock.withLock { bodyComplete }
            guard alreadyComplete else { throw NativeMusicAudioCacheFailure.miss }
        }
    }

    /// Called at verified EOF / full coverage, linearizing song switch against completion.
    private func finishBody(finalLength: Int64) throws {
        // A delayed AsyncStream revocation observer cannot promote bytes to a
        // complete body after this request's selection lifetime has ended.
        let accept: () throws -> Void = {
            try self.authorization.perform {
                self.lock.lock(); defer { self.lock.unlock() }
                guard self.descriptor >= 0, !self.cancelled, !self.bodyComplete, !self.sealed,
                      finalLength > 0,
                      self.received == finalLength,
                      self.firstMissingGap(total: finalLength) == nil else { throw NativeMusicAudioCacheFailure.miss }
                self.expected = finalLength
                self.cacheProgress = .init(received: finalLength, length: finalLength, complete: false)
                self.byteInformation = .init(length: finalLength, mime: self.mime)
                self.bodyComplete = true
            }
        }
        // Once playback confirmed the bytes, the capture outlives the reader's
        // playback capability and is bounded only by its capture authorization.
        let playback = lock.withLock { () -> MusicQueueAuthorization? in
            confirmedAt != nil ? nil : playbackAuthorization
        }
        if let playback { try playback.perform(accept) } else { try accept() }
        notifyChanges()
    }

    func retireIfIncomplete(generation: UInt64) -> Bool {
        lock.lock()
        guard readerGeneration == generation else { lock.unlock(); return false }
        if confirmedAt != nil {
            readerRetired = true
            lock.unlock()
            notifyChanges()
            return false
        }
        cancelled = true
        lock.unlock()
        authorization.revoke(); cancel()
        return true
    }

    func seal() throws -> NativeMusicAudioCacheFile {
        try authorization.perform {
            lock.lock(); defer { lock.unlock() }
            guard descriptor >= 0, !sealed, bodyComplete, !cancelled, let expected, received == expected else {
                throw NativeMusicAudioCacheFailure.miss
            }
            guard fsync(descriptor) == 0 else { throw NativeMusicAudioCacheFailure.miss }
            let pinnedSize = try NativeMusicAudioCacheDirectory.pinnedSize(descriptor)
            guard pinnedSize == expected else { throw NativeMusicAudioCacheFailure.miss }
            let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { throw NativeMusicAudioCacheFailure.miss }
            sealed = true; sealedSize = pinnedSize
            return NativeMusicAudioCacheFile(descriptor: copy, size: expected, authorization: authorization)
        }
    }

    func publish(as targetName: String) throws -> Int64 {
        lock.lock(); defer { lock.unlock() }
        guard descriptor >= 0, sealed, !published, let directory, let sealedSize else {
            throw NativeMusicAudioCacheFailure.miss
        }
        try directory.rename(self.name, to: targetName)
        published = true
        return sealedSize
    }

    func cancel() {
        lock.lock()
        let wasCancelled = cancelled
        cancelled = true
        let revocationTask = playbackRevocationTask
        playbackRevocationTask = nil
        let fd = descriptor; descriptor = -1
        let closeNow: Int32
        if fd >= 0 {
            if activePreads > 0 {
                pendingCloseFD = fd
                closeNow = -1
            } else {
                closeNow = fd
            }
        } else {
            closeNow = -1
        }
        let remove = !published
        let directory = self.directory; self.directory = nil
        let task = captureTask
        let segmentCancel = activeSegmentCancel
        activeSegmentCancel = nil
        lock.unlock()
        revocationTask?.cancel()
        segmentCancel?()
        task?.cancel()
        notifyChanges()
        if closeNow >= 0 { Foundation.close(closeNow) }
        if remove {
            do { try directory?.remove(name) }
            catch {
                DebugRuntime.logError(.storage, sub: "music.audioCache", event: "sink.removeFailed", error: error)
            }
        }
        if !wasCancelled { released() }
    }

    func attach(_ task: Task<String?, Never>) {
        lock.lock(); captureTask = task
        let stopped = cancelled
        lock.unlock()
        if stopped { task.cancel() }
    }

    @discardableResult func finishCapture() -> Bool {
        lock.lock()
        captureFinished = true
        let release = cancelled || readerRetired
        let retain = !published && !release
        lock.unlock()
        if release { cancel() }
        return retain
    }

    func complete(published: Bool) {
        lock.lock()
        cacheProgress = .init(received: received, length: expected ?? received, complete: published)
        lock.unlock()
        notifyChanges()
    }

    public var progress: PlaybackCacheProgress {
        lock.lock(); defer { lock.unlock() }
        return cacheProgress
    }

    public func updates() -> AsyncStream<PlaybackCacheProgress> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            lock.lock()
            let ended = cancelled || readerRetired
            if !ended { progressObservers[id] = continuation }
            continuation.yield(cacheProgress)
            lock.unlock()
            if ended { continuation.finish() }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock(); self.progressObservers[id] = nil; self.lock.unlock()
            }
        }
    }

    private func notifyChanges() {
        lock.lock()
        changeRevision &+= 1
        let waiters = Array(changes.values); changes.removeAll()
        let observers = Array(progressObservers.values), progress = cacheProgress
        let ended = cancelled || readerRetired
        if ended { progressObservers.removeAll() }
        lock.unlock()
        for waiter in waiters { waiter.resume() }
        for observer in observers {
            observer.yield(progress)
            if ended { observer.finish() }
        }
    }

    private func waitForChange(after revision: UInt64) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled { lock.unlock(); continuation.resume(throwing: CancellationError()) }
                else if cancelled || changeRevision != revision { lock.unlock(); continuation.resume() }
                else { changes[id] = continuation; lock.unlock() }
            }
        } onCancel: {
            self.lock.lock(); let waiter = self.changes.removeValue(forKey: id); self.lock.unlock()
            waiter?.resume(throwing: CancellationError())
        }
    }

    public func information() async throws -> PlaybackByteInformation {
        while true {
            try Task.checkCancellation()
            try authorization.check()
            let (information, revision, cancelled, retired) = lock.withLock { (byteInformation, changeRevision, self.cancelled, readerRetired) }
            if retired { throw CancellationError() }
            if cancelled { throw NativeMusicAudioCacheFailure.miss }
            if let information { return information }
            try await waitForChange(after: revision)
        }
    }

    public func readAvailable(offset: Int64, count: Int) throws -> Data? {
        guard offset >= 0, count > 0, count <= 65_536 else { throw NativeMusicAudioCacheFailure.miss }
        try authorization.check()
        var preempt: (@Sendable () -> Void)?
        let step: (fd: Int32, length: Int)? = try lock.withLock {
            if readerRetired { throw CancellationError() }
            if cancelled || descriptor < 0 { throw NativeMusicAudioCacheFailure.miss }
            guard let expected, offset <= expected else { throw NativeMusicAudioCacheFailure.miss }
            if offset == expected { return (-1, 0) }
            let available = availableLength(at: offset)
            if available > 0 {
                let length = Int(min(Int64(count), available))
                activePreads += 1
                return (descriptor, length)
            }
            if hasAcceptedInitial, !rangeRejected, !bodyComplete {
                let farAhead = offset > activeSegmentCursor + Self.seekPreemptDistance
                let behind = offset < activeSegmentCursor
                if (farAhead || behind) && pendingSeekOffset != offset {
                    pendingSeekOffset = offset
                    preempt = activeSegmentCancel
                }
            }
            return nil
        }
        if let preempt { preempt() }
        guard let step else { return nil }
        if step.length == 0 { return Data() }
        var data = Data(count: step.length)
        var result: Int
        repeat {
            result = data.withUnsafeMutableBytes { bytes in
                pread(step.fd, bytes.baseAddress, step.length, off_t(offset))
            }
        } while result < 0 && errno == EINTR
        let deferredClose: Int32 = lock.withLock {
            activePreads -= 1
            if activePreads == 0, pendingCloseFD >= 0 {
                let closeFD = pendingCloseFD
                pendingCloseFD = -1
                return closeFD
            }
            return -1
        }
        if deferredClose >= 0 { Foundation.close(deferredClose) }
        guard result == step.length else { throw NativeMusicAudioCacheFailure.miss }
        return data
    }

    public func read(offset: Int64, count: Int) async throws -> Data {
        while true {
            try Task.checkCancellation()
            let revision = lock.withLock { changeRevision }
            if let data = try readAvailable(offset: offset, count: count) {
                try Task.checkCancellation()
                return data
            }
            try await waitForChange(after: revision)
        }
    }

    public func confirmPlayback(at date: Date) {
        guard date.timeIntervalSince1970.isFinite, date.timeIntervalSince1970 > 0 else { return }
        lock.lock()
        if !cancelled, confirmedAt == nil { confirmedAt = date }
        lock.unlock()
        notifyChanges()
    }

    func firstPlayback() async throws -> Date? {
        while true {
            try Task.checkCancellation()
            let (date, revision, ended, discarded) = lock.withLock {
                (confirmedAt, changeRevision, cancelled || readerRetired && confirmedAt == nil, publicationDiscarded)
            }
            if ended { throw CancellationError() }
            if discarded { return nil }
            if let date { return date }
            try await waitForChange(after: revision)
        }
    }

    func discardPublication() {
        lock.withLock { publicationDiscarded = true }
        notifyChanges()
    }

    public func result() async -> String? {
        let task = lock.withLock { captureTask }
        return await task?.value
    }

    public func retire() {
        retireReader(0)
    }

    /// Detaches the reader holding `generation` (the sink itself is reader 0, a
    /// rebound playback gets a fresh handle). A capture confirmed by playback
    /// keeps downloading under its capture authorization.
    func retireReader(_ generation: UInt64) {
        lock.lock()
        guard readerGeneration == generation else { lock.unlock(); return }
        readerRetired = true
        let incomplete = confirmedAt == nil, release = captureFinished
        let playback = playbackAuthorization
        let finished = captureFinished
        lock.unlock()
        playback.revoke()
        if finished { authorization.revoke() }
        notifyChanges()
        if incomplete || release { cancel() }
    }

    /// Upstream refused a preempted range request after the initial sequential
    /// transfer succeeded; continue with full sequential reads instead of
    /// failing the capture.
    @discardableResult
    func rejectRange() -> Bool {
        lock.lock()
        guard hasAcceptedInitial, !bodyComplete, !cancelled, !sealed else { lock.unlock(); return false }
        rangeRejected = true
        pendingSeekOffset = nil
        lock.unlock()
        notifyChanges()
        return true
    }

    /// Binds a fresh playback capability to this live capture and re-enables the
    /// reader, or reports `false` when the sink can no longer serve a new playback.
    func rebindPlayback(_ authorization: MusicQueueAuthorization) -> NativeMusicAudioCacheReader? {
        lock.lock()
        guard !cancelled, !published, confirmedAt != nil else { lock.unlock(); return nil }
        playbackAuthorization = authorization
        readerRetired = false
        readerGeneration &+= 1
        let generation = readerGeneration
        lock.unlock()
        observePlayback(authorization, generation: generation)
        notifyChanges()
        return NativeMusicAudioCacheReader(sink: self, generation: generation, authorization: authorization)
    }

    func observePlayback(_ authorization: MusicQueueAuthorization, generation: UInt64 = 0) {
        let task = Task { [weak self] in
            for await _ in authorization.revocations() {
                guard let self, !Task.isCancelled else { return }
                _ = self.retireIfIncomplete(generation: generation)
                return
            }
        }
        let (previous, attached) = lock.withLock { () -> (Task<Void, Never>?, Bool) in
            let old = playbackRevocationTask
            guard !cancelled else { return (old, false) }
            playbackRevocationTask = task
            return (old, true)
        }
        previous?.cancel()
        if !attached { task.cancel() }
    }

    func stopObservingPlayback() -> Task<Void, Never>? {
        let task = lock.withLock { () -> Task<Void, Never>? in
            let current = playbackRevocationTask
            playbackRevocationTask = nil
            return current
        }
        task?.cancel()
        return task
    }

    /// Sealed and confirmed captures complete publication promptly; unconfirmed
    /// ones keep waiting for a playback fact and must not block a new reader.
    var isPublishing: Bool {
        lock.withLock { (sealed || published) && confirmedAt != nil }
    }

    /// A newer playback reader owns this capture; its capture authorization
    /// must outlive the attempt that started it.
    public var hasReboundReader: Bool {
        lock.withLock { readerGeneration > 0 && !readerRetired && !cancelled }
    }

    deinit { cancel() }
}

/// Read-only pinned descriptor for native inspection: the decoder never follows
/// a URL path, symlink, redirect or external container reference.
final class NativeMusicAudioCacheFile: AudioRandomAccessSource, @unchecked Sendable {
    private let descriptor: Int32
    private let authorization: MusicQueueAuthorization
    let size: Int64
    init(descriptor: Int32, size: Int64, authorization: MusicQueueAuthorization) {
        self.descriptor = descriptor; self.size = size; self.authorization = authorization
    }
    func checkCancellation() throws { try authorization.check() }
    func read(offset: Int64, into buffer: UnsafeMutableRawPointer?, count: Int) throws -> Int {
        try authorization.check()
        guard offset >= 0, offset <= size, count >= 0 else { throw NativeMusicAudioCacheFailure.miss }
        let count = min(count, Int(size - offset))
        if count == 0 { return 0 }
        guard let buffer else { throw NativeMusicAudioCacheFailure.miss }
        var done = 0
        while done < count {
            try authorization.check()
            let amount = pread(descriptor, buffer.advanced(by: done), min(65_536, count - done), off_t(offset) + off_t(done))
            if amount < 0 && errno == EINTR { continue }
            guard amount > 0 else { throw NativeMusicAudioCacheFailure.miss }
            done += amount
        }
        return done
    }
    deinit { Foundation.close(descriptor) }
}

/// Local atomic cache directory for `<dataRoot>/resources-v1/music-audio`.
/// Excluded from iCloud backup; stages writes to `.part` and atomically renames on commit.
final class NativeMusicAudioCacheDirectory: @unchecked Sendable {
    let url: URL

    init(url: URL) throws {
        let normalized = url.standardizedFileURL
        guard normalized.isFileURL, !normalized.path.isEmpty else { throw NativeMusicAudioCacheFailure.miss }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: normalized, withIntermediateDirectories: true)
        } catch {
            throw NativeMusicAudioCacheFailure.miss
        }
        #if os(iOS)
        try Self.excludeFromBackup(normalized.deletingLastPathComponent())
        try Self.excludeFromBackup(normalized)
        #endif
        self.url = normalized
    }

    func create(_ name: String) throws -> Int32 {
        guard Self.temporary(name) else { throw NativeMusicAudioCacheFailure.miss }
        let path = url.appendingPathComponent(name, isDirectory: false).path
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NativeMusicAudioCacheFailure.miss }
        return fd
    }

    func matches(_ name: String, expectedSize: Int64) -> Bool {
        guard Self.media(name), expectedSize > 0, expectedSize <= NativeMusicAudioCacheHTTPPolicy.maximumBytes else {
            return false
        }
        let path = url.appendingPathComponent(name, isDirectory: false).path
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return false }
        return Int64(info.st_size) == expectedSize
    }

    func remove(_ name: String) throws {
        let path = url.appendingPathComponent(name, isDirectory: false).path
        if unlink(path) != 0 && errno != ENOENT {
            throw NativeMusicAudioCacheFailure.miss
        }
    }

    func rename(_ from: String, to: String) throws {
        guard Self.temporary(from), Self.media(to) else { throw NativeMusicAudioCacheFailure.miss }
        let src = url.appendingPathComponent(from, isDirectory: false).path
        let dst = url.appendingPathComponent(to, isDirectory: false).path
        guard Foundation.rename(src, dst) == 0 else { throw NativeMusicAudioCacheFailure.miss }
    }

    /// Removes unindexed audio files, interrupted `.part` files, and stray leftovers.
    func recover(keeping: Set<String>, activeTemporaries: Set<String>, strict: Bool = false) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        let names: [String]
        do {
            names = try fm.contentsOfDirectory(atPath: url.path)
        } catch {
            throw NativeMusicAudioCacheFailure.miss
        }
        for name in names {
            if Self.media(name) && keeping.contains(name) { continue }
            if Self.temporary(name) && activeTemporaries.contains(name) { continue }
            let target = url.appendingPathComponent(name, isDirectory: false)
            if strict {
                do {
                    try fm.removeItem(at: target)
                } catch CocoaError.fileNoSuchFile {
                    continue
                } catch {
                    throw NativeMusicAudioCacheFailure.miss
                }
            } else {
                do { try fm.removeItem(at: target) }
                catch CocoaError.fileNoSuchFile { continue }
                catch {
                    DebugRuntime.logError(.storage, sub: "music.audioCache", event: "sweep.removeFailed", error: error)
                }
            }
        }
    }

    static func pinnedSize(_ descriptor: Int32) throws -> Int64 {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_size > 0 else { throw NativeMusicAudioCacheFailure.miss }
        return Int64(info.st_size)
    }

    static func pwrite(_ data: Data, to fd: Int32, offset: Int64) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var done = 0
            while done < buffer.count {
                let count = Foundation.pwrite(fd, base.advanced(by: done), buffer.count - done, off_t(offset) + off_t(done))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw NativeMusicAudioCacheFailure.miss }
                done += count
            }
        }
    }

    static func isMediaFilename(_ name: String) -> Bool { media(name) }
    private static func media(_ name: String) -> Bool { named(name, extensions: NativeMusicAudioCacheInspector.supportedContainers) }
    private static func temporary(_ name: String) -> Bool { named(name, extensions: ["part"]) }
    private static func named(_ name: String, extensions: Set<String>) -> Bool {
        let pieces = name.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 2, extensions.contains(String(pieces[1])),
              let id = UUID(uuidString: String(pieces[0])) else { return false }
        return id.uuidString.lowercased() == pieces[0]
    }

    #if os(iOS)
    private static func excludeFromBackup(_ url: URL) throws {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try mutable.setResourceValues(values)
    }
    #endif
}
