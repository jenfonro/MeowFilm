import Foundation
import MeowDebug
import MeowContracts

private final class ArtworkCacheRevisions: @unchecked Sendable {
    private let lock = NSLock()
    private var current = UUID()
    private var activeClears = 0

    var value: UUID { lock.withLock { current } }

    func permits(_ expected: UUID) -> Bool {
        lock.withLock { current == expected && activeClears == 0 }
    }

    func perform(_ expected: UUID, _ operation: () throws -> Void) throws {
        try lock.withLock {
            guard !Task.isCancelled, current == expected, activeClears == 0 else {
                throw CancellationError()
            }
            try operation()
        }
    }

    func beginClear() {
        lock.withLock {
            current = UUID()
            activeClears += 1
        }
    }

    func endClear() {
        lock.withLock {
            activeClears = max(0, activeClears - 1)
        }
    }
}

public struct ArtworkByteCacheStats: Sendable, Equatable {
    public let imageCount: Int
    public let imageBytes: Int64
    public let limitBytes: Int64
    public let diskFileCount: Int
    public let diskBytes: Int64
    public let closed: Bool
}

/// Unified persistent artwork byte cache backed by `meowfilm-cache.sqlite3` (`cached_images`)
/// and `<dataRoot>/resources-v1/artwork/`.
/// Disk I/O always executes outside SQLite write transactions.
public actor SQLiteArtworkByteCache: ArtworkByteCaching {
    public static let maximumImageBytes = 4 * 1024 * 1024

    private nonisolated let revisions = ArtworkCacheRevisions()
    public nonisolated var revision: UUID { revisions.value }

    private let database: SQLiteDatabase
    private var directory: RawResourceDirectory?
    private var limitBytes: Int64
    private var recovered = false
    private var recoveryTask: Task<Void, Never>?
    private var closed = false
    private var pendingTouches: [String: Int64] = [:]
    private var touchFlushTask: Task<Void, Never>?

    public init(database: SQLiteDatabase, limitMegabytes: Int = 0) {
        self.database = database
        self.limitBytes = limitMegabytes <= 0 ? 0 : Int64(limitMegabytes) * 1024 * 1024
    }

    public func setLimitMegabytes(_ mb: Int) async {
        let updated = mb <= 0 ? 0 : Int64(mb) * 1024 * 1024
        limitBytes = updated
        guard !closed, updated > 0, database.isAvailable else { return }
        let touches = pendingTouches
        let expected = revision
        let result: ArtworkCachePruneOutcome
        do {
            result = try await database.write { db in
                guard self.revisions.permits(expected) else { throw CancellationError() }
                return try SQLiteDatabase.transaction(db, commit: { action in
                    try self.revisions.perform(expected, action)
                }) { db in
                    try self.pruneInTransaction(db, incoming: 0, limit: updated, pendingTouches: touches)
                }
            }
        } catch {
            if !(error is CancellationError) {
                DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "setLimit.pruneError", error: error)
            }
            return
        }
        if result.flushedTouches {
            consumeFlushedTouches(touches)
        }
        deleteFilesOutsideTransaction(result.files, event: "setLimit.unlinkError")
    }

    public func read(_ url: URL) async -> ArtworkBytes? {
        await read(resourceKey: url.absoluteString)
    }

    public func read(resourceKey: String) async -> ArtworkBytes? {
        guard database.isAvailable else { return nil }
        await ensureRecovered()
        let expected = revision
        guard !closed, !Task.isCancelled, !resourceKey.isEmpty, revisions.permits(expected) else { return nil }
        let row: (filename: String, bytes: Int)?
        do {
            row = try await database.read { db in
                try db.queryOne(
                    "SELECT filename, bytes FROM cached_images WHERE resource_key=?",
                    [.text(resourceKey)],
                    map: { (try $0.text(0), try $0.integer(1)) }
                )
            }
        } catch {
            DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "read.error", error: error)
            return nil
        }
        guard let row, !Task.isCancelled, revisions.permits(expected) else { return nil }
        let dir: RawResourceDirectory
        do {
            dir = try ensureDirectory()
        } catch {
            DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "read.dirError", error: error)
            return nil
        }
        guard row.bytes > 0, row.bytes <= Self.maximumImageBytes else {
            await removeStaleEntry(filename: row.filename, dir: dir, reason: "sizeMismatch")
            return nil
        }
        let data: Data
        do {
            guard let loaded = try dir.read(row.filename, maximumBytes: Self.maximumImageBytes) else {
                await removeStaleEntry(filename: row.filename, dir: dir, reason: "missingOrInvalidFile")
                return nil
            }
            guard loaded.count == row.bytes else {
                await removeStaleEntry(filename: row.filename, dir: dir, reason: "payloadMismatch")
                return nil
            }
            data = loaded
        } catch {
            DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "read.ioError", error: error)
            return nil
        }
        guard !Task.isCancelled, revisions.permits(expected) else { return nil }
        if limitBytes > 0 {
            let nowMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
            if let recorded = pendingTouches[resourceKey], nowMs - recorded < 60_000 { return ArtworkBytes(data: data, expiresAt: nil) }
            pendingTouches[resourceKey] = nowMs
            scheduleTouchFlush()
        }
        return ArtworkBytes(data: data, expiresAt: nil)
    }

    public func store(_ data: Data, for url: URL, revision expected: UUID) async -> ArtworkBytes? {
        await store(data, forResourceKey: url.absoluteString, revision: expected)
    }

    public func store(_ data: Data, forResourceKey resourceKey: String, revision expected: UUID) async -> ArtworkBytes? {
        guard database.isAvailable else { return nil }
        await ensureRecovered()
        guard !closed, !Task.isCancelled, !resourceKey.isEmpty,
              revisions.permits(expected), !data.isEmpty, data.count <= Self.maximumImageBytes else {
            return nil
        }
        if limitBytes > 0 && Int64(data.count) > limitBytes {
            return ArtworkBytes(data: data, expiresAt: nil)
        }
        let dir: RawResourceDirectory
        do {
            dir = try ensureDirectory()
        } catch {
            DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "store.dirError", error: error)
            return ArtworkBytes(data: data, expiresAt: nil)
        }

        let newFilename: String
        do {
            newFilename = try dir.write(data)
        } catch {
            DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "store.writeError", error: error)
            guard !Task.isCancelled, revisions.permits(expected) else { return nil }
            return ArtworkBytes(data: data, expiresAt: nil)
        }

        let at = Date()
        let touches = pendingTouches
        let result: ArtworkCachePruneOutcome
        let limit = limitBytes
        do {
            result = try await database.write { db in
                guard self.revisions.permits(expected) else { throw CancellationError() }
                return try SQLiteDatabase.transaction(db, commit: { action in
                    try self.revisions.perform(expected, action)
                }) { db in
                    let previous = try db.query(
                        "SELECT filename FROM cached_images WHERE resource_key=?",
                        [.text(resourceKey)]
                    ) { try $0.text(0) }
                    try db.execute("DELETE FROM cached_images WHERE resource_key=?", [.text(resourceKey)])
                    let pruned = try self.pruneInTransaction(db, incoming: data.count, limit: limit, pendingTouches: touches)
                    try db.execute(
                        "INSERT INTO cached_images(resource_key,filename,bytes,updated_at_ms) VALUES(?,?,?,?)",
                        [.text(resourceKey), .text(newFilename), .integer(data.count), .epochMillis(at)]
                    )
                    return ArtworkCachePruneOutcome(files: previous + pruned.files, flushedTouches: pruned.flushedTouches)
                }
            }
        } catch {
            if !(error is CancellationError) {
                DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "store.error", error: error)
            }
            try? dir.remove(newFilename)
            guard !Task.isCancelled, revisions.permits(expected) else { return nil }
            return ArtworkBytes(data: data, expiresAt: nil)
        }

        if result.flushedTouches {
            consumeFlushedTouches(touches)
        } else if let touchedAt = touches[resourceKey], pendingTouches[resourceKey] == touchedAt {
            pendingTouches.removeValue(forKey: resourceKey)
        }

        for filename in Set(result.files) where filename != newFilename {
            do {
                try dir.remove(filename)
            } catch {
                DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "store.evictRemoveError", error: error)
            }
        }
        guard !Task.isCancelled, revisions.permits(expected) else { return nil }
        return ArtworkBytes(data: data, expiresAt: nil)
    }

    public func remove(_ url: URL, revision expected: UUID) async {
        await remove(resourceKey: url.absoluteString, revision: expected)
    }

    public func remove(resourceKey: String, revision expected: UUID) async {
        guard database.isAvailable else { return }
        await ensureRecovered()
        guard !closed, !resourceKey.isEmpty, revisions.permits(expected) else { return }
        let removedFiles: [String]
        do {
            removedFiles = try await database.write { db in
                try SQLiteDatabase.transaction(db, commit: { action in
                    try self.revisions.perform(expected, action)
                }) { db in
                    let removed = try db.query(
                        "SELECT filename FROM cached_images WHERE resource_key=?",
                        [.text(resourceKey)]
                    ) { try $0.text(0) }
                    try db.execute("DELETE FROM cached_images WHERE resource_key=?", [.text(resourceKey)])
                    return removed
                }
            }
        } catch {
            if !(error is CancellationError) {
                DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "remove.error", error: error)
            }
            return
        }
        deleteFilesOutsideTransaction(removedFiles, event: "remove.unlinkError")
    }

    public nonisolated func clear() async throws {
        await cancelPendingTouches()
        revisions.beginClear()
        defer { revisions.endClear() }
        try await removeCleared()
    }

    private func cancelPendingTouches() {
        touchFlushTask?.cancel()
        touchFlushTask = nil
        pendingTouches.removeAll()
    }

    private func removeCleared() async throws {
        cancelPendingTouches()
        guard !closed, database.isAvailable else { return }
        try await database.transaction { db in
            try db.execute("DELETE FROM cached_images")
            try db.bumpOwnerRevision("artwork.images")
        }
        do {
            let dir = try ensureDirectory()
            try dir.recover(referenced: [], strict: true)
            recovered = true
        } catch {
            recovered = false
            DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "clear.recoverError", error: error)
            throw error
        }
    }

    public func stats() async -> ArtworkByteCacheStats {
        if closed || !database.isAvailable {
            return ArtworkByteCacheStats(
                imageCount: 0,
                imageBytes: 0,
                limitBytes: limitBytes,
                diskFileCount: 0,
                diskBytes: 0,
                closed: closed
            )
        }
        let dbStats: (Int, Int64) = (try? await database.read { db in
            try db.queryOne(
                "SELECT count(*), coalesce(sum(bytes), 0) FROM cached_images"
            ) { (try $0.integer(0), try $0.int64(1)) } ?? (0, 0)
        }) ?? (0, 0)
        let disk = (try? ensureDirectory())?.diskStats() ?? (fileCount: 0, totalBytes: 0)
        return ArtworkByteCacheStats(
            imageCount: dbStats.0,
            imageBytes: dbStats.1,
            limitBytes: limitBytes,
            diskFileCount: disk.fileCount,
            diskBytes: disk.totalBytes,
            closed: closed
        )
    }

    public func debugStats() async -> DebugJSONValue {
        let s = await stats()
        return .object([
            "imageCount": .int(s.imageCount),
            "imageBytes": .integer(s.imageBytes),
            "limitBytes": .integer(s.limitBytes),
            "diskFileCount": .int(s.diskFileCount),
            "diskBytes": .integer(s.diskBytes),
            "closed": .bool(s.closed),
        ])
    }

    public func close() async {
        touchFlushTask?.cancel()
        closed = true
        await touchFlushTask?.value
        await recoveryTask?.value
        touchFlushTask = nil
        recoveryTask = nil
        pendingTouches.removeAll()
        revisions.beginClear()
        revisions.endClear()
        directory = nil
    }

    private func ensureDirectory() throws -> RawResourceDirectory {
        if let directory { return directory }
        let created = try RawResourceDirectory(dataRoot: database.dataRoot, namespace: "artwork")
        directory = created
        return created
    }

    private func ensureRecovered() async {
        guard !recovered else { return }
        if let recoveryTask { await recoveryTask.value; return }
        guard !closed, database.isAvailable else { return }
        let dir: RawResourceDirectory
        do { dir = try ensureDirectory() }
        catch {
            DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "recover.dirError", error: error)
            return
        }
        let database = database
        let task = Task { [weak self] in
            do {
                let referenced = try await database.read { db in
                    Set(try db.query("SELECT filename FROM cached_images") { try $0.text(0) })
                }
                try dir.recover(referenced: referenced)
                await self?.markRecovered()
            } catch {
                DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "recover.error", error: error)
            }
        }
        recoveryTask = task
        await task.value
        recoveryTask = nil
    }

    private func markRecovered() { recovered = true }

    nonisolated private static func applyPendingTouches(_ touches: [String: Int64], in db: SQLiteConnection) throws {
        for (key, at) in touches {
            try db.execute(
                "UPDATE cached_images SET updated_at_ms=? WHERE resource_key=? AND updated_at_ms<?",
                [.integer(at), .text(key), .integer(at)]
            )
        }
    }

    private func consumeFlushedTouches(_ touches: [String: Int64]) {
        for (key, timestamp) in touches where pendingTouches[key] == timestamp {
            pendingTouches.removeValue(forKey: key)
        }
        if pendingTouches.isEmpty {
            touchFlushTask?.cancel()
            touchFlushTask = nil
        }
    }

    nonisolated private func pruneInTransaction(
        _ db: SQLiteConnection,
        incoming: Int,
        limit: Int64,
        pendingTouches: [String: Int64]
    ) throws -> ArtworkCachePruneOutcome {
        guard limit > 0 else { return ArtworkCachePruneOutcome(files: [], flushedTouches: false) }
        var total = try db.queryOne(
            "SELECT coalesce(sum(bytes), 0) FROM cached_images"
        ) { try $0.int64(0) } ?? 0
        let incoming64 = Int64(incoming)
        guard total + incoming64 > limit else { return ArtworkCachePruneOutcome(files: [], flushedTouches: false) }

        var flushedTouches = false
        if !pendingTouches.isEmpty {
            try Self.applyPendingTouches(pendingTouches, in: db)
            flushedTouches = true
        }

        var evictedFiles: [String] = []
        do {
            try db.scan("SELECT resource_key, filename, bytes FROM cached_images ORDER BY updated_at_ms ASC, resource_key ASC") { cursor in
                guard total + incoming64 > limit else { throw ArtworkCacheScanComplete() }
                let key = try cursor.text(0)
                let file = try cursor.text(1)
                let bytes = try cursor.int64(2)
                try db.execute("DELETE FROM cached_images WHERE resource_key=?", [.text(key)])
                evictedFiles.append(file)
                total -= bytes
            }
        } catch is ArtworkCacheScanComplete {}
        guard total + incoming64 <= limit else { throw SQLiteStorageError.full }
        return ArtworkCachePruneOutcome(files: evictedFiles, flushedTouches: flushedTouches)
    }

    private func scheduleTouchFlush() {
        guard touchFlushTask == nil else { return }
        touchFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.flushPendingTouches(fromTimer: true)
        }
    }

    private func flushPendingTouches(fromTimer: Bool = false) async {
        guard !closed, database.isAvailable else { return }
        if fromTimer {
            touchFlushTask = nil
        } else {
            touchFlushTask?.cancel()
            touchFlushTask = nil
        }
        guard !pendingTouches.isEmpty else { return }
        let touches = pendingTouches
        let expected = revision
        do {
            try await database.write { db in
                guard self.revisions.permits(expected) else { return }
                try SQLiteDatabase.transaction(db, commit: { action in
                    try self.revisions.perform(expected, action)
                }) { db in
                    try Self.applyPendingTouches(touches, in: db)
                }
            }
            consumeFlushedTouches(touches)
        } catch {
            if !(error is CancellationError) {
                DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "touchLRU.error", error: error)
            }
        }
    }

    private func removeStaleEntry(filename: String, dir: RawResourceDirectory, reason: String) async {
        guard database.isAvailable else { return }
        try? dir.remove(filename)
        do {
            try await database.transaction { db in
                try db.execute("DELETE FROM cached_images WHERE filename=?", [.text(filename)])
            }
        } catch {
            DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "selfHeal.deleteRowError",
                                  error: error, data: .object(["reason": .string(reason)]))
        }
    }

    private func deleteFilesOutsideTransaction(_ filenames: [String], event: String) {
        guard !filenames.isEmpty else { return }
        do {
            let dir = try ensureDirectory()
            for filename in Set(filenames) {
                do {
                    try dir.remove(filename)
                } catch {
                    DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: event, error: error)
                }
            }
        } catch {
            DebugRuntime.logError(.storage, sub: "artwork.byteCache", event: "\(event).dirError", error: error)
        }
    }
}

private struct ArtworkCacheScanComplete: Error {}

private struct ArtworkCachePruneOutcome: Sendable {
    let files: [String]
    let flushedTouches: Bool
}
