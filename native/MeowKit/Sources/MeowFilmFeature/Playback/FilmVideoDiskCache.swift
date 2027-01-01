import Foundation
import CryptoKit
import Darwin
import MeowStorage
import os

private final class InflightOperation<Value: Sendable> {
    var task: Task<Void, Never>?
    private var waiters: [UUID: CheckedContinuation<Value, Error>] = [:]
    private var finished = false

    func addWaiter(_ id: UUID, continuation: CheckedContinuation<Value, Error>) {
        if finished { continuation.resume(throwing: CancellationError()); return }
        waiters[id] = continuation
    }

    func finish(with result: Result<Value, Error>) {
        guard !finished else { return }
        finished = true
        let pending = Array(waiters.values)
        waiters.removeAll()
        for continuation in pending { continuation.resume(with: result) }
    }

    func cancelWaiter(_ id: UUID) -> Bool {
        guard let continuation = waiters.removeValue(forKey: id) else { return false }
        continuation.resume(throwing: CancellationError())
        if !finished && waiters.isEmpty { finished = true; task?.cancel(); return true }
        return false
    }
}

private enum InflightKey: Hashable { case block(String, Int), refresh(String) }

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
    public struct UpstreamExpiredError: Error, Sendable {}
    public enum UpstreamRefreshOutcome: Sendable, Equatable {
        case refreshed(URL, [String: String]), expired, transientFailure
    }
    public typealias UpstreamRefreshHandler = @Sendable () async -> UpstreamRefreshOutcome
    private struct CoverageState: Sendable { var blocks: [String: Set<Int>] = [:]; var tails: [String: Int] = [:]; var totals: [String: Int64] = [:]; var enabled = false; var expired: Set<String> = []; var observer: (@Sendable (String) -> Void)? }
    nonisolated private let coverageByEntity = OSAllocatedUnfairLock(initialState: CoverageState())
    public struct UpstreamStatusError: Error, Sendable {
        public let statusCode: Int
        public init(statusCode: Int) { self.statusCode = statusCode }
    }

    private struct BlockKey: Hashable, Sendable { let entityID: String; let index: Int }
    private struct EvictionCandidate: Sendable {
        let key: BlockKey
        let filename: String
        let length: Int64
        let lastAccess: Int64
    }
    private static let fileQueue = DispatchQueue(label: "meowfilm.film.cache.files", qos: .userInitiated, attributes: .concurrent)
    private let database: SQLiteDatabase
    private let directory: URL
    private let session: URLSession
    private let ownsSession: Bool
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
    private var prefetchTaskID: UUID?
    private var upstreamFailureStatuses: [String: Int] = [:]
    private var warmedEntities: Set<String> = []
    private var warmingEntities: [String: Task<Void, Error>] = [:]
    private var readingBlocks: [BlockKey: Int] = [:]
    private var lastTouches: [BlockKey: ContinuousClock.Instant] = [:]
    private var cachedStoredBytes: Int64? = nil
    private var loadingStoredBytes: Task<Void, Error>?
    private var evicting = false
    private var blockRemoval: (key: BlockKey, task: Task<Void, Error>)?
    private var inflightBlocks: [BlockKey: InflightOperation<Void>] = [:]
    private var inflightRefreshes: [String: InflightOperation<UpstreamRefreshOutcome>] = [:]
    private var refreshHandlers: [String: UpstreamRefreshHandler] = [:]
    private var onUpstreamSwapped: (@Sendable (Entity, URL, [String: String]) -> Void)?

    public init(database: SQLiteDatabase, directory: URL, limitMb: Int = 1024, session: URLSession? = nil) throws {
        guard (0...1_048_576).contains(limitMb) else { throw CacheError.invalidLimit }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 120
        self.database = database; self.directory = directory
        self.session = session ?? URLSession(configuration: configuration)
        self.ownsSession = session == nil
        self.limitBytes = Int64(limitMb) * 1_048_576
        coverageByEntity.withLock { $0.enabled = limitMb > 0 }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var excludedDirectory = directory; try excludedDirectory.setResourceValues(values)
    }

    public nonisolated var isEnabledSnapshot: Bool { coverageByEntity.withLock { $0.enabled } }
    public nonisolated func hasBlock(entityID: String, index: Int) -> Bool { coverageByEntity.withLock { $0.blocks[entityID]?.contains(index) == true } }
    public nonisolated func isTailCached(entityID: String) -> Bool { coverageByEntity.withLock { state in guard let blocks = state.blocks[entityID], let tail = state.tails[entityID] else { return false }; return blocks.contains(tail) } }
    public nonisolated func isUpstreamExpired(entityID: String) -> Bool { coverageByEntity.withLock { $0.expired.contains(entityID) } }
    public nonisolated func setCoverageObserver(_ handler: (@Sendable (String) -> Void)?) { coverageByEntity.withLock { $0.observer = handler } }
    public nonisolated func contiguousBufferedTime(entityID: String, position: Double, duration: Double) -> Double? {
        guard duration.isFinite, duration > 0, position.isFinite, position >= 0 else { return nil }
        return coverageByEntity.withLock { state in
            guard let blocks = state.blocks[entityID], !blocks.isEmpty else { return nil }
            guard let totalBytes = state.totals[entityID], totalBytes > 0 else { return nil }
            let bytesPerSecond = Double(totalBytes) / duration
            let currentBlock = max(0, Int(position * bytesPerSecond / Double(Self.blockSize)))
            guard blocks.contains(currentBlock) else { return nil }
            var last = currentBlock; while blocks.contains(last + 1) { last += 1 }
            let value = min(duration, Double(min(Int64(last + 1) * Int64(Self.blockSize), Int64.max)) / bytesPerSecond)
            return value.isFinite ? value : duration
        }
    }
    public func setUpstreamRefreshHandler(for entity: Entity, handler: @escaping UpstreamRefreshHandler) { setUpstreamRefreshHandler(forEntityID: entity.id, handler: handler) }
    public func setUpstreamRefreshHandler(forEntityID entityID: String, handler: @escaping UpstreamRefreshHandler) { refreshHandlers[entityID] = handler }
    public func removeUpstreamRefreshHandler(entityID: String) { refreshHandlers.removeValue(forKey: entityID) }
    public func setOnUpstreamSwapped(_ handler: (@Sendable (Entity, URL, [String: String]) -> Void)?) { onUpstreamSwapped = handler }
    private func warmCoverage(_ entity: Entity) async throws {
        if warmedEntities.contains(entity.id) { return }
        guard !closed, !clearing else { throw CacheError.closed }
        if let pending = warmingEntities[entity.id] { return try await pending.value }
        let task = Task {
            defer { self.warmingEntities.removeValue(forKey: entity.id) }
            if let removal = self.blockRemoval, removal.key.entityID == entity.id { try await removal.task.value }
            let indices = try await self.database.read { db in
                try db.query("SELECT block_index FROM film_video_cache_blocks WHERE entity_id=?", [.text(entity.id)]) { try $0.integer(0) }
            }
            self.coverageByEntity.withLock {
                $0.blocks[entity.id] = Set(indices)
                $0.tails[entity.id] = Int((entity.totalBytes - 1) / Int64(Self.blockSize))
                $0.totals[entity.id] = entity.totalBytes
            }
            self.warmedEntities.insert(entity.id)
        }
        warmingEntities[entity.id] = task
        try await task.value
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
        let entity = Entity(id: id, totalBytes: total, contentType: head.type, headSHA256: headHash, tailSHA256: tailHash)
        coverageByEntity.withLock { $0.expired.remove(id) }
        return entity
    }

    /// Returns the requested byte interval, filling absent 2 MiB blocks atomically.
    public func read(_ entity: Entity, url: URL, headers: [String: String] = [:], offset: Int64, length: Int) async throws -> Data {
        guard !closed, !clearing else { throw CacheError.closed }
        guard offset >= 0, length > 0, offset < entity.totalBytes else { return Data() }
        upstreamFailureStatuses.removeValue(forKey: entity.id)
        let end = offset + min(Int64(length), entity.totalBytes - offset) - 1
        activeReads += 1
        defer { finishRead() }
        guard limitBytes > 0 else { return try await Self.range(url, offset, end, headers, session).data }
        do {
            let first = Int(offset / Int64(Self.blockSize)), last = Int(end / Int64(Self.blockSize))
            try await warmCoverage(entity)
            var result = Data(); result.reserveCapacity(Int(end - offset + 1))
            for index in first...last {
                let key = BlockKey(entityID: entity.id, index: index)
                // A shared download can complete before this reader resumes; claim only a live block.
                repeat {
                    try await ensureBlock(entity, url: url, headers: headers, index: index)
                } while !hasBlock(entityID: entity.id, index: index) || blockRemoval?.key == key
                readingBlocks[key, default: 0] += 1
                defer {
                    let remaining = readingBlocks[key, default: 0] - 1
                    readingBlocks[key] = remaining == 0 ? nil : remaining
                }
                let file = directory.appendingPathComponent("\(entity.id)-\(index).block")
                let start = Int64(index) * Int64(Self.blockSize)
                let lower = max(offset, start)
                let upper = min(end, start + Int64(Self.blockSize) - 1)
                result.append(try await Self.readFile(file, offset: lower - start, length: Int(upper - lower + 1)))
                try await touch(key)
            }
            try await evictIfNeeded()
            return result
        } catch {
            if let status = error as? UpstreamStatusError { upstreamFailureStatuses[entity.id] = status.statusCode }
            throw error
        }
    }

    /// Associates a public route identity with the physical entity. A new entity replaces
    /// only that route mapping; blocks remain isolated by the fingerprinted entity id.
    public func bind(routeKey: String, to entity: Entity) async throws {
        guard !closed else { throw CacheError.closed }
        coverageByEntity.withLock { $0.expired.remove(entity.id) }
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
        try await warmCoverage(entity)
        let position = min(max(0, positionBytes), entity.totalBytes - 1)
        let center = Int(position / Int64(Self.blockSize))
        let budget = limitBytes
        let whole = budget > 0 && entity.totalBytes <= budget
        let sliding = budget > 0 && entity.totalBytes > budget
        let priorID = activeEntity?.id
        let priorCenter = activeCenterBlock
        let previous = prefetchTask
        if priorID == entity.id, priorCenter == center, previous?.isCancelled == false {
            activePosition = position
            return
        }
        let tail = Int((entity.totalBytes - 1) / Int64(Self.blockSize))
        let slidingBudget = max(0, budget - Int64(Self.blockSize * 4))
        let first = Int(max(0, position - slidingBudget / 4) / Int64(Self.blockSize))
        let last = Int(min(entity.totalBytes - 1, position + slidingBudget * 3 / 4) / Int64(Self.blockSize))
        let shouldKeepWholePrefetch = whole && priorID == entity.id && previous?.isCancelled == false &&
            (center <= (priorCenter ?? center) || hasBlock(entityID: entity.id, index: center))
        let restart = !shouldKeepWholePrefetch && (sliding || whole) && prefetchSources[entity.id] != nil
        activeEntity = entity; activePosition = position; activeCenterBlock = center
        windowBounds = sliding ? (entity.id, first, last) : (whole ? (entity.id, 0, tail) : nil)
        if restart { previous?.cancel(); await previous?.value }
        guard !closed, !clearing, activeEntity?.id == entity.id, activeCenterBlock == center, limitBytes == budget else { return }
        try await database.transaction { db in
            _ = try db.execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1")
            if sliding {
                _ = try db.execute("UPDATE film_video_cache_blocks SET pinned=1 WHERE entity_id=? AND (block_index=0 OR block_index=? OR block_index BETWEEN ? AND ?)", [.text(entity.id), .integer(tail), .integer(first), .integer(last)])
            } else if whole {
                _ = try db.execute("UPDATE film_video_cache_blocks SET pinned=1 WHERE entity_id=? AND block_index BETWEEN 0 AND ?", [.text(entity.id), .integer(tail)])
            }
        }
        guard !closed, !clearing, activeEntity?.id == entity.id, activeCenterBlock == center, limitBytes == budget else { return }
        if restart { prefetchTask = nil }
        if !shouldKeepWholePrefetch, restart, let (url, headers) = prefetchSources[entity.id] {
            let indices = whole ? Array(center...tail) + Array((0..<center).reversed()) : Array(center...last)
            let taskID = UUID()
            prefetchTaskID = taskID
            prefetchTask = Task { [weak self] in
                defer { Task { await self?.finishPrefetch(taskID) } }
                for index in indices {
                    guard !Task.isCancelled, (try? await self?.prefetch(entity, index: index, center: center, whole: whole)) == true else { return }
                }
            }
            _ = url; _ = headers
        }
        try await evictIfNeeded()
    }

    private var prefetchSources: [String: (URL, [String: String])] = [:]
    public func setUpstream(for entity: Entity, url: URL, headers: [String: String] = [:]) async {
        coverageByEntity.withLock { $0.expired.remove(entity.id) }
        prefetchSources[entity.id] = (url, headers)
        try? await warmCoverage(entity)
    }
    private func prefetch(_ entity: Entity, index: Int, center: Int, whole: Bool = false) async throws -> Bool {
        guard !closed, !clearing, activeEntity?.id == entity.id,
              (whole || activeCenterBlock == center), let (url, headers) = prefetchSources[entity.id] else { return false }
        activeReads += 1
        defer { finishRead() }
        try await ensureBlock(entity, url: url, headers: headers, index: index)
        try await evictIfNeeded()
        return true
    }

    private func finishPrefetch(_ taskID: UUID) {
        guard prefetchTaskID == taskID else { return }
        prefetchTask = nil
        prefetchTaskID = nil
    }

    public func pausePrefetch(entityID: String) async {
        guard activeEntity?.id == entityID else { return }
        let task = prefetchTask
        let taskID = prefetchTaskID
        task?.cancel()
        await task?.value
        if let taskID { finishPrefetch(taskID) }
    }

    public func resumePrefetchIfNeeded(entityID: String) async {
        guard let entity = activeEntity, entity.id == entityID else { return }
        try? await updatePlaybackWindow(for: entity, positionBytes: activePosition)
    }

    public func endPlayback(entityID: String? = nil) async throws {
        guard !closed, !clearing else { return }
        if let entityID, activeEntity?.id != entityID { return }
        let previous = prefetchTask
        previous?.cancel()
        activeEntity = nil
        activePosition = 0
        activeCenterBlock = nil
        windowBounds = nil
        prefetchTask = nil
        prefetchTaskID = nil
        await previous?.value
        guard !closed, !clearing, activeEntity == nil else { return }
        try await database.transaction { db in
            _ = try db.execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1")
        }
        if limitBytes > 0 { try await evictIfNeeded() }
    }

    public func updateLimit(megabytes: Int) async throws {
        guard !closed else { throw CacheError.closed }
        guard (0...1_048_576).contains(megabytes) else { throw CacheError.invalidLimit }
        limitBytes = Int64(megabytes) * 1_048_576
        let enabled = limitBytes > 0
        coverageByEntity.withLock { $0.enabled = enabled }
        if limitBytes == 0 { prefetchTask?.cancel(); await prefetchTask?.value; prefetchTask = nil; prefetchTaskID = nil }
        activeCenterBlock = nil
        if let entity = activeEntity {
            try await updatePlaybackWindow(for: entity, positionBytes: activePosition)
            return
        }
        try await database.transaction { db in
            _ = try db.execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1")
        }
        if limitBytes > 0 { try await evictIfNeeded() }
    }
    public func clear() async throws {
        guard !closed else { throw CacheError.closed }
        clearing = true
        prefetchTask?.cancel()
        let operationTasks = cancelInflightOperations()
        activeEntity = nil
        activeCenterBlock = nil
        windowBounds = nil
        await prefetchTask?.value
        prefetchTask = nil
        prefetchTaskID = nil
        for task in operationTasks { await task.value }
        await waitForReads()
        for task in Array(warmingEntities.values) { _ = try? await task.value }
        defer { clearing = false }
        try await database.transaction { db in
            _ = try db.execute("DELETE FROM film_video_route_entities")
            _ = try db.execute("DELETE FROM film_video_cache_entities")
        }
        cachedStoredBytes = 0
        warmedEntities.removeAll(); lastTouches.removeAll()
        coverageByEntity.withLock { $0.blocks.removeAll(); $0.tails.removeAll(); $0.totals.removeAll(); $0.expired.removeAll() }
        let directory = directory
        try await Self.fileIO {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in files where file.pathExtension == "block" { try FileManager.default.removeItem(at: file) }
        }
        prefetchSources.removeAll(); refreshHandlers.removeAll(); upstreamFailureStatuses.removeAll()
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
        let operationTasks = cancelInflightOperations()
        await prefetchTask?.value
        for task in operationTasks { await task.value }
        await waitForReads()
        for task in Array(warmingEntities.values) { _ = try? await task.value }
        if ownsSession { session.invalidateAndCancel() }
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
        try Task.checkCancellation()
        guard !closed, !clearing else { throw CacheError.closed }
        let key = BlockKey(entityID: entity.id, index: index)
        if let removal = blockRemoval, removal.key == key {
            try await removal.task.value
            try Task.checkCancellation()
        }
        guard !closed, !clearing else { throw CacheError.closed }
        if hasBlock(entityID: entity.id, index: index) { return }
        if isUpstreamExpired(entityID: entity.id) { throw UpstreamExpiredError() }
        let operation: InflightOperation<Void>
        if let existing = inflightBlocks[key] {
            operation = existing
        } else {
            operation = InflightOperation<Void>()
            inflightBlocks[key] = operation
            operation.task = Task { [weak self, weak operation] in
                guard let self, let operation else { return }
                do {
                    try await self.downloadBlock(entity, url: url, headers: headers, index: index)
                    await self.finishBlockOperation(key, operation: operation, result: .success(()))
                } catch {
                    await self.finishBlockOperation(key, operation: operation, result: .failure(error))
                }
            }
        }
        try await awaitOperation(operation, key: .block(entity.id, index))
    }

    private func finishBlockOperation(_ key: BlockKey, operation: InflightOperation<Void>, result: Result<Void, Error>) {
        operation.finish(with: result)
        if inflightBlocks[key] === operation { inflightBlocks.removeValue(forKey: key) }
    }

    private func finishRefreshOperation(_ entityID: String, operation: InflightOperation<UpstreamRefreshOutcome>, result: Result<UpstreamRefreshOutcome, Error>) {
        operation.finish(with: result)
        if inflightRefreshes[entityID] === operation { inflightRefreshes.removeValue(forKey: entityID) }
    }

    private func awaitOperation<Value: Sendable>(_ operation: InflightOperation<Value>, key: InflightKey) async throws -> Value {
        try Task.checkCancellation()
        guard !closed, !clearing else { throw CacheError.closed }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in operation.addWaiter(waiterID, continuation: continuation) }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID, operation: operation, key: key) }
        }
    }

    private func cancelWaiter<Value: Sendable>(_ id: UUID, operation: InflightOperation<Value>, key: InflightKey) {
        guard operation.cancelWaiter(id) else { return }
        switch key {
        case .block(let entityID, let index):
            let block = BlockKey(entityID: entityID, index: index)
            if inflightBlocks[block] === operation { inflightBlocks.removeValue(forKey: block) }
        case .refresh(let entityID):
            if inflightRefreshes[entityID] === operation { inflightRefreshes.removeValue(forKey: entityID) }
        }
    }

    private func cancelInflightOperations() -> [Task<Void, Never>] {
        let blockOperations = Array(inflightBlocks.values)
        let refreshOperations = Array(inflightRefreshes.values)
        inflightBlocks.removeAll()
        inflightRefreshes.removeAll()
        for operation in blockOperations {
            operation.task?.cancel()
            operation.finish(with: Result<Void, Error>.failure(CancellationError()))
        }
        for operation in refreshOperations {
            operation.task?.cancel()
            operation.finish(with: Result<UpstreamRefreshOutcome, Error>.failure(CancellationError()))
        }
        return blockOperations.compactMap { $0.task } + refreshOperations.compactMap { $0.task }
    }

    private func downloadBlock(_ entity: Entity, url: URL, headers: [String: String], index: Int) async throws {
        let name = "\(entity.id)-\(index).block"
        let target = directory.appendingPathComponent(name)
        let start = Int64(index * Self.blockSize), end = min(entity.totalBytes - 1, start + Int64(Self.blockSize) - 1)
        let response: RangeResult
        do {
            response = try await Self.range(url, start, end, headers, session)
        } catch {
            guard let status = error as? UpstreamStatusError else { throw error }
            if let replacement = prefetchSources[entity.id], (replacement.0 != url || replacement.1 != headers) {
                do { response = try await Self.range(replacement.0, start, end, replacement.1, session) }
                catch is UpstreamStatusError {
                    switch await refreshUpstream(entity) {
                    case .transientFailure: throw status
                    case .expired:
                        coverageByEntity.withLock { $0.expired.insert(entity.id) }
                        throw UpstreamExpiredError()
                    case .refreshed(let refreshedURL, let refreshedHeaders):
                        do { response = try await Self.range(refreshedURL, start, end, refreshedHeaders, session) }
                        catch is UpstreamStatusError {
                            coverageByEntity.withLock { $0.expired.insert(entity.id) }
                            throw UpstreamExpiredError()
                        }
                    }
                }
            } else {
                switch await refreshUpstream(entity) {
                case .transientFailure: throw status
                case .expired:
                    coverageByEntity.withLock { $0.expired.insert(entity.id) }
                    throw UpstreamExpiredError()
                case .refreshed(let refreshedURL, let refreshedHeaders):
                    do { response = try await Self.range(refreshedURL, start, end, refreshedHeaders, session) }
                    catch is UpstreamStatusError {
                        coverageByEntity.withLock { $0.expired.insert(entity.id) }
                        throw UpstreamExpiredError()
                    }
                }
            }
        }
        try Task.checkCancellation()
        try await loadStoredBytes()
        let temp = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        try await Self.fileIO {
            defer { try? FileManager.default.removeItem(at: temp) }
            try response.data.write(to: temp)
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            var excludedTemp = temp; try excludedTemp.setResourceValues(values)
            guard Darwin.rename(temp.path, target.path) == 0 else { throw Self.fileError() }
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let bounds = windowBounds
        let shouldPin = bounds.map { $0.entityID == entity.id && (index == 0 || Int64(index) * Int64(Self.blockSize) + Int64(response.data.count) >= entity.totalBytes || (index >= $0.first && index <= $0.last)) } ?? false
        let inserted = try await database.transaction { db in
            _ = try db.execute("INSERT INTO film_video_cache_entities(entity_id,total_bytes,block_size_bytes,head_sha256,tail_sha256,content_type,stored_bytes,created_at_ms,last_accessed_at_ms) VALUES(?,?,?,?,?,?,0,?,?) ON CONFLICT(entity_id) DO NOTHING", [.text(entity.id), .integer(entity.totalBytes), .integer(Self.blockSize), .text(entity.headSHA256), .text(entity.tailSHA256), .text(entity.contentType), .integer(now), .integer(now)])
            let inserted = try db.execute("INSERT OR IGNORE INTO film_video_cache_blocks(entity_id,block_index,filename,byte_length,pinned,last_accessed_at_ms) VALUES(?,?,?,?,?,?)", [.text(entity.id), .integer(index), .text(name), .integer(response.data.count), .bool(shouldPin), .integer(now)])
            if inserted > 0 { _ = try db.execute("UPDATE film_video_cache_entities SET stored_bytes=stored_bytes+?,last_accessed_at_ms=? WHERE entity_id=?", [.integer(response.data.count), .integer(now), .text(entity.id)]) }
            return inserted
        }
        if inserted > 0 { cachedStoredBytes! += Int64(response.data.count) }
        lastTouches[BlockKey(entityID: entity.id, index: index)] = .now
        coverageByEntity.withLock { state in state.blocks[entity.id, default: []].insert(index); state.tails[entity.id] = Int((entity.totalBytes - 1) / Int64(Self.blockSize)); state.totals[entity.id] = entity.totalBytes; state.observer?(entity.id) }
    }
    private func isCancellationError(_ error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
    private func performRefresh(_ entity: Entity, handler: UpstreamRefreshHandler) async -> UpstreamRefreshOutcome {
        switch await handler() {
        case .expired: return .expired
        case .transientFailure: return .transientFailure
        case .refreshed(let replacementURL, let replacementHeaders):
            do {
                let identified = try await identify(replacementURL, headers: replacementHeaders)
                guard identified.id == entity.id, identified.totalBytes == entity.totalBytes else { return .expired }
                prefetchSources[entity.id] = (replacementURL, replacementHeaders)
                coverageByEntity.withLock { $0.expired.remove(entity.id) }
                onUpstreamSwapped?(entity, replacementURL, replacementHeaders)
                return .refreshed(replacementURL, replacementHeaders)
            } catch is UpstreamStatusError { return .expired }
            catch { return .transientFailure }
        }
    }

    private func refreshUpstream(_ entity: Entity) async -> UpstreamRefreshOutcome {
        if Task.isCancelled { return .transientFailure }
        guard !closed, !clearing else { return .transientFailure }
        let operation: InflightOperation<UpstreamRefreshOutcome>
        if let existing = inflightRefreshes[entity.id] {
            operation = existing
        } else {
            guard let handler = refreshHandlers[entity.id] else { return .expired }
            operation = InflightOperation<UpstreamRefreshOutcome>()
            inflightRefreshes[entity.id] = operation
            operation.task = Task { [weak self, weak operation] in
                guard let self, let operation else { return }
                let outcome = await self.performRefresh(entity, handler: handler)
                await self.finishRefreshOperation(entity.id, operation: operation, result: .success(outcome))
            }
        }
        do { return try await awaitOperation(operation, key: .refresh(entity.id)) }
        catch { return .transientFailure }
    }
    private func touch(_ key: BlockKey) async throws {
        let instant = ContinuousClock.now
        if let last = lastTouches[key], last.duration(to: instant) < .seconds(30) { return }
        lastTouches[key] = instant
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        do {
            try await database.transaction { db in
                _ = try db.execute("UPDATE film_video_cache_blocks SET last_accessed_at_ms=? WHERE entity_id=? AND block_index=?", [.integer(now), .text(key.entityID), .integer(key.index)])
                _ = try db.execute("UPDATE film_video_cache_entities SET last_accessed_at_ms=? WHERE entity_id=?", [.integer(now), .text(key.entityID)])
            }
        } catch {
            if lastTouches[key] == instant { lastTouches.removeValue(forKey: key) }
            throw error
        }
    }

    private func loadStoredBytes() async throws {
        guard cachedStoredBytes == nil else { return }
        if let loadingStoredBytes { return try await loadingStoredBytes.value }
        let task = Task {
            defer { self.loadingStoredBytes = nil }
            self.cachedStoredBytes = try await self.database.read { db in
                try db.queryOne("SELECT COALESCE(SUM(stored_bytes), 0) FROM film_video_cache_entities") { try $0.int64(0) }!
            }
        }
        loadingStoredBytes = task
        try await task.value
    }

    private func evictIfNeeded() async throws {
        guard !evicting, !closed, !clearing, limitBytes > 0 else { return }
        activeReads += 1
        defer { finishRead() }
        try await loadStoredBytes()
        guard cachedStoredBytes! > limitBytes, !evicting, !closed, !clearing else { return }
        try await evict()
    }

    private func evict() async throws {
        evicting = true
        defer { evicting = false }
        var cursor: EvictionCandidate?
        while !closed, !clearing, limitBytes > 0, cachedStoredBytes! > limitBytes {
            let after = cursor
            let rows = try await database.read { db in
                let boundary = after == nil ? "" : " AND (last_accessed_at_ms,entity_id,block_index) > (?,?,?)"
                let parameters: [SQLiteValue] = after.map { [.integer($0.lastAccess), .text($0.key.entityID), .integer($0.key.index)] } ?? []
                return try db.query("SELECT entity_id,block_index,filename,byte_length,last_accessed_at_ms FROM film_video_cache_blocks WHERE pinned=0\(boundary) ORDER BY last_accessed_at_ms,entity_id,block_index LIMIT 64", parameters) { c in
                    EvictionCandidate(key: BlockKey(entityID: try c.text(0), index: try c.integer(1)),
                                      filename: try c.text(2), length: try c.int64(3), lastAccess: try c.int64(4))
                }
            }
            guard let last = rows.last else { return }
            cursor = last
            for candidate in rows {
                let key = candidate.key
                if let warming = warmingEntities[key.entityID] { try await warming.value }
                guard !closed, !clearing, limitBytes > 0, cachedStoredBytes! > limitBytes else { return }
                guard readingBlocks[key] == nil, inflightBlocks[key] == nil else { continue }
                let task = Task {
                    defer { self.blockRemoval = nil }
                    try await self.removeBlock(candidate)
                }
                blockRemoval = (key, task)
                try await task.value
            }
        }
    }

    private func removeBlock(_ candidate: EvictionCandidate) async throws {
        let key = candidate.key, length = candidate.length
        let deleted = try await database.transaction { db in
            guard try db.execute("DELETE FROM film_video_cache_blocks WHERE entity_id=? AND block_index=? AND pinned=0 AND last_accessed_at_ms=?", [.text(key.entityID), .integer(key.index), .integer(candidate.lastAccess)]) > 0 else { return false }
            _ = try db.execute("UPDATE film_video_cache_entities SET stored_bytes=stored_bytes-? WHERE entity_id=?", [.integer(length), .text(key.entityID)])
            _ = try db.execute("DELETE FROM film_video_cache_entities WHERE entity_id=? AND stored_bytes=0 AND NOT EXISTS (SELECT 1 FROM film_video_cache_blocks WHERE entity_id=?)", [.text(key.entityID), .text(key.entityID)])
            return true
        }
        guard deleted else { return }
        cachedStoredBytes! -= length
        if activeEntity?.id == key.entityID, activeCenterBlock == key.index { activeCenterBlock = nil }
        lastTouches.removeValue(forKey: key)
        coverageByEntity.withLock { state in state.blocks[key.entityID]?.remove(key.index); state.observer?(key.entityID) }
        let file = directory.appendingPathComponent(candidate.filename)
        try await Self.fileIO {
            guard Darwin.unlink(file.path) == 0 || errno == ENOENT else { throw Self.fileError() }
        }
    }

    private nonisolated static func fileIO<T: Sendable>(_ action: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            fileQueue.async { continuation.resume(with: Result(catching: action)) }
        }
    }

    private nonisolated static func readFile(_ file: URL, offset: Int64, length: Int) async throws -> Data {
        try await fileIO {
            let fd = Darwin.open(file.path, O_RDONLY)
            guard fd >= 0 else { throw fileError() }
            defer { _ = Darwin.close(fd) }
            var data = Data(count: length)
            try data.withUnsafeMutableBytes { buffer in
                let bytes = buffer.baseAddress!
                var read = 0
                while read < length {
                    let count = Darwin.pread(fd, bytes.advanced(by: read), length - read, off_t(offset + Int64(read)))
                    if count < 0, errno == EINTR { continue }
                    guard count >= 0 else { throw fileError() }
                    guard count > 0 else { throw CacheError.incompleteBlock }
                    read += count
                }
            }
            return data
        }
    }

    private nonisolated static func fileError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    private enum CacheError: Error { case rangeUnsupported, closed, invalidLimit, incompleteBlock }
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
