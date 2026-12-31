import Foundation
import CryptoKit
import Darwin
import MeowStorage

/// A process-owned, SQLite-indexed cache for range-addressable film files.
/// It is deliberately independent of the runtime and can outlive a runtime session.
public actor FilmVideoDiskCache {
    public static let blockSize = 2 * 1024 * 1024
    public struct Entity: Sendable, Equatable {
        public let id: String
        public let totalBytes: Int64
        public let contentType: String
        public let headSHA256: String
        public let tailSHA256: String
        public init(id: String, totalBytes: Int64, contentType: String, headSHA256: String, tailSHA256: String) {
            self.id = id; self.totalBytes = totalBytes; self.contentType = contentType
            self.headSHA256 = headSHA256; self.tailSHA256 = tailSHA256
        }
    }
    public struct Statistics: Sendable, Equatable {
        public let limitBytes: Int64
        public let storedBytes: Int64
        public let entities: Int
        public let blocks: Int
    }
    public struct UpstreamStatusError: Error, Sendable {
        public let statusCode: Int
        public init(statusCode: Int) { self.statusCode = statusCode }
    }

    private let database: SQLiteDatabase
    private let directory: URL
    private let session: URLSession
    private var limitBytes: Int64
    private var closed = false
    private var clearing = false
    private var activeReads = 0
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private var windowBounds: (entityID: String, first: Int, last: Int)?
    private var activeEntity: Entity?
    private var activePosition: Int64 = 0
    private var activeCenterBlock: Int?
    private var prefetchTask: Task<Void, Never>?
    private var upstreamFailureStatuses: [String: Int] = [:]

    public init(database: SQLiteDatabase, directory: URL, limitMb: Int = 1024, session: URLSession = .shared) throws {
        guard (0...1_048_576).contains(limitMb) else { throw CacheError.invalidLimit }
        self.database = database; self.directory = directory; self.session = session
        self.limitBytes = Int64(limitMb) * 1_048_576
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var excludedDirectory = directory; try excludedDirectory.setResourceValues(values)
    }

    /// Fingerprint a byte-range resource using its length and the first/last 64 KiB.
    public func identify(_ url: URL, headers: [String: String] = [:]) async throws -> Entity {
        let head = try await Self.range(url, 0, 65_535, headers, session)
        guard let total = head.total, total > 0 else { throw CacheError.rangeUnsupported }
        let tailStart = max(0, total - 65_536)
        let tail = try await Self.range(url, tailStart, total - 1, headers, session)
        let headHash = SHA256.hash(data: head.data).map { String(format: "%02x", $0) }.joined()
        let tailHash = SHA256.hash(data: tail.data).map { String(format: "%02x", $0) }.joined()
        let fingerprint = "v1:\(total):\(headHash):\(tailHash)"
        let id = SHA256.hash(data: Data(fingerprint.utf8)).map { String(format: "%02x", $0) }.joined()
        return Entity(id: id, totalBytes: total, contentType: head.type, headSHA256: headHash, tailSHA256: tailHash)
    }

    /// Returns the requested byte interval, filling absent 2 MiB blocks atomically.
    public func read(_ entity: Entity, url: URL, headers: [String: String] = [:], offset: Int64, length: Int) async throws -> Data {
        guard !closed, !clearing else { throw CacheError.closed }
        guard offset >= 0, length > 0, offset < entity.totalBytes else { return Data() }
        upstreamFailureStatuses.removeValue(forKey: entity.id)
        let end = offset + min(Int64(length), entity.totalBytes - offset) - 1
        guard limitBytes > 0 else { return try await Self.range(url, offset, end, headers, session).data }
        activeReads += 1
        do {
        let first = Int(offset / Int64(Self.blockSize)), last = Int(end / Int64(Self.blockSize))
        for index in first...last { try await ensureBlock(entity, url: url, headers: headers, index: index) }
        var result = Data(); result.reserveCapacity(Int(end - offset + 1))
        for index in first...last {
            let file = directory.appendingPathComponent("\(entity.id)-\(index).block")
            let block = try Data(contentsOf: file)
            let blockStart = Int64(index * Self.blockSize)
            let lo = Int(max(offset, blockStart) - blockStart)
            let hi = Int(min(end, blockStart + Int64(block.count) - 1) - blockStart) + 1
            result.append(block[lo..<hi])
            try await touch(entity, index: index)
        }
        finishRead()
        return result
        } catch {
            if let status = error as? UpstreamStatusError { upstreamFailureStatuses[entity.id] = status.statusCode }
            finishRead()
            throw error
        }
    }

    /// Associates a public route identity with the physical entity. A new entity replaces
    /// only that route mapping; blocks remain isolated by the fingerprinted entity id.
    public func bind(routeKey: String, to entity: Entity) async throws {
        guard !closed else { throw CacheError.closed }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try await database.transaction { db in
            _ = try db.execute("INSERT INTO film_video_cache_entities(entity_id,total_bytes,block_size_bytes,head_sha256,tail_sha256,content_type,stored_bytes,created_at_ms,last_accessed_at_ms) VALUES(?,?,?,?,?,?,0,?,?) ON CONFLICT(entity_id) DO NOTHING", [.text(entity.id), .integer(entity.totalBytes), .integer(Self.blockSize), .text(entity.headSHA256), .text(entity.tailSHA256), .text(entity.contentType), .integer(now), .integer(now)])
            _ = try db.execute("INSERT INTO film_video_route_entities(route_key,entity_id,updated_at_ms) VALUES(?,?,?) ON CONFLICT(route_key) DO UPDATE SET entity_id=excluded.entity_id,updated_at_ms=excluded.updated_at_ms", [.text(routeKey), .text(entity.id), .integer(now)])
        }
    }

    public func entity(forRouteKey routeKey: String) async throws -> Entity? {
        try await database.read { db in
            try db.queryOne("SELECT e.entity_id,e.total_bytes,e.content_type,e.head_sha256,e.tail_sha256 FROM film_video_route_entities r JOIN film_video_cache_entities e ON e.entity_id=r.entity_id WHERE r.route_key=?", [.text(routeKey)]) { c in
                Entity(id: try c.text(0), totalBytes: try c.int64(1), contentType: try c.text(2), headSHA256: try c.text(3), tailSHA256: try c.text(4))
            }
        }
    }

    public func failureStatus(forRouteKey routeKey: String) async throws -> Int? {
        guard let entity = try await entity(forRouteKey: routeKey) else { return nil }
        return upstreamFailureStatuses.removeValue(forKey: entity.id)
    }

    /// Sets the active byte position and sliding retention window. For files larger than
    /// the budget, 25% of capacity trails playback and 75% leads it; entity head/tail remain pinned.
    public func updatePlaybackWindow(for entity: Entity, positionBytes: Int64) async throws {
        guard !closed, !clearing else { throw CacheError.closed }
        let position = min(max(0, positionBytes), entity.totalBytes - 1)
        let center = Int(position / Int64(Self.blockSize))
        let budget = limitBytes
        let sliding = budget > 0 && entity.totalBytes > budget
        if activeEntity?.id == entity.id, activeCenterBlock != nil {
            if !sliding {
                // Small files share the global LRU; no pin changes as playback advances.
                activePosition = position
                activeCenterBlock = center
                return
            }
            if activeCenterBlock == center, prefetchTask?.isCancelled == false { return }
        }

        activeEntity = entity
        activePosition = position
        activeCenterBlock = center
        let previous = prefetchTask
        let blockSize = Int64(Self.blockSize)
        let tail = Int((entity.totalBytes - 1) / blockSize)
        let slidingBudget = max(0, budget - blockSize * 4)
        let first = Int(max(0, position - slidingBudget / 4) / blockSize)
        let last = Int(min(entity.totalBytes - 1, position + slidingBudget * 3 / 4) / blockSize)
        windowBounds = sliding ? (entity.id, first, last) : nil
        do {
            try await database.transaction { db in
                _ = try db.execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1")
                if sliding {
                    _ = try db.execute("UPDATE film_video_cache_blocks SET pinned=1 WHERE entity_id=? AND (block_index=0 OR block_index=? OR (block_index BETWEEN ? AND ?))", [.text(entity.id), .integer(tail), .integer(first), .integer(last)])
                }
            }
        } catch {
            if activeEntity?.id == entity.id, limitBytes == budget, prefetchTask == previous,
               !sliding || activeCenterBlock == center { activeCenterBlock = nil }
            throw error
        }
        guard !closed, !clearing, activeEntity?.id == entity.id, limitBytes == budget,
              prefetchTask == previous, !sliding || activeCenterBlock == center else { return }
        prefetchTask = nil
        guard limitBytes > 0 else { return }
        if sliding, prefetchSources[entity.id] != nil {
            prefetchTask = Task { [weak self] in
                for index in center...last {
                    guard (try? await self?.prefetch(entity, index: index, center: center)) == true else { return }
                }
            }
        }
        try await evict()
    }

    private var prefetchSources: [String: (URL, [String: String])] = [:]
    public func setUpstream(for entity: Entity, url: URL, headers: [String: String] = [:]) {
        prefetchSources[entity.id] = (url, headers)
    }
    private func prefetch(_ entity: Entity, index: Int, center: Int) async throws -> Bool {
        guard !closed, !clearing, activeEntity?.id == entity.id, activeCenterBlock == center,
              let (url, headers) = prefetchSources[entity.id] else { return false }
        activeReads += 1
        defer { finishRead() }
        try await ensureBlock(entity, url: url, headers: headers, index: index)
        return true
    }

    public func endPlayback(entityID: String? = nil) async throws {
        guard !closed, !clearing else { return }
        if let entityID, activeEntity?.id != entityID { return }
        activeEntity = nil
        activePosition = 0
        activeCenterBlock = nil
        windowBounds = nil
        prefetchTask = nil
        guard !closed, !clearing, activeEntity == nil else { return }
        try await database.transaction { db in
            _ = try db.execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1")
        }
        if limitBytes > 0 { try await evict() }
    }

    public func updateLimit(megabytes: Int) async throws {
        guard !closed else { throw CacheError.closed }
        guard (0...1_048_576).contains(megabytes) else { throw CacheError.invalidLimit }
        limitBytes = Int64(megabytes) * 1_048_576
        activeCenterBlock = nil
        if let entity = activeEntity {
            try await updatePlaybackWindow(for: entity, positionBytes: activePosition)
            return
        }
        try await database.transaction { db in
            _ = try db.execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1")
        }
        if limitBytes > 0 { try await evict() }
    }
    public func clear() async throws {
        guard !closed else { throw CacheError.closed }
        clearing = true
        activeEntity = nil
        activeCenterBlock = nil
        windowBounds = nil
        prefetchTask?.cancel()
        await prefetchTask?.value
        prefetchTask = nil
        await waitForReads()
        defer { clearing = false }
        try await database.transaction { db in
            _ = try db.execute("DELETE FROM film_video_route_entities")
            _ = try db.execute("DELETE FROM film_video_cache_entities")
        }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "block" { try FileManager.default.removeItem(at: file) }
    }
    public func statistics() async throws -> Statistics {
        let rows = try await database.read { db in try db.queryOne("SELECT COALESCE(SUM(stored_bytes),0), count(*), (SELECT count(*) FROM film_video_cache_blocks) FROM film_video_cache_entities") { c in
            (try c.int64(0), try c.integer(1), try c.integer(2))
        }!
        }
        return Statistics(limitBytes: limitBytes, storedBytes: rows.0, entities: rows.1, blocks: rows.2)
    }
    /// Waits for actor-serialized cache writes to finish before the owning database closes.
    public func close() async {
        closed = true
        prefetchTask?.cancel()
        await prefetchTask?.value
        await waitForReads()
    }
    private func waitForReads() async {
        if activeReads > 0 {
            await withCheckedContinuation { closeWaiters.append($0) }
        }
    }
    private func finishRead() {
        activeReads -= 1
        if activeReads == 0 { let waiters = closeWaiters; closeWaiters.removeAll(); waiters.forEach { $0.resume() } }
    }

    private func ensureBlock(_ entity: Entity, url: URL, headers: [String: String], index: Int) async throws {
        let name = "\(entity.id)-\(index).block"
        let target = directory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: target.path) {
            try await touch(entity, index: index)
            return
        }
        let start = Int64(index * Self.blockSize), end = min(entity.totalBytes - 1, start + Int64(Self.blockSize) - 1)
        let response = try await Self.range(url, start, end, headers, session)
        try Task.checkCancellation()
        let temp = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        try response.data.write(to: temp, options: .atomic)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var excludedTemp = temp; try excludedTemp.setResourceValues(values)
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: temp); return }
        try FileManager.default.moveItem(at: temp, to: target)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let bounds = windowBounds
        let shouldPin = bounds.map { $0.entityID == entity.id && (index == 0 || Int64(index) * Int64(Self.blockSize) + Int64(response.data.count) >= entity.totalBytes || (index >= $0.first && index <= $0.last)) } ?? false
        try await database.transaction { db in
            _ = try db.execute("INSERT INTO film_video_cache_entities(entity_id,total_bytes,block_size_bytes,head_sha256,tail_sha256,content_type,stored_bytes,created_at_ms,last_accessed_at_ms) VALUES(?,?,?,?,?,?,0,?,?) ON CONFLICT(entity_id) DO NOTHING", [.text(entity.id), .integer(entity.totalBytes), .integer(Self.blockSize), .text(entity.headSHA256), .text(entity.tailSHA256), .text(entity.contentType), .integer(now), .integer(now)])
            let inserted = try db.execute("INSERT OR IGNORE INTO film_video_cache_blocks(entity_id,block_index,filename,byte_length,pinned,last_accessed_at_ms) VALUES(?,?,?,?,?,?)", [.text(entity.id), .integer(index), .text(name), .integer(response.data.count), .bool(shouldPin), .integer(now)])
            if inserted > 0 { _ = try db.execute("UPDATE film_video_cache_entities SET stored_bytes=stored_bytes+?,last_accessed_at_ms=? WHERE entity_id=?", [.integer(response.data.count), .integer(now), .text(entity.id)]) }
        }
        try await evict()
    }
    private func touch(_ entity: Entity, index: Int) async throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try await database.transaction { db in
            _ = try db.execute("UPDATE film_video_cache_blocks SET last_accessed_at_ms=? WHERE entity_id=? AND block_index=?", [.integer(now), .text(entity.id), .integer(index)])
            _ = try db.execute("UPDATE film_video_cache_entities SET last_accessed_at_ms=? WHERE entity_id=?", [.integer(now), .text(entity.id)])
        }
    }
    private func evict() async throws {
        while try await statistics().storedBytes > limitBytes {
            guard let row = try await database.read({ db in try db.queryOne("SELECT entity_id,block_index,filename,byte_length FROM film_video_cache_blocks WHERE pinned=0 ORDER BY last_accessed_at_ms,entity_id,block_index LIMIT 1", map: { c in (try c.text(0), try c.integer(1), try c.text(2), try c.int64(3)) }) }) else { return }
            if activeEntity?.id == row.0, activeCenterBlock == row.1 { activeCenterBlock = nil }
            let file = directory.appendingPathComponent(row.2)
            do { try FileManager.default.removeItem(at: file) }
            catch {
                let failure = error as NSError
                guard (failure.domain == NSCocoaErrorDomain && failure.code == NSFileNoSuchFileError) ||
                      (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT)) else { throw error }
            }
            try await database.transaction { db in
                guard try db.execute("DELETE FROM film_video_cache_blocks WHERE entity_id=? AND block_index=?", [.text(row.0), .integer(row.1)]) > 0 else { return }
                _ = try db.execute("UPDATE film_video_cache_entities SET stored_bytes=stored_bytes-? WHERE entity_id=?", [.integer(row.3), .text(row.0)])
                _ = try db.execute("DELETE FROM film_video_cache_entities WHERE entity_id=? AND stored_bytes=0 AND NOT EXISTS (SELECT 1 FROM film_video_cache_blocks WHERE entity_id=?)", [.text(row.0), .text(row.0)])
            }
        }
    }
    private enum CacheError: Error { case rangeUnsupported, closed, invalidLimit }
    private struct RangeResult { let data: Data; let total: Int64?; let type: String }
    private static func range(_ url: URL, _ start: Int64, _ end: Int64, _ headers: [String: String], _ session: URLSession) async throws -> RangeResult {
        var request = URLRequest(url: url); request.httpMethod = "GET"; request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CacheError.rangeUnsupported }
        if [401, 403, 410].contains(http.statusCode) { throw UpstreamStatusError(statusCode: http.statusCode) }
        guard http.statusCode == 206 else { throw CacheError.rangeUnsupported }
        let contentRange = http.value(forHTTPHeaderField: "Content-Range")
        guard let parts = contentRange?.split(separator: " ").last?.split(separator: "/"), parts.count == 2,
              let total = Int64(parts[1]) else { throw CacheError.rangeUnsupported }
        let interval = parts[0].split(separator: "-")
        guard interval.count == 2,
              let actualStart = Int64(interval[0]), let actualEnd = Int64(interval[1]), actualStart == start,
              actualEnd == min(end, total - 1), Int64(data.count) == actualEnd - actualStart + 1 else { throw CacheError.rangeUnsupported }
        return RangeResult(data: data, total: total, type: http.value(forHTTPHeaderField: "Content-Type") ?? "")
    }
}
