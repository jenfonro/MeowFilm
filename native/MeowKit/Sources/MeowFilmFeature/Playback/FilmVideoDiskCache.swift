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

private enum InflightKey: Hashable { case block(String, Int), refresh(String), standby(String) }

public struct FastStartAdmission: Sendable, Equatable {
    public let startBlock: Int
    public let completeToTail: Bool
    public let contiguousBytes: Int64
    public let isFullyCached: Bool

    public static let MiB: Int64 = 1_048_576
    public static let GiB: Int64 = 1_073_741_824

    public static func evaluate(totalBytes: Int64, blockSizeBytes: Int64, cachedBlocks: Set<Int>,
                                blockLengths: [Int: Int64] = [:],
                                headFileExists: Bool, tailFileExists: Bool,
                                historyPosition: Double?, historyDuration: Double?,
                                ended: Bool, allCachedFilesExist: Bool = true) -> FastStartAdmission? {
        guard totalBytes > 0, blockSizeBytes > 0, cachedBlocks.contains(0), headFileExists,
              let tail = Int(exactly: (totalBytes - 1) / blockSizeBytes),
              cachedBlocks.contains(tail), tailFileExists else { return nil }
        let start: Int
        if ended {
            start = 0
        } else if let pos = historyPosition, let dur = historyDuration,
                  pos.isFinite, dur.isFinite, pos > 0, dur > 0 {
            let ratio = min(1.0, max(0.0, pos / dur))
            let rawStartByte = floor(ratio * Double(totalBytes))
            let startByte = min(totalBytes - 1, max(0, Int64(rawStartByte)))
            start = min(tail, max(0, Int(startByte / blockSizeBytes)))
        } else {
            start = 0
        }
        var index = start
        var contiguousBytes: Int64 = 0
        while index <= tail && cachedBlocks.contains(index) {
            if let recorded = blockLengths[index], recorded > 0 {
                contiguousBytes += recorded
            } else {
                let blockStart = Int64(index) * blockSizeBytes
                contiguousBytes += min(blockSizeBytes, totalBytes - blockStart)
            }
            index += 1
        }
        let completeToTail = index > tail
        if completeToTail {
            return FastStartAdmission(startBlock: start, completeToTail: true, contiguousBytes: contiguousBytes, isFullyCached: allCachedFilesExist && cachedBlocks.count == tail + 1 && (0...tail).allSatisfy(cachedBlocks.contains))
        }
        let required: Int64
        if totalBytes <= 200 * MiB {
            required = max(4 * MiB, min(16 * MiB, Int64(floor(Double(totalBytes) * 0.15))))
        } else if totalBytes <= 2 * GiB {
            required = 24 * MiB
        } else if totalBytes <= 10 * GiB {
            required = 48 * MiB
        } else {
            required = 80 * MiB
        }
        guard contiguousBytes >= required else { return nil }
        return FastStartAdmission(startBlock: start, completeToTail: false, contiguousBytes: contiguousBytes, isFullyCached: allCachedFilesExist && cachedBlocks.count == tail + 1 && (0...tail).allSatisfy(cachedBlocks.contains))
    }
}

public struct FastStartCacheCandidate: Sendable, Equatable {
    public let entity: FilmVideoDiskCache.Entity
    public let binding: EpisodeCacheBinding
    public let admission: FastStartAdmission
}

public enum UpstreamMountResult: Sendable {
    case standby(URL, [String: String], String)
    case active(URL, [String: String], String)
    case expired
}

public struct EpisodeCacheBinding: Sendable, Equatable {
    public let targetID: String; public let episodeScope: String; public let entityID: String
    public let contentKind: String; public let season: Int; public let episode: Int; public let globalEpisode: Int
    public let candidateID: String; public let routeKey: String; public let qualityKey: String; public let panProvider: String
    public let sourceKey: String; public let sourceLabel: String; public let siteLabel: String; public let lineLabel: String
    public let filePath: String; public let fileName: String; public let displayURL: String; public let durationSec: Double; public let updatedAtMs: Int64
    public init(targetID: String, episodeScope: String, entityID: String, contentKind: String, season: Int = 0,
                episode: Int = 0, globalEpisode: Int = 0, candidateID: String, routeKey: String, qualityKey: String,
                panProvider: String, sourceKey: String, sourceLabel: String, siteLabel: String, lineLabel: String,
                filePath: String, fileName: String, displayURL: String, durationSec: Double, updatedAtMs: Int64 = 0) {
        self.targetID = targetID; self.episodeScope = episodeScope; self.entityID = entityID; self.contentKind = contentKind
        self.season = season; self.episode = episode; self.globalEpisode = globalEpisode; self.candidateID = candidateID
        self.routeKey = routeKey; self.qualityKey = qualityKey; self.panProvider = panProvider; self.sourceKey = sourceKey
        self.sourceLabel = sourceLabel; self.siteLabel = siteLabel; self.lineLabel = lineLabel; self.filePath = filePath
        self.fileName = fileName; self.displayURL = displayURL; self.durationSec = durationSec; self.updatedAtMs = updatedAtMs
    }
}

public struct ShortVideoPausedPosition: Sendable, Equatable {
    public let entityID: String?
    public let positionSec: Double
    public let durationSec: Double
    public init(entityID: String?, positionSec: Double, durationSec: Double) {
        self.entityID = entityID
        self.positionSec = positionSec
        self.durationSec = durationSec
    }
}

/// A process-owned, SQLite-indexed cache for range-addressable film files.
/// It is deliberately independent of the runtime and can outlive a runtime session.
public actor FilmVideoDiskCache {
    public static let blockSize = 2 * 1024 * 1024
    public static let shortVideoPrewarmBlocks = 7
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
    public struct RefreshedDifferentEntity: Sendable, Equatable {
        public let entity: Entity
        public let url: URL
        public let headers: [String: String]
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

    public struct ShortVideoEvictionSnapshot: Sendable, Equatable {
        public let sessionID: String
        public let targetID: String
        public let currentEpisodeOrder: Int
        public let swipeDirection: Int
        public let entityEpisodeOrders: [String: Int]
        public let episodePausedPositions: [Int: ShortVideoPausedPosition]
        public init(
            sessionID: String,
            targetID: String,
            currentEpisodeOrder: Int,
            swipeDirection: Int,
            entityEpisodeOrders: [String: Int],
            episodePausedPositions: [Int: ShortVideoPausedPosition] = [:]
        ) {
            self.sessionID = sessionID
            self.targetID = targetID
            self.currentEpisodeOrder = currentEpisodeOrder
            self.swipeDirection = swipeDirection
            self.entityEpisodeOrders = entityEpisodeOrders
            self.episodePausedPositions = episodePausedPositions
        }
    }
    private var shortVideoContext: ShortVideoEvictionSnapshot?
    nonisolated private let shortVideoContextSnapshot = OSAllocatedUnfairLock<ShortVideoEvictionSnapshot?>(initialState: nil)
    private func setShortVideoContext(_ value: ShortVideoEvictionSnapshot?) {
        shortVideoContext = value
        shortVideoContextSnapshot.withLock { $0 = value }
    }
    private static func episodeOrder(globalEpisode: Int, season: Int, episode: Int, fallback: Int) -> Int {
        if globalEpisode > 0 { return globalEpisode }
        if season > 1 && episode > 0 { return (season - 1) * 10_000 + episode }
        if episode > 0 { return episode }
        return fallback > 0 ? fallback : 1
    }
    public func enterShortVideoSession(sessionID: String, targetID: String, currentEpisodeOrder: Int, swipeDirection: Int) async throws {
        if let existing = shortVideoContext, existing.sessionID == sessionID {
            let nextDirection = swipeDirection == 0 ? existing.swipeDirection : swipeDirection
            setShortVideoContext(ShortVideoEvictionSnapshot(
                sessionID: sessionID, targetID: targetID,
                currentEpisodeOrder: currentEpisodeOrder, swipeDirection: nextDirection,
                entityEpisodeOrders: existing.entityEpisodeOrders,
                episodePausedPositions: existing.episodePausedPositions
            ))
            return
        }
        let rows = try await database.read { db in try db.query("SELECT entity_id,season,episode,global_episode FROM film_video_episode_entities WHERE target_id=?", [.text(targetID)]) { (try $0.text(0), Int(try $0.int64(1)), Int(try $0.int64(2)), Int(try $0.int64(3))) } }
        var orders: [String: Int] = [:]
        for (id, season, episode, global) in rows { orders[id] = Self.episodeOrder(globalEpisode: global, season: season, episode: episode, fallback: currentEpisodeOrder) }
        if let existing = shortVideoContext, existing.sessionID == sessionID {
            for (id, order) in existing.entityEpisodeOrders { orders[id] = order }
            let nextDirection = swipeDirection == 0 ? existing.swipeDirection : swipeDirection
            setShortVideoContext(ShortVideoEvictionSnapshot(
                sessionID: sessionID, targetID: targetID,
                currentEpisodeOrder: currentEpisodeOrder, swipeDirection: nextDirection,
                entityEpisodeOrders: orders,
                episodePausedPositions: existing.episodePausedPositions
            ))
        } else {
            setShortVideoContext(ShortVideoEvictionSnapshot(
                sessionID: sessionID, targetID: targetID,
                currentEpisodeOrder: currentEpisodeOrder, swipeDirection: swipeDirection,
                entityEpisodeOrders: orders
            ))
        }
    }
    public func registerShortVideoEntity(
        sessionID: String, entityID: String, season: Int, episode: Int, globalEpisode: Int,
        fallbackEpisodeOrder: Int, swipeDirection: Int = 0, isCurrent: Bool,
        replacedEntityID: String? = nil
    ) {
        guard let context = shortVideoContext, context.sessionID == sessionID else { return }
        var orders = context.entityEpisodeOrders
        let resolvedOrder = Self.episodeOrder(globalEpisode: globalEpisode, season: season, episode: episode, fallback: fallbackEpisodeOrder)
        if isCurrent, let replacedEntityID, replacedEntityID != entityID, activeEntity?.id != replacedEntityID {
            orders.removeValue(forKey: replacedEntityID)
        }
        orders[entityID] = resolvedOrder
        let nextCurrentOrder = isCurrent ? resolvedOrder : context.currentEpisodeOrder
        let nextSwipeDirection = isCurrent ? (swipeDirection == 0 ? context.swipeDirection : swipeDirection) : context.swipeDirection
        setShortVideoContext(ShortVideoEvictionSnapshot(
            sessionID: context.sessionID, targetID: context.targetID,
            currentEpisodeOrder: nextCurrentOrder, swipeDirection: nextSwipeDirection,
            entityEpisodeOrders: orders,
            episodePausedPositions: context.episodePausedPositions
        ))
    }
    public func recordShortVideoPausedPosition(sessionID: UUID, episodeOrder: Int, entityID: String?, positionSec: Double, durationSec: Double) {
        let normalizedSessionID = sessionID.uuidString.lowercased()
        guard let context = shortVideoContext, context.sessionID.lowercased() == normalizedSessionID else { return }
        guard episodeOrder > 0, positionSec.isFinite, positionSec > 0.5,
              (!durationSec.isFinite || durationSec <= 0 || positionSec < durationSec - 1.5) else { return }
        var pausedPositions = context.episodePausedPositions
        pausedPositions[episodeOrder] = ShortVideoPausedPosition(
            entityID: entityID,
            positionSec: positionSec,
            durationSec: durationSec.isFinite && durationSec > 0 ? durationSec : 0
        )
        setShortVideoContext(ShortVideoEvictionSnapshot(
            sessionID: context.sessionID, targetID: context.targetID,
            currentEpisodeOrder: context.currentEpisodeOrder, swipeDirection: context.swipeDirection,
            entityEpisodeOrders: context.entityEpisodeOrders,
            episodePausedPositions: pausedPositions
        ))
    }
    public func clearShortVideoPausedPosition(sessionID: UUID, episodeOrder: Int) {
        let normalizedSessionID = sessionID.uuidString.lowercased()
        guard let context = shortVideoContext, context.sessionID.lowercased() == normalizedSessionID else { return }
        guard context.episodePausedPositions[episodeOrder] != nil else { return }
        var pausedPositions = context.episodePausedPositions
        pausedPositions.removeValue(forKey: episodeOrder)
        setShortVideoContext(ShortVideoEvictionSnapshot(
            sessionID: context.sessionID, targetID: context.targetID,
            currentEpisodeOrder: context.currentEpisodeOrder, swipeDirection: context.swipeDirection,
            entityEpisodeOrders: context.entityEpisodeOrders,
            episodePausedPositions: pausedPositions
        ))
    }
    public nonisolated func shortVideoPausedPosition(sessionID: UUID, episodeOrder: Int) -> ShortVideoPausedPosition? {
        let normalizedSessionID = sessionID.uuidString.lowercased()
        return shortVideoContextSnapshot.withLock { context in
            guard let context, context.sessionID.lowercased() == normalizedSessionID else { return nil }
            return context.episodePausedPositions[episodeOrder]
        }
    }
    private func removeShortVideoEntityReferences(entityID: String) {
        guard let context = shortVideoContext else { return }
        let hadOrder = context.entityEpisodeOrders[entityID] != nil
        let hadPaused = context.episodePausedPositions.values.contains { $0.entityID == entityID }
        guard hadOrder || hadPaused else { return }
        var orders = context.entityEpisodeOrders
        orders.removeValue(forKey: entityID)
        let pausedPositions = context.episodePausedPositions.filter { $0.value.entityID != entityID }
        setShortVideoContext(ShortVideoEvictionSnapshot(
            sessionID: context.sessionID, targetID: context.targetID,
            currentEpisodeOrder: context.currentEpisodeOrder, swipeDirection: context.swipeDirection,
            entityEpisodeOrders: orders,
            episodePausedPositions: pausedPositions
        ))
    }
    public func exitShortVideoSession(sessionID: String) { if shortVideoContext?.sessionID == sessionID { setShortVideoContext(nil) } }
    public nonisolated func shortVideoEvictionSnapshot() -> ShortVideoEvictionSnapshot? { shortVideoContextSnapshot.withLock { $0 } }

    private struct BlockKey: Hashable, Sendable { let entityID: String; let index: Int }
    private struct EvictionCandidate: Sendable {
        let key: BlockKey
        let filename: String
        let length: Int64
        let lastAccess: Int64
    }
    private static let fileQueue = DispatchQueue(label: "meowfilm.film.cache.files", qos: .userInitiated, attributes: .concurrent)
    private let database: SQLiteDatabase
    nonisolated private let directory: URL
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
    private var prefetchTaskIsWhole = false
    private var prefetchInFlight: Set<Int> = []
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
    private var inflightStandbyActivations: [String: InflightOperation<Bool>] = [:]
    private var refreshHandlers: [String: UpstreamRefreshHandler] = [:]
    private var refreshedDifferentEntities: [String: RefreshedDifferentEntity] = [:]
    private var onUpstreamSwapped: (@Sendable (Entity, URL, [String: String]) -> Void)?
    private enum BindingState {
        case pending
        case standbyDeferred
        case standby(URL, [String: String], String)
        case offlineComplete
        case active(URL, [String: String], String)
        case expired
    }
    private struct UpstreamBinding {
        let id: UUID
        var state: BindingState
        var completeToTail: Bool
        var waiters: [UUID: CheckedContinuation<UpstreamMountResult, Error>] = [:]
        var downloadTriggered = false
        var onDownloadTriggered: (@Sendable (String) -> Void)?
        var onStandbyActivationNeeded: (@Sendable (String) async -> Bool)?
    }
    private var upstreamBindings: [String: UpstreamBinding] = [:]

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
    private nonisolated static func expectedBlockLength(totalBytes: Int64, blockIndex: Int) -> Int64 {
        let start = Int64(blockIndex) * Int64(Self.blockSize)
        guard start >= 0, start < totalBytes else { return 0 }
        return min(Int64(Self.blockSize), totalBytes - start)
    }
    private nonisolated static func expectedBlockLength(for entity: Entity, blockIndex: Int) -> Int64 {
        expectedBlockLength(totalBytes: entity.totalBytes, blockIndex: blockIndex)
    }
    private nonisolated static func blockFileMatchesExpectedLength(_ file: URL, expectedLength: Int64) -> Bool {
        guard expectedLength > 0 else { return false }
        var info = stat()
        guard Darwin.lstat(file.path, &info) == 0 else { return false }
        return Int64(info.st_size) == expectedLength
    }
    private nonisolated func invalidateMissingCoverage(entityID: String) {
        let snapshot: (indices: Set<Int>, totalBytes: Int64?) = coverageByEntity.withLock {
            ($0.blocks[entityID] ?? [], $0.totals[entityID])
        }
        guard !snapshot.indices.isEmpty else { return }
        let missing = snapshot.indices.filter { index in
            let file = directory.appendingPathComponent("\(entityID)-\(index).block")
            if let totalBytes = snapshot.totalBytes, totalBytes > 0 {
                return !Self.blockFileMatchesExpectedLength(file, expectedLength: Self.expectedBlockLength(totalBytes: totalBytes, blockIndex: index))
            }
            return !FileManager.default.fileExists(atPath: file.path)
        }
        coverageByEntity.withLock { state in
            for index in missing { state.blocks[entityID]?.remove(index) }
            state.observer?(entityID)
        }
    }
    public nonisolated func isFullyCached(entityID: String) -> Bool {
        coverageByEntity.withLock { state in
            guard state.enabled,
                  let blocks = state.blocks[entityID],
                  let tail = state.tails[entityID],
                  let total = state.totals[entityID],
                  total > 0,
                  blocks.count == tail + 1 else { return false }
            return (0...tail).allSatisfy(blocks.contains)
        }
    }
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
    public func hasUpstreamRefreshHandler(entityID: String) -> Bool { refreshHandlers[entityID] != nil }
    public func consumeRefreshedDifferentEntity(forEntityID entityID: String) -> RefreshedDifferentEntity? {
        refreshedDifferentEntities.removeValue(forKey: entityID)
    }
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
    public func read(_ entity: Entity, url: URL?, headers: [String: String] = [:], offset: Int64, length: Int) async throws -> Data {
        guard !closed, !clearing else { throw CacheError.closed }
        guard offset >= 0, length > 0, offset < entity.totalBytes else { return Data() }
        let end = offset + min(Int64(length), entity.totalBytes - offset) - 1
        activeReads += 1
        defer { finishRead() }
        guard limitBytes > 0 else { guard let url else { throw UpstreamExpiredError() }; return try await Self.range(url, offset, end, headers, session).data }
        do {
            let first = Int(offset / Int64(Self.blockSize)), last = Int(end / Int64(Self.blockSize))
            try await warmCoverage(entity)
            var result = Data(); result.reserveCapacity(Int(end - offset + 1))
            var downloadedNewBlock = false
            for index in first...last {
                let key = BlockKey(entityID: entity.id, index: index)
                let expectedLength = Self.expectedBlockLength(for: entity, blockIndex: index)
                let file = directory.appendingPathComponent("\(entity.id)-\(index).block")
                let start = Int64(index) * Int64(Self.blockSize)
                let lower = max(offset, start)
                let upper = min(end, start + expectedLength - 1)
                var repairedCorruptBlock = false
                let blockData: Data
                while true {
                    let selected: (URL?, [String: String])
                    if hasBlock(entityID: entity.id, index: index) {
                        selected = (url, headers)
                    } else {
                        selected = try await upstreamForRead(entityID: entity.id, fallbackURL: url, fallbackHeaders: headers)
                    }
                    // A shared download can complete before this reader resumes; claim only a live block.
                    repeat {
                        if try await ensureBlock(entity, url: selected.0, headers: selected.1, index: index) {
                            downloadedNewBlock = true
                        }
                    } while !hasBlock(entityID: entity.id, index: index) || blockRemoval?.key == key
                    readingBlocks[key, default: 0] += 1
                    let readResult: Result<Data, Error>
                    do {
                        let data = try await Self.readFile(file, expectedFileLength: expectedLength, offset: lower - start, length: Int(upper - lower + 1))
                        readResult = .success(data)
                    } catch {
                        readResult = .failure(error)
                    }
                    let remaining = readingBlocks[key, default: 0] - 1
                    readingBlocks[key] = remaining == 0 ? nil : remaining
                    switch readResult {
                    case .success(let data):
                        blockData = data
                    case .failure(let error):
                        let isCorruptOrMissing: Bool = {
                            if let cacheError = error as? CacheError, case .incompleteBlock = cacheError { return true }
                            let nsError = error as NSError
                            return nsError.domain == NSPOSIXErrorDomain && nsError.code == ENOENT
                        }()
                        if isCorruptOrMissing && !repairedCorruptBlock {
                            repairedCorruptBlock = true
                            try await repairCorruptBlock(entityID: entity.id, index: index)
                            continue
                        }
                        throw error
                    }
                    break
                }
                result.append(blockData)
                try await touch(key)
            }
            if downloadedNewBlock {
                try await evictIfNeeded()
            }
            return result
        } catch {
            if let cacheError = error as? CacheError { if case .incompleteBlock = cacheError { invalidateMissingCoverage(entityID: entity.id) } } else if (error as NSError).domain == NSPOSIXErrorDomain && (error as NSError).code == ENOENT { invalidateMissingCoverage(entityID: entity.id) }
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

    public func openPending(entityID: String, completeToTail: Bool = false,
                            onDownloadTriggered: (@Sendable (String) -> Void)? = nil,
                            onStandbyActivationNeeded: (@Sendable (String) async -> Bool)? = nil) {
        coverageByEntity.withLock { $0.expired.remove(entityID) }
        upstreamBindings[entityID] = UpstreamBinding(
            id: UUID(),
            state: .pending,
            completeToTail: completeToTail,
            onDownloadTriggered: onDownloadTriggered,
            onStandbyActivationNeeded: onStandbyActivationNeeded
        )
    }

    public func hasPendingWaiters(entityID: String) -> Bool {
        guard let binding = upstreamBindings[entityID] else { return false }
        return !binding.waiters.isEmpty
    }

    public func installStandbyDeferred(entityID: String) {
        guard var binding = upstreamBindings[entityID] else { return }
        binding.state = .standbyDeferred
        upstreamBindings[entityID] = binding
    }

    public func installOfflineComplete(entityID: String) {
        guard var binding = upstreamBindings[entityID] else { return }
        binding.state = .offlineComplete
        let waiters = Array(binding.waiters.values); binding.waiters.removeAll()
        upstreamBindings[entityID] = binding
        for waiter in waiters { waiter.resume(returning: .expired) }
    }

    public func installStandbyUpstream(entityID: String, url: URL, headers: [String: String], displayURL: String) {
        resolveBinding(entityID: entityID, state: .standby(url, headers, displayURL), result: .standby(url, headers, displayURL))
        if upstreamBindings[entityID]?.completeToTail != true {
            prefetchSources[entityID] = (url, headers)
        }
    }

    public func activateUpstream(entityID: String, url: URL, headers: [String: String], displayURL: String) {
        resolveBinding(entityID: entityID, state: .active(url, headers, displayURL), result: .active(url, headers, displayURL))
        prefetchSources[entityID] = (url, headers)
    }

    public func swapUpstream(entityID: String, url: URL, headers: [String: String], displayURL: String = "") async {
        coverageByEntity.withLock { $0.expired.remove(entityID) }
        refreshedDifferentEntities.removeValue(forKey: entityID)
        if var binding = upstreamBindings[entityID] {
            binding.completeToTail = false
            upstreamBindings[entityID] = binding
        }
        activateUpstream(entityID: entityID, url: url, headers: headers, displayURL: displayURL)
        if let entity = activeEntity, entity.id == entityID {
            activeCenterBlock = nil
            try? await updatePlaybackWindow(for: entity, positionBytes: activePosition, completeToTail: false)
        }
    }

    public func failPendingUpstream(entityID: String, error: Error) {
        coverageByEntity.withLock { $0.expired.insert(entityID) }
        guard var binding = upstreamBindings[entityID] else { return }
        binding.state = .expired
        let waiters = Array(binding.waiters.values); binding.waiters.removeAll(); upstreamBindings[entityID] = binding
        for waiter in waiters { waiter.resume(throwing: error) }
    }

    public func cancelPendingWaiters(entityID: String) {
        guard var binding = upstreamBindings[entityID] else { return }
        let waiters = Array(binding.waiters.values); binding.waiters.removeAll(); upstreamBindings[entityID] = binding
        for waiter in waiters { waiter.resume(throwing: CancellationError()) }
    }

    public func clearPendingBinding(entityID: String) {
        cancelPendingWaiters(entityID: entityID)
        upstreamBindings.removeValue(forKey: entityID)
        if let standby = inflightStandbyActivations.removeValue(forKey: entityID) {
            standby.task?.cancel()
            standby.finish(with: .failure(CancellationError()))
        }
        coverageByEntity.withLock { $0.expired.remove(entityID) }
    }

    public func awaitUpstream(entityID: String) async throws -> UpstreamMountResult {
        try Task.checkCancellation()
        guard let binding = upstreamBindings[entityID] else { throw CacheError.closed }
        switch binding.state {
        case .standby(let url, let headers, let display): return .standby(url, headers, display)
        case .active(let url, let headers, let display): return .active(url, headers, display)
        case .expired, .offlineComplete, .standbyDeferred: return .expired
        case .pending: break
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if var current = self.upstreamBindings[entityID] {
                    switch current.state {
                    case .pending:
                        current.waiters[waiterID] = continuation
                        self.upstreamBindings[entityID] = current
                    case .standby(let url, let headers, let display):
                        continuation.resume(returning: .standby(url, headers, display))
                    case .active(let url, let headers, let display):
                        continuation.resume(returning: .active(url, headers, display))
                    case .expired, .offlineComplete, .standbyDeferred:
                        continuation.resume(returning: .expired)
                    }
                } else {
                    continuation.resume(throwing: CacheError.closed)
                }
            }
        } onCancel: { Task { await self.cancelPendingWaiter(entityID: entityID, id: waiterID) } }
    }

    private func cancelPendingWaiter(entityID: String, id: UUID) {
        guard var binding = upstreamBindings[entityID], let waiter = binding.waiters.removeValue(forKey: id) else { return }
        upstreamBindings[entityID] = binding; waiter.resume(throwing: CancellationError())
    }

    private func isPendingOrStandby(_ state: BindingState?) -> Bool {
        guard let state else { return false }
        switch state {
        case .pending, .standbyDeferred, .standby, .offlineComplete: return true
        case .active, .expired: return false
        }
    }

    private func markDownloadTriggered(entityID: String) {
        guard var binding = upstreamBindings[entityID], !binding.downloadTriggered else { return }
        binding.downloadTriggered = true
        let callback = binding.onDownloadTriggered
        upstreamBindings[entityID] = binding
        callback?(entityID)
    }

    private func resolveBinding(entityID: String, state: BindingState, result: UpstreamMountResult) {
        guard var binding = upstreamBindings[entityID] else {
            upstreamBindings[entityID] = UpstreamBinding(id: UUID(), state: state, completeToTail: false); return
        }
        binding.state = state
        let waiters = Array(binding.waiters.values); binding.waiters.removeAll(); upstreamBindings[entityID] = binding
        for waiter in waiters { waiter.resume(returning: result) }
    }

    public func upsertEpisodeEntity(_ binding: EpisodeCacheBinding, entity: Entity? = nil) async throws {
        guard !closed else { throw CacheError.closed }
        guard binding.targetID.hasPrefix("work:"), !binding.episodeScope.isEmpty else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try await database.transaction { db in
            if let entity {
                _ = try db.execute("INSERT INTO film_video_cache_entities(entity_id,total_bytes,block_size_bytes,head_sha256,tail_sha256,content_type,stored_bytes,created_at_ms,last_accessed_at_ms) VALUES(?,?,?,?,?,?,0,?,?) ON CONFLICT(entity_id) DO NOTHING", [.text(entity.id), .integer(entity.totalBytes), .integer(Self.blockSize), .text(entity.headSHA256), .text(entity.tailSHA256), .text(entity.contentType), .integer(now), .integer(now)])
            }
            _ = try db.execute("INSERT INTO film_video_episode_entities(target_id,episode_scope,entity_id,content_kind,season,episode,global_episode,candidate_id,route_key,quality_key,pan_provider,source_key,source_label,site_label,line_label,file_path,file_name,display_url,duration_sec,updated_at_ms) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(target_id,episode_scope,entity_id) DO UPDATE SET candidate_id=excluded.candidate_id,route_key=excluded.route_key,quality_key=excluded.quality_key,pan_provider=excluded.pan_provider,source_key=excluded.source_key,source_label=excluded.source_label,site_label=excluded.site_label,line_label=excluded.line_label,file_path=excluded.file_path,file_name=excluded.file_name,display_url=excluded.display_url,duration_sec=excluded.duration_sec,updated_at_ms=excluded.updated_at_ms",
                [.text(binding.targetID),.text(binding.episodeScope),.text(binding.entityID),.text(binding.contentKind),.integer(Int64(binding.season)),.integer(Int64(binding.episode)),.integer(Int64(binding.globalEpisode)),.text(binding.candidateID),.text(binding.routeKey),.text(binding.qualityKey),.text(binding.panProvider),.text(binding.sourceKey),.text(binding.sourceLabel),.text(binding.siteLabel),.text(binding.lineLabel),.text(binding.filePath),.text(binding.fileName),.text(binding.displayURL),.real(max(0, binding.durationSec)),.integer(now)])
        }
    }

    public func findFastStartCandidate(targetID: String, contentKind: String, season: Int?, episode: Int?,
                                       globalEpisode: Int?, directCandidateID: String?, history: PlayerHistory?,
                                       preferences: FilmPlaybackPreferences,
                                       includePartialCandidates: Bool = true) async throws -> FastStartCacheCandidate? {
        guard !closed, !clearing, limitBytes > 0, targetID.hasPrefix("work:") else { return nil }
        let rows: [(EpisodeCacheBinding, Entity)]
        if let directCandidateID, !directCandidateID.isEmpty {
            let scope = "direct:\(directCandidateID)"
            rows = try await database.read { db in
                try db.query("SELECT b.target_id,b.episode_scope,b.entity_id,b.content_kind,b.season,b.episode,b.global_episode,b.candidate_id,b.route_key,b.quality_key,b.pan_provider,b.source_key,b.source_label,b.site_label,b.line_label,b.file_path,b.file_name,b.display_url,b.duration_sec,b.updated_at_ms,e.total_bytes,e.content_type,e.head_sha256,e.tail_sha256 FROM film_video_episode_entities b JOIN film_video_cache_entities e ON e.entity_id=b.entity_id WHERE b.target_id=? AND b.episode_scope=? AND b.candidate_id=? ORDER BY b.updated_at_ms DESC", [.text(targetID), .text(scope), .text(directCandidateID)]) { c in
                    let binding = EpisodeCacheBinding(targetID: try c.text(0), episodeScope: try c.text(1), entityID: try c.text(2), contentKind: try c.text(3), season: Int(try c.int64(4)), episode: Int(try c.int64(5)), globalEpisode: Int(try c.int64(6)), candidateID: try c.text(7), routeKey: try c.text(8), qualityKey: try c.text(9), panProvider: try c.text(10), sourceKey: try c.text(11), sourceLabel: try c.text(12), siteLabel: try c.text(13), lineLabel: try c.text(14), filePath: try c.text(15), fileName: try c.text(16), displayURL: try c.text(17), durationSec: try c.double(18), updatedAtMs: try c.int64(19))
                    let entity = Entity(id: binding.entityID, totalBytes: try c.int64(20), contentType: try c.text(21), headSHA256: try c.text(22), tailSHA256: try c.text(23))
                    return (binding, entity)
                }
            }
        } else {
            let positiveGlobal = globalEpisode.flatMap { $0 > 0 ? $0 : nil }
            let expectedSeason = contentKind == "movie" ? 0 : (season ?? 0)
            let expectedEpisode = contentKind == "movie" ? 0 : (episode ?? 0)
            let expectedScope = contentKind == "movie" ? "movie" : "tv:s\(expectedSeason):e\(expectedEpisode)"
            rows = try await database.read { db in
                try db.query("SELECT b.target_id,b.episode_scope,b.entity_id,b.content_kind,b.season,b.episode,b.global_episode,b.candidate_id,b.route_key,b.quality_key,b.pan_provider,b.source_key,b.source_label,b.site_label,b.line_label,b.file_path,b.file_name,b.display_url,b.duration_sec,b.updated_at_ms,e.total_bytes,e.content_type,e.head_sha256,e.tail_sha256 FROM film_video_episode_entities b JOIN film_video_cache_entities e ON e.entity_id=b.entity_id WHERE b.target_id=? AND b.episode_scope=? AND b.content_kind=? AND b.season=? AND b.episode=? AND (? IS NULL OR b.global_episode=0 OR b.global_episode=?) ORDER BY b.updated_at_ms DESC", [.text(targetID), .text(expectedScope), .text(contentKind), .integer(Int64(expectedSeason)), .integer(Int64(expectedEpisode)), positiveGlobal.map { .integer(Int64($0)) } ?? .null, positiveGlobal.map { .integer(Int64($0)) } ?? .null]) { c in
                    let binding = EpisodeCacheBinding(targetID: try c.text(0), episodeScope: try c.text(1), entityID: try c.text(2), contentKind: try c.text(3), season: Int(try c.int64(4)), episode: Int(try c.int64(5)), globalEpisode: Int(try c.int64(6)), candidateID: try c.text(7), routeKey: try c.text(8), qualityKey: try c.text(9), panProvider: try c.text(10), sourceKey: try c.text(11), sourceLabel: try c.text(12), siteLabel: try c.text(13), lineLabel: try c.text(14), filePath: try c.text(15), fileName: try c.text(16), displayURL: try c.text(17), durationSec: try c.double(18), updatedAtMs: try c.int64(19))
                    let entity = Entity(id: binding.entityID, totalBytes: try c.int64(20), contentType: try c.text(21), headSHA256: try c.text(22), tailSHA256: try c.text(23))
                    return (binding, entity)
                }
            }
        }
        var eligible: [FastStartCacheCandidate] = []
        for (binding, entity) in rows {
            guard entity.totalBytes > 0 else { continue }
            let blocks = try await database.read { db in
                try db.query("SELECT block_index,filename,byte_length FROM film_video_cache_blocks WHERE entity_id=?", [.text(entity.id)]) {
                    (Int(try $0.int64(0)), try $0.text(1), try $0.int64(2))
                }
            }
            let indices = Set(blocks.map(\.0))
            var blockLengths: [Int: Int64] = [:]
            blockLengths.reserveCapacity(blocks.count)
            for block in blocks { blockLengths[block.0] = block.2 }
            let head = blocks.first(where: { $0.0 == 0 }).map {
                Self.blockFileMatchesExpectedLength(directory.appendingPathComponent($0.1), expectedLength: Self.expectedBlockLength(for: entity, blockIndex: 0))
            } ?? false
            let tailIndex = Int((entity.totalBytes - 1) / Int64(Self.blockSize))
            let tail = blocks.first(where: { $0.0 == tailIndex }).map {
                Self.blockFileMatchesExpectedLength(directory.appendingPathComponent($0.1), expectedLength: Self.expectedBlockLength(for: entity, blockIndex: tailIndex))
            } ?? false
            if let admission = FastStartAdmission.evaluate(
                totalBytes: entity.totalBytes,
                blockSizeBytes: Int64(Self.blockSize),
                cachedBlocks: indices,
                blockLengths: blockLengths,
                headFileExists: head,
                tailFileExists: tail,
                historyPosition: history?.position,
                historyDuration: history?.duration,
                ended: history?.ended ?? false,
                allCachedFilesExist: blocks.allSatisfy {
                    Self.blockFileMatchesExpectedLength(directory.appendingPathComponent($0.1), expectedLength: Self.expectedBlockLength(for: entity, blockIndex: $0.0))
                }
            ) {
                if admission.isFullyCached || includePartialCandidates { eligible.append(FastStartCacheCandidate(entity: entity, binding: binding, admission: admission)) }
            }
        }
        let historyCandidateID = (history?.ended == false ? history?.candidateID : nil).flatMap { $0.isEmpty ? nil : $0 }
        return eligible.sorted { a, b in
            if a.admission.isFullyCached != b.admission.isFullyCached { return a.admission.isFullyCached }
            if let historyCandidateID {
                let aHistory = a.binding.candidateID == historyCandidateID
                let bHistory = b.binding.candidateID == historyCandidateID
                if aHistory != bHistory { return aHistory }
            }
            for dimension in preferences.ruleOrder {
                switch dimension {
                case .quality:
                    let aKey = FilmResourceQuality.normalizedKey(from: a.binding.qualityKey)
                    let bKey = FilmResourceQuality.normalizedKey(from: b.binding.qualityKey)
                    let aRank = FilmResourceQuality(rawValue: aKey).flatMap { FilmResourceQuality.allCases.firstIndex(of: $0) } ?? Int.max
                    let bRank = FilmResourceQuality(rawValue: bKey).flatMap { FilmResourceQuality.allCases.firstIndex(of: $0) } ?? Int.max
                    if aRank != bRank { return aRank < bRank }
                case .pan:
                    let aRank = preferences.panOrder.firstIndex { $0.rawValue == a.binding.panProvider } ?? Int.max
                    let bRank = preferences.panOrder.firstIndex { $0.rawValue == b.binding.panProvider } ?? Int.max
                    if aRank != bRank { return aRank < bRank }
                case .keyword:
                    if !preferences.keywords.isEmpty {
                        let aHay = "\(a.binding.fileName) \(a.binding.filePath) \(a.binding.lineLabel)".lowercased()
                        let bHay = "\(b.binding.fileName) \(b.binding.filePath) \(b.binding.lineLabel)".lowercased()
                        let aRank = preferences.keywords.firstIndex { aHay.contains($0.lowercased()) } ?? Int.max
                        let bRank = preferences.keywords.firstIndex { bHay.contains($0.lowercased()) } ?? Int.max
                        if aRank != bRank { return aRank < bRank }
                    }
                }
            }
            return a.binding.updatedAtMs > b.binding.updatedAtMs
        }.first
    }

    public func findFullyCachedEpisodeEntity(targetID: String, contentKind: String, season: Int?, episode: Int?, globalEpisode: Int?, directCandidateID: String? = nil, maxBytes: Int64) async throws -> (Entity, EpisodeCacheBinding)? {
        guard !closed, !clearing, limitBytes > 0, maxBytes > 0 else { return nil }
        let scope: String
        if let directCandidateID, !directCandidateID.isEmpty { scope = "direct:\(directCandidateID)" }
        else if contentKind == "movie" { scope = "movie" }
        else { scope = "tv:s\(season ?? 0):e\(episode ?? 0)" }
        let rows = try await database.read { db in
            try db.query("SELECT b.target_id,b.episode_scope,b.entity_id,b.content_kind,b.season,b.episode,b.global_episode,b.candidate_id,b.route_key,b.quality_key,b.pan_provider,b.source_key,b.source_label,b.site_label,b.line_label,b.file_path,b.file_name,b.display_url,b.duration_sec,b.updated_at_ms,e.total_bytes,e.content_type,e.head_sha256,e.tail_sha256 FROM film_video_episode_entities b JOIN film_video_cache_entities e ON e.entity_id=b.entity_id WHERE b.target_id=? AND b.episode_scope=? AND b.content_kind=? AND e.total_bytes<=? ORDER BY b.updated_at_ms DESC", [.text(targetID), .text(scope), .text(contentKind), .integer(maxBytes)]) { c in
                let binding = EpisodeCacheBinding(targetID: try c.text(0), episodeScope: try c.text(1), entityID: try c.text(2), contentKind: try c.text(3), season: Int(try c.int64(4)), episode: Int(try c.int64(5)), globalEpisode: Int(try c.int64(6)), candidateID: try c.text(7), routeKey: try c.text(8), qualityKey: try c.text(9), panProvider: try c.text(10), sourceKey: try c.text(11), sourceLabel: try c.text(12), siteLabel: try c.text(13), lineLabel: try c.text(14), filePath: try c.text(15), fileName: try c.text(16), displayURL: try c.text(17), durationSec: try c.double(18), updatedAtMs: try c.int64(19))
                let entity = Entity(id: binding.entityID, totalBytes: try c.int64(20), contentType: try c.text(21), headSHA256: try c.text(22), tailSHA256: try c.text(23))
                return (entity, binding)
            }
        }
        for (entity, binding) in rows {
            guard entity.totalBytes > 0 else { continue }
            try await warmCoverage(entity)
            guard isFullyCached(entityID: entity.id) else { continue }
            let tail = Int((entity.totalBytes - 1) / Int64(Self.blockSize))
            let entityID = entity.id
            let directory = self.directory
            let allFilesExist = try await Self.fileIO {
                (0...tail).allSatisfy { index in
                    Self.blockFileMatchesExpectedLength(
                        directory.appendingPathComponent("\(entityID)-\(index).block"),
                        expectedLength: Self.expectedBlockLength(for: entity, blockIndex: index)
                    )
                }
            }
            if allFilesExist { return (entity, binding) }
            invalidateMissingCoverage(entityID: entity.id)
        }
        return nil
    }

    public func prefetchBounded(_ entity: Entity, url: URL, headers: [String: String] = [:], maxBlocks: Int) async throws {
        try await warmCoverage(entity)
        guard limitBytes > 0, maxBlocks > 0 else { return }
        let tail = Int((entity.totalBytes - 1) / Int64(Self.blockSize))
        let end = min(tail, maxBlocks - 1)
        var downloadedNewBlock = false
        for index in 0...end {
            try Task.checkCancellation()
            if !hasBlock(entityID: entity.id, index: index),
               try await ensureBlock(entity, url: url, headers: headers, index: index) {
                downloadedNewBlock = true
            }
        }
        if downloadedNewBlock {
            try await evictIfNeeded()
        }
    }

    public func updateEpisodeDisplayURL(entityID: String, url: URL) async throws {
        guard !closed else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try await database.transaction { db in
            _ = try db.execute("UPDATE film_video_episode_entities SET display_url=?,updated_at_ms=? WHERE entity_id=?", [.text(url.absoluteString), .integer(now), .text(entityID)])
        }
    }

    public func discardEntity(entityID: String) async throws {
        guard !closed else { return }
        if activeEntity?.id == entityID {
            let task = prefetchTask
            task?.cancel()
            activeEntity = nil
            activePosition = 0
            activeCenterBlock = nil
            windowBounds = nil
            prefetchTask = nil
            prefetchTaskID = nil
            prefetchTaskIsWhole = false
            prefetchInFlight.removeAll()
            await task?.value
        }
        cancelPendingWaiters(entityID: entityID)
        upstreamBindings.removeValue(forKey: entityID)
        prefetchSources.removeValue(forKey: entityID)
        refreshHandlers.removeValue(forKey: entityID)
        refreshedDifferentEntities.removeValue(forKey: entityID)
        warmedEntities.remove(entityID)
        for (key, operation) in inflightBlocks where key.entityID == entityID {
            operation.task?.cancel()
            operation.finish(with: .failure(CancellationError()))
            inflightBlocks.removeValue(forKey: key)
        }
        if let refresh = inflightRefreshes.removeValue(forKey: entityID) {
            refresh.task?.cancel()
            refresh.finish(with: .failure(CancellationError()))
        }
        if let standby = inflightStandbyActivations.removeValue(forKey: entityID) {
            standby.task?.cancel()
            standby.finish(with: .failure(CancellationError()))
        }
        let directory = directory
        try await Self.fileIO {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(entityID + "-") && $0.pathExtension == "block" }
            for file in files {
                if Darwin.unlink(file.path) != 0 && errno != ENOENT { throw Self.fileError() }
            }
        }
        try await database.transaction { db in
            _ = try db.execute("DELETE FROM film_video_cache_entities WHERE entity_id=?", [.text(entityID)])
        }
        cachedStoredBytes = nil
        removeShortVideoEntityReferences(entityID: entityID)
        coverageByEntity.withLock {
            $0.blocks.removeValue(forKey: entityID)
            $0.tails.removeValue(forKey: entityID)
            $0.totals.removeValue(forKey: entityID)
            $0.expired.remove(entityID)
        }
    }

    public func entity(forRouteKey routeKey: String) async throws -> Entity? {
        try await database.read { db in
            try db.queryOne("SELECT e.entity_id,e.total_bytes,e.content_type,e.head_sha256,e.tail_sha256 FROM film_video_route_entities r JOIN film_video_cache_entities e ON e.entity_id=r.entity_id WHERE r.route_key=?", [.text(routeKey)]) { c in
                Entity(id: try c.text(0), totalBytes: try c.int64(1), contentType: try c.text(2), headSHA256: try c.text(3), tailSHA256: try c.text(4))
            }
        }
    }

    /// Sets the active byte position and sliding retention window. For files larger than
    /// the budget, 25% of capacity trails playback and 75% leads it; entity head/tail remain pinned.
    public func updatePlaybackWindow(for entity: Entity, positionBytes: Int64, completeToTail: Bool = false) async throws {
        guard !closed, !clearing else { throw CacheError.closed }
        try await warmCoverage(entity)
        guard !closed, !clearing else { throw CacheError.closed }
        let position = min(max(0, positionBytes), entity.totalBytes - 1)
        let center = Int(position / Int64(Self.blockSize))
        let budget = limitBytes
        let whole = budget > 0 && entity.totalBytes <= budget
        let sliding = budget > 0 && entity.totalBytes > budget
        let priorID = activeEntity?.id
        let priorCenter = activeCenterBlock
        let priorBounds = windowBounds
        let previous = prefetchTask
        let previousTaskID = prefetchTaskID
        let priorState = upstreamBindings[entity.id]?.state
        let effectiveCompleteToTail = completeToTail || (upstreamBindings[entity.id]?.completeToTail == true)
        if priorID == entity.id, priorCenter == center, previous?.isCancelled == false,
           !(effectiveCompleteToTail && isPendingOrStandby(priorState)) {
            activePosition = position
            return
        }
        let tail = Int((entity.totalBytes - 1) / Int64(Self.blockSize))
        let slidingBudget = max(0, budget - Int64(Self.blockSize * 4))
        let first = Int(max(0, position - slidingBudget / 4) / Int64(Self.blockSize))
        let last = Int(min(entity.totalBytes - 1, position + slidingBudget * 3 / 4) / Int64(Self.blockSize))
        let suppressPrefetch = isPrefetchSuppressed(entityID: entity.id, completeToTail: completeToTail)
        let shouldKeepWholePrefetch = whole && !suppressPrefetch && priorID == entity.id &&
            previous?.isCancelled == false && prefetchTaskIsWhole &&
            (center <= (priorCenter ?? center) || hasBlock(entityID: entity.id, index: center))
        let previousWindowLast = priorBounds?.entityID == entity.id ? priorBounds?.last : nil
        let shouldKeepSlidingPrefetch = sliding && !suppressPrefetch && priorID == entity.id &&
            previous?.isCancelled == false && !prefetchTaskIsWhole &&
            previousWindowLast.map { center >= (priorCenter ?? center) && center <= $0 } == true
        let shouldKeepPrefetch = shouldKeepWholePrefetch || shouldKeepSlidingPrefetch
        let shouldCancelPrevious = previous != nil && !shouldKeepPrefetch
        let shouldStartPrefetch = !suppressPrefetch && !shouldKeepPrefetch && (sliding || whole) && prefetchSources[entity.id] != nil
        activeEntity = entity; activePosition = position; activeCenterBlock = center
        if shouldCancelPrevious {
            if priorBounds?.entityID != entity.id { windowBounds = nil }
            previous?.cancel()
            await previous?.value
            if let previousTaskID { finishPrefetch(previousTaskID) }
            guard !closed, !clearing, activeEntity?.id == entity.id, activeCenterBlock == center, limitBytes == budget else { return }
        }
        let nextBounds: (entityID: String, first: Int, last: Int)? = sliding ? (entity.id, first, last) : (whole ? (entity.id, 0, tail) : nil)
        let skipWholePin = whole && windowBounds.map { $0.entityID == entity.id && $0.first == 0 && $0.last == tail } == true
        windowBounds = nextBounds
        if !sliding && !whole {
            try await database.transaction { db in
                _ = try db.execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1")
            }
        } else if !skipWholePin {
            let windowStart = sliding ? first : 0
            let windowEnd = sliding ? last : tail
            try await database.transaction { db in
                _ = try db.execute(
                    "UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1 AND (entity_id!=? OR (block_index!=0 AND block_index!=? AND (block_index<? OR block_index>?)))",
                    [.text(entity.id), .integer(tail), .integer(windowStart), .integer(windowEnd)]
                )
                _ = try db.execute(
                    "UPDATE film_video_cache_blocks SET pinned=1 WHERE entity_id=? AND pinned=0 AND (block_index=0 OR block_index=? OR block_index BETWEEN ? AND ?)",
                    [.text(entity.id), .integer(tail), .integer(windowStart), .integer(windowEnd)]
                )
            }
        }
        guard !closed, !clearing, activeEntity?.id == entity.id, activeCenterBlock == center, limitBytes == budget else { return }
        if shouldStartPrefetch, prefetchTask == nil {
            let taskID = UUID()
            prefetchTaskID = taskID
            prefetchTaskIsWhole = whole
            prefetchInFlight.removeAll()
            prefetchTask = Task { [weak self] in
                let maxConcurrency = 3
                while !Task.isCancelled {
                    let aborted = await withTaskGroup(of: Bool.self) { group -> Bool in
                        var inflight = 0
                        while inflight < maxConcurrency, !Task.isCancelled,
                              let cache = self,
                              let index = await cache.claimNextPrefetchIndex(taskID: taskID, entityID: entity.id, whole: whole) {
                            inflight += 1
                            group.addTask { [weak cache] in
                                guard let cache else { return false }
                                let ok: Bool
                                if Task.isCancelled {
                                    ok = false
                                } else {
                                    ok = (try? await cache.prefetch(entity, index: index, whole: whole)) == true
                                }
                                await cache.releasePrefetchIndex(index, taskID: taskID)
                                return ok
                            }
                        }
                        while let succeeded = await group.next() {
                            inflight -= 1
                            if !succeeded || Task.isCancelled {
                                group.cancelAll()
                                return true
                            }
                            while inflight < maxConcurrency, !Task.isCancelled,
                                  let cache = self,
                                  let index = await cache.claimNextPrefetchIndex(taskID: taskID, entityID: entity.id, whole: whole) {
                                inflight += 1
                                group.addTask { [weak cache] in
                                    guard let cache else { return false }
                                    let ok: Bool
                                    if Task.isCancelled {
                                        ok = false
                                    } else {
                                        ok = (try? await cache.prefetch(entity, index: index, whole: whole)) == true
                                    }
                                    await cache.releasePrefetchIndex(index, taskID: taskID)
                                    return ok
                                }
                            }
                        }
                        return Task.isCancelled
                    }
                    guard let cache = self else { return }
                    if aborted || Task.isCancelled {
                        await cache.finishPrefetch(taskID)
                        return
                    }
                    if await cache.tryFinishPrefetch(taskID: taskID, entityID: entity.id, whole: whole) {
                        return
                    }
                }
                if let cache = self {
                    await cache.finishPrefetch(taskID)
                }
            }
        }
        try await evictIfNeeded()
    }

    private var prefetchSources: [String: (URL, [String: String])] = [:]
    public func setUpstream(for entity: Entity, url: URL, headers: [String: String] = [:]) async {
        coverageByEntity.withLock { $0.expired.remove(entity.id) }
        prefetchSources[entity.id] = (url, headers)
        if upstreamBindings[entity.id] != nil {
            resolveBinding(entityID: entity.id, state: .active(url, headers, url.absoluteString), result: .active(url, headers, url.absoluteString))
        }
        try? await warmCoverage(entity)
    }

    private func isPrefetchSuppressed(entityID: String, completeToTail: Bool = false) -> Bool {
        let effectiveCompleteToTail = completeToTail || (upstreamBindings[entityID]?.completeToTail == true)
        return isPendingOrStandby(upstreamBindings[entityID]?.state) && (effectiveCompleteToTail || prefetchSources[entityID] == nil)
    }

    private func isIndexInActiveWindow(_ index: Int, entity: Entity, whole: Bool) -> Bool {
        let tail = Int((entity.totalBytes - 1) / Int64(Self.blockSize))
        if whole {
            return index >= 0 && index <= tail
        }
        guard let bounds = windowBounds, bounds.entityID == entity.id else { return false }
        return index == 0 || index == tail || (index >= bounds.first && index <= bounds.last)
    }

    private func nextPrefetchCandidateIndex(entityID: String, whole: Bool) -> Int? {
        guard !closed, !clearing,
              let entity = activeEntity, entity.id == entityID,
              let center = activeCenterBlock,
              !isUpstreamExpired(entityID: entityID),
              !isPrefetchSuppressed(entityID: entityID),
              prefetchSources[entityID] != nil else { return nil }
        let tail = Int((entity.totalBytes - 1) / Int64(Self.blockSize))
        let last: Int
        if whole {
            last = tail
        } else {
            guard let bounds = windowBounds, bounds.entityID == entityID else { return nil }
            last = min(tail, bounds.last)
        }
        let start = min(max(0, center), tail)
        if start <= last {
            for candidate in start...last {
                if !hasBlock(entityID: entityID, index: candidate) && !prefetchInFlight.contains(candidate) {
                    return candidate
                }
            }
        }
        if whole, start > 0 {
            for candidate in stride(from: start - 1, through: 0, by: -1) {
                if !hasBlock(entityID: entityID, index: candidate) && !prefetchInFlight.contains(candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    private func claimNextPrefetchIndex(taskID: UUID, entityID: String, whole: Bool) -> Int? {
        guard prefetchTaskID == taskID,
              let candidate = nextPrefetchCandidateIndex(entityID: entityID, whole: whole) else { return nil }
        prefetchInFlight.insert(candidate)
        return candidate
    }

    private func releasePrefetchIndex(_ index: Int, taskID: UUID) {
        guard prefetchTaskID == taskID else { return }
        prefetchInFlight.remove(index)
    }

    private func tryFinishPrefetch(taskID: UUID, entityID: String, whole: Bool) -> Bool {
        guard prefetchTaskID == taskID else { return true }
        if !Task.isCancelled, nextPrefetchCandidateIndex(entityID: entityID, whole: whole) != nil {
            return false
        }
        prefetchTask = nil
        prefetchTaskID = nil
        prefetchTaskIsWhole = false
        prefetchInFlight.removeAll()
        return true
    }

    private func prefetch(_ entity: Entity, index: Int, whole: Bool = false) async throws -> Bool {
        guard !closed, !clearing, activeEntity?.id == entity.id,
              !isUpstreamExpired(entityID: entity.id),
              !isPrefetchSuppressed(entityID: entity.id),
              isIndexInActiveWindow(index, entity: entity, whole: whole),
              let (fallbackURL, fallbackHeaders) = prefetchSources[entity.id] else { return false }
        if hasBlock(entityID: entity.id, index: index) { return true }
        activeReads += 1
        defer { finishRead() }
        let (url, headers) = try await upstreamForRead(entityID: entity.id, fallbackURL: fallbackURL, fallbackHeaders: fallbackHeaders)
        try await ensureBlock(entity, url: url, headers: headers, index: index)
        try await evictIfNeeded()
        return true
    }

    private func finishPrefetch(_ taskID: UUID) {
        guard prefetchTaskID == taskID else { return }
        prefetchTask = nil
        prefetchTaskID = nil
        prefetchTaskIsWhole = false
        prefetchInFlight.removeAll()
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
        prefetchTaskIsWhole = false
        prefetchInFlight.removeAll()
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
        if limitBytes == 0 {
            let previous = prefetchTask
            let previousID = prefetchTaskID
            previous?.cancel()
            await previous?.value
            if let previousID { finishPrefetch(previousID) }
        }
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
        for entityID in Array(upstreamBindings.keys) { cancelPendingWaiters(entityID: entityID) }
        let operationTasks = cancelInflightOperations()
        activeEntity = nil
        activeCenterBlock = nil
        windowBounds = nil
        let previous = prefetchTask
        let previousID = prefetchTaskID
        await previous?.value
        if let previousID { finishPrefetch(previousID) }
        prefetchTask = nil
        prefetchTaskID = nil
        prefetchTaskIsWhole = false
        prefetchInFlight.removeAll()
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
        setShortVideoContext(nil)
        let directory = directory
        try await Self.fileIO {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in files where file.pathExtension == "block" { try FileManager.default.removeItem(at: file) }
        }
        prefetchSources.removeAll(); refreshHandlers.removeAll()
        upstreamBindings.removeAll(); refreshedDifferentEntities.removeAll()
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
        let previous = prefetchTask
        previous?.cancel()
        for entityID in Array(upstreamBindings.keys) { cancelPendingWaiters(entityID: entityID) }
        let operationTasks = cancelInflightOperations()
        await previous?.value
        prefetchTask = nil
        prefetchTaskID = nil
        prefetchTaskIsWhole = false
        prefetchInFlight.removeAll()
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

    private func upstreamForRead(entityID: String, fallbackURL: URL?, fallbackHeaders: [String: String]) async throws -> (URL, [String: String]) {
        guard let binding = upstreamBindings[entityID] else {
            guard let fallbackURL else { throw UpstreamExpiredError() }
            return (fallbackURL, fallbackHeaders)
        }
        switch binding.state {
        case .pending:
            let resolved = try await awaitUpstream(entityID: entityID)
            switch resolved {
            case .active(let url, let headers, _):
                markDownloadTriggered(entityID: entityID)
                return (url, headers)
            case .standby(let url, let headers, let displayURL):
                if let handler = upstreamBindings[entityID]?.onStandbyActivationNeeded {
                    return try await activateStandbyViaHandler(entityID: entityID, handler: handler)
                }
                activateUpstream(entityID: entityID, url: url, headers: headers, displayURL: displayURL)
                markDownloadTriggered(entityID: entityID)
                return (url, headers)
            case .expired:
                if let current = upstreamBindings[entityID],
                   let handler = current.onStandbyActivationNeeded {
                    switch current.state {
                    case .standbyDeferred, .offlineComplete, .standby:
                        return try await activateStandbyViaHandler(entityID: entityID, handler: handler)
                    default: break
                    }
                }
                throw UpstreamExpiredError()
            }
        case .active(let url, let headers, _):
            markDownloadTriggered(entityID: entityID)
            return (url, headers)
        case .standbyDeferred, .offlineComplete:
            guard let handler = binding.onStandbyActivationNeeded else { throw UpstreamExpiredError() }
            return try await activateStandbyViaHandler(entityID: entityID, handler: handler)
        case .standby(let url, let headers, let displayURL):
            if let handler = binding.onStandbyActivationNeeded {
                return try await activateStandbyViaHandler(entityID: entityID, handler: handler)
            }
            activateUpstream(entityID: entityID, url: url, headers: headers, displayURL: displayURL)
            markDownloadTriggered(entityID: entityID)
            return (url, headers)
        case .expired:
            throw UpstreamExpiredError()
        }
    }

    private func activateStandbyViaHandler(entityID: String, handler: @escaping @Sendable (String) async -> Bool) async throws -> (URL, [String: String]) {
        let operation: InflightOperation<Bool>
        if let existing = inflightStandbyActivations[entityID] {
            operation = existing
        } else {
            operation = InflightOperation<Bool>()
            inflightStandbyActivations[entityID] = operation
            operation.task = Task { [weak self, weak operation] in
                guard let self, let operation else { return }
                let activated = await handler(entityID)
                await self.finishStandbyOperation(entityID, operation: operation, result: .success(activated))
            }
        }
        let activated = try await awaitOperation(operation, key: .standby(entityID))
        guard activated else { throw UpstreamExpiredError() }
        guard let updated = upstreamBindings[entityID] else { throw CancellationError() }
        switch updated.state {
        case .active(let url, let headers, _):
            markDownloadTriggered(entityID: entityID)
            return (url, headers)
        case .expired:
            throw UpstreamExpiredError()
        default:
            throw CancellationError()
        }
    }

    private func finishStandbyOperation(_ entityID: String, operation: InflightOperation<Bool>, result: Result<Bool, Error>) {
        operation.finish(with: result)
        if inflightStandbyActivations[entityID] === operation { inflightStandbyActivations.removeValue(forKey: entityID) }
    }

    @discardableResult
    private func ensureBlock(_ entity: Entity, url: URL?, headers: [String: String], index: Int) async throws -> Bool {
        try Task.checkCancellation()
        guard !closed, !clearing else { throw CacheError.closed }
        let key = BlockKey(entityID: entity.id, index: index)
        if let removal = blockRemoval, removal.key == key {
            try await removal.task.value
            try Task.checkCancellation()
        }
        guard !closed, !clearing else { throw CacheError.closed }
        if hasBlock(entityID: entity.id, index: index) { return false }
        if isUpstreamExpired(entityID: entity.id) { throw UpstreamExpiredError() }
        guard let url else { throw UpstreamExpiredError() }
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
        return true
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
        case .standby(let entityID):
            if inflightStandbyActivations[entityID] === operation { inflightStandbyActivations.removeValue(forKey: entityID) }
        }
    }

    private func cancelInflightOperations() -> [Task<Void, Never>] {
        let blockOperations = Array(inflightBlocks.values)
        let refreshOperations = Array(inflightRefreshes.values)
        let standbyOperations = Array(inflightStandbyActivations.values)
        inflightBlocks.removeAll()
        inflightRefreshes.removeAll()
        inflightStandbyActivations.removeAll()
        for operation in blockOperations {
            operation.task?.cancel()
            operation.finish(with: Result<Void, Error>.failure(CancellationError()))
        }
        for operation in refreshOperations {
            operation.task?.cancel()
            operation.finish(with: Result<UpstreamRefreshOutcome, Error>.failure(CancellationError()))
        }
        for operation in standbyOperations {
            operation.task?.cancel()
            operation.finish(with: Result<Bool, Error>.failure(CancellationError()))
        }
        return blockOperations.compactMap { $0.task } + refreshOperations.compactMap { $0.task } + standbyOperations.compactMap { $0.task }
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
            guard [401, 403, 410].contains(status.statusCode) else { throw status }
            if let replacement = prefetchSources[entity.id], (replacement.0 != url || replacement.1 != headers) {
                do { response = try await Self.range(replacement.0, start, end, replacement.1, session) }
                catch let retryStatus as UpstreamStatusError {
                    guard [401, 403, 410].contains(retryStatus.statusCode) else { throw retryStatus }
                    switch await refreshUpstream(entity) {
                    case .transientFailure: throw status
                    case .expired:
                        coverageByEntity.withLock { $0.expired.insert(entity.id) }
                        throw UpstreamExpiredError()
                    case .refreshed(let refreshedURL, let refreshedHeaders):
                        do { response = try await Self.range(refreshedURL, start, end, refreshedHeaders, session) }
                        catch let retryStatus as UpstreamStatusError {
                            guard [401, 403, 410].contains(retryStatus.statusCode) else { throw retryStatus }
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
                    catch let retryStatus as UpstreamStatusError {
                        guard [401, 403, 410].contains(retryStatus.statusCode) else { throw retryStatus }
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
                guard identified.id == entity.id, identified.totalBytes == entity.totalBytes else {
                    refreshedDifferentEntities[entity.id] = RefreshedDifferentEntity(
                        entity: identified, url: replacementURL, headers: replacementHeaders
                    )
                    return .expired
                }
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

    private func readEvictionPage(excluding excludedIDs: [String]?, after cursor: EvictionCandidate?, limit: Int = 64) async throws -> [EvictionCandidate] {
        var clauses = ["pinned=0"]
        var bindings: [SQLiteValue] = []
        if let cursor {
            clauses.append("(last_accessed_at_ms,entity_id,block_index)>(?,?,?)")
            bindings.append(.integer(cursor.lastAccess))
            bindings.append(.text(cursor.key.entityID))
            bindings.append(.integer(cursor.key.index))
        }
        if let excludedIDs, !excludedIDs.isEmpty {
            let placeholders = Array(repeating: "?", count: excludedIDs.count).joined(separator: ",")
            clauses.append("entity_id NOT IN (\(placeholders))")
            for id in excludedIDs { bindings.append(.text(id)) }
        }
        bindings.append(.integer(limit))
        let sql = "SELECT entity_id,block_index,filename,byte_length,last_accessed_at_ms FROM film_video_cache_blocks WHERE \(clauses.joined(separator: " AND ")) ORDER BY last_accessed_at_ms,entity_id,block_index LIMIT ?"
        let queryBindings = bindings
        return try await database.read { db in
            try db.query(sql, queryBindings) { c in
                EvictionCandidate(key: BlockKey(entityID: try c.text(0), index: try c.integer(1)), filename: try c.text(2), length: try c.int64(3), lastAccess: try c.int64(4))
            }
        }
    }

    private func evictCandidate(_ candidate: EvictionCandidate) async throws -> Bool {
        guard !closed, !clearing, limitBytes > 0, let stored = cachedStoredBytes, stored > limitBytes else { return false }
        guard candidate.key.entityID != activeEntity?.id,
              readingBlocks[candidate.key] == nil,
              inflightBlocks[candidate.key] == nil else { return true }
        if let warming = warmingEntities[candidate.key.entityID] { try await warming.value }
        guard !closed, !clearing, limitBytes > 0, let storedAfterWarm = cachedStoredBytes, storedAfterWarm > limitBytes else { return false }
        guard candidate.key.entityID != activeEntity?.id,
              readingBlocks[candidate.key] == nil,
              inflightBlocks[candidate.key] == nil else { return true }
        let task = Task {
            defer { self.blockRemoval = nil }
            try await self.removeBlock(candidate)
        }
        blockRemoval = (candidate.key, task)
        try await task.value
        guard !closed, !clearing, limitBytes > 0, let remaining = cachedStoredBytes else { return false }
        return remaining > limitBytes
    }

    private func evict() async throws {
        evicting = true
        defer { evicting = false }
        guard !closed, !clearing, limitBytes > 0, let initialStored = cachedStoredBytes, initialStored > limitBytes else { return }
        guard let initialContext = shortVideoContext else {
            var cursor: EvictionCandidate?
            while !closed, !clearing, limitBytes > 0, let stored = cachedStoredBytes, stored > limitBytes {
                let rows = try await readEvictionPage(excluding: nil, after: cursor)
                guard !rows.isEmpty else { return }
                for candidate in rows {
                    guard try await evictCandidate(candidate) else { return }
                }
                if rows.count < 64 { return }
                cursor = rows.last
            }
            return
        }

        var protectedSeriesIDs = Set(initialContext.entityEpisodeOrders.keys)
        if let activeID = activeEntity?.id { protectedSeriesIDs.insert(activeID) }

        // Stage 1: Evict other films in LRU order using keyset cursor pagination.
        if protectedSeriesIDs.count <= 500 {
            let excluded = Array(protectedSeriesIDs)
            var cursor: EvictionCandidate?
            while !closed, !clearing, limitBytes > 0, let stored = cachedStoredBytes, stored > limitBytes {
                let rows = try await readEvictionPage(excluding: excluded, after: cursor)
                guard !rows.isEmpty else { break }
                for candidate in rows {
                    guard try await evictCandidate(candidate) else { return }
                }
                if rows.count < 64 { break }
                cursor = rows.last
            }
        } else {
            var cursor: EvictionCandidate?
            while !closed, !clearing, limitBytes > 0, let stored = cachedStoredBytes, stored > limitBytes {
                let rows = try await readEvictionPage(excluding: nil, after: cursor)
                guard !rows.isEmpty else { break }
                for candidate in rows where !protectedSeriesIDs.contains(candidate.key.entityID) {
                    guard try await evictCandidate(candidate) else { return }
                }
                if rows.count < 64 { break }
                cursor = rows.last
            }
        }

        guard !closed, !clearing, limitBytes > 0, let remainingAfterStage1 = cachedStoredBytes, remainingAfterStage1 > limitBytes else { return }

        // Stage 2: Evict current series blocks by rolling-window distance and opposite swipe side.
        let context = shortVideoContext ?? initialContext
        let seriesIDs = Set(context.entityEpisodeOrders.keys)
        guard !seriesIDs.isEmpty else { return }
        let rows: [EvictionCandidate]
        if seriesIDs.count <= 500 {
            let idList = Array(seriesIDs)
            let placeholders = Array(repeating: "?", count: idList.count).joined(separator: ",")
            let bindings = idList.map(SQLiteValue.text)
            rows = try await database.read { db in
                try db.query("SELECT entity_id,block_index,filename,byte_length,last_accessed_at_ms FROM film_video_cache_blocks WHERE pinned=0 AND entity_id IN (\(placeholders))", bindings) { c in
                    EvictionCandidate(key: BlockKey(entityID: try c.text(0), index: try c.integer(1)), filename: try c.text(2), length: try c.int64(3), lastAccess: try c.int64(4))
                }
            }
        } else {
            rows = try await database.read { db in
                try db.query("SELECT entity_id,block_index,filename,byte_length,last_accessed_at_ms FROM film_video_cache_blocks WHERE pinned=0", []) { c in
                    EvictionCandidate(key: BlockKey(entityID: try c.text(0), index: try c.integer(1)), filename: try c.text(2), length: try c.int64(3), lastAccess: try c.int64(4))
                }
            }
        }
        let activeID = activeEntity?.id
        let current = context.currentEpisodeOrder
        let preferredSide = context.swipeDirection < 0 ? 1 : -1
        let seriesCandidates = rows.filter { candidate in
            candidate.key.entityID != activeID &&
            seriesIDs.contains(candidate.key.entityID) &&
            readingBlocks[candidate.key] == nil &&
            inflightBlocks[candidate.key] == nil
        }.sorted { lhs, rhs in
            let leftOrder = context.entityEpisodeOrders[lhs.key.entityID] ?? current
            let rightOrder = context.entityEpisodeOrders[rhs.key.entityID] ?? current
            let leftDistance = abs(leftOrder - current), rightDistance = abs(rightOrder - current)
            if leftDistance != rightDistance { return leftDistance > rightDistance }
            let leftPreferred = (leftOrder - current).signum() == preferredSide
            let rightPreferred = (rightOrder - current).signum() == preferredSide
            if leftPreferred != rightPreferred { return leftPreferred }
            if lhs.lastAccess != rhs.lastAccess { return lhs.lastAccess < rhs.lastAccess }
            if lhs.key.index != rhs.key.index { return lhs.key.index > rhs.key.index }
            return lhs.key.entityID < rhs.key.entityID
        }
        for candidate in seriesCandidates {
            guard try await evictCandidate(candidate) else { return }
        }
    }

    private func removeBlock(_ candidate: EvictionCandidate) async throws {
        let key = candidate.key, length = candidate.length
        let (deleted, entityRemoved) = try await database.transaction { db in
            guard try db.execute("DELETE FROM film_video_cache_blocks WHERE entity_id=? AND block_index=? AND pinned=0 AND last_accessed_at_ms=?", [.text(key.entityID), .integer(key.index), .integer(candidate.lastAccess)]) > 0 else { return (false, false) }
            _ = try db.execute("UPDATE film_video_cache_entities SET stored_bytes=stored_bytes-? WHERE entity_id=?", [.integer(length), .text(key.entityID)])
            let removed = try db.execute("DELETE FROM film_video_cache_entities WHERE entity_id=? AND stored_bytes=0 AND NOT EXISTS (SELECT 1 FROM film_video_cache_blocks WHERE entity_id=?)", [.text(key.entityID), .text(key.entityID)]) > 0
            return (true, removed)
        }
        guard deleted else { return }
        cachedStoredBytes! -= length
        if activeEntity?.id == key.entityID, activeCenterBlock == key.index { activeCenterBlock = nil }
        lastTouches.removeValue(forKey: key)
        if entityRemoved { removeShortVideoEntityReferences(entityID: key.entityID) }
        coverageByEntity.withLock { state in state.blocks[key.entityID]?.remove(key.index); state.observer?(key.entityID) }
        let file = directory.appendingPathComponent(candidate.filename)
        try await Self.fileIO {
            guard Darwin.unlink(file.path) == 0 || errno == ENOENT else { throw Self.fileError() }
        }
    }

    private func repairCorruptBlock(entityID: String, index: Int) async throws {
        let key = BlockKey(entityID: entityID, index: index)
        if let removal = blockRemoval, removal.key == key {
            try await removal.task.value
        }
        let filename = "\(entityID)-\(index).block"
        let file = directory.appendingPathComponent(filename)
        try await Self.fileIO {
            if Darwin.unlink(file.path) != 0 && errno != ENOENT { throw Self.fileError() }
        }
        let deletedLength: Int64 = try await database.transaction { db in
            let recorded = try db.queryOne(
                "SELECT byte_length FROM film_video_cache_blocks WHERE entity_id=? AND block_index=?",
                [.text(entityID), .integer(index)]
            ) { try $0.int64(0) }
            guard let recorded else { return 0 }
            _ = try db.execute(
                "DELETE FROM film_video_cache_blocks WHERE entity_id=? AND block_index=?",
                [.text(entityID), .integer(index)]
            )
            _ = try db.execute(
                "UPDATE film_video_cache_entities SET stored_bytes=MAX(0, stored_bytes-?) WHERE entity_id=?",
                [.integer(recorded), .text(entityID)]
            )
            return recorded
        }
        if deletedLength > 0, let stored = cachedStoredBytes {
            cachedStoredBytes = max(0, stored - deletedLength)
        }
        lastTouches.removeValue(forKey: key)
        if activeEntity?.id == entityID, activeCenterBlock == index { activeCenterBlock = nil }
        coverageByEntity.withLock { state in state.blocks[entityID]?.remove(index); state.observer?(entityID) }
    }

    private nonisolated static func fileIO<T: Sendable>(_ action: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            fileQueue.async { continuation.resume(with: Result(catching: action)) }
        }
    }

    private nonisolated static func readFile(_ file: URL, expectedFileLength: Int64, offset: Int64, length: Int) async throws -> Data {
        try await fileIO {
            let fd = Darwin.open(file.path, O_RDONLY)
            guard fd >= 0 else { throw fileError() }
            defer { _ = Darwin.close(fd) }
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0 else { throw fileError() }
            guard Int64(info.st_size) == expectedFileLength else { throw CacheError.incompleteBlock }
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
        let hasAcceptEncoding = headers.keys.contains { $0.caseInsensitiveCompare("Accept-Encoding") == .orderedSame }
        var cursor = start
        var resolvedTotal: Int64?
        var targetEnd = end
        var contentType = ""
        var assembled = Data()
        while cursor <= targetEnd {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("bytes=\(cursor)-\(targetEnd)", forHTTPHeaderField: "Range")
            if !hasAcceptEncoding {
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            }
            for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw CacheError.rangeUnsupported }
            if [401, 403, 410].contains(http.statusCode) { throw UpstreamStatusError(statusCode: http.statusCode) }
            guard http.statusCode == 206 else { throw CacheError.rangeUnsupported }
            let contentRange = http.value(forHTTPHeaderField: "Content-Range")
            guard let parts = contentRange?.split(separator: " ").last?.split(separator: "/"), parts.count == 2,
                  let total = Int64(parts[1]), total > 0 else { throw CacheError.rangeUnsupported }
            if let existingTotal = resolvedTotal {
                guard existingTotal == total else { throw CacheError.rangeUnsupported }
            } else {
                resolvedTotal = total
                targetEnd = min(end, total - 1)
                guard cursor <= targetEnd else { throw CacheError.rangeUnsupported }
                contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
            }
            let interval = parts[0].split(separator: "-")
            guard interval.count == 2,
                  let actualStart = Int64(interval[0]), let actualEnd = Int64(interval[1]),
                  actualStart == cursor, actualEnd >= cursor, actualEnd <= targetEnd,
                  Int64(data.count) == actualEnd - actualStart + 1 else { throw CacheError.rangeUnsupported }
            if assembled.isEmpty && actualEnd == targetEnd {
                return RangeResult(data: data, total: total, type: contentType)
            }
            if assembled.isEmpty {
                assembled.reserveCapacity(Int(targetEnd - start + 1))
            }
            assembled.append(data)
            cursor = actualEnd + 1
        }
        return RangeResult(data: assembled, total: resolvedTotal, type: contentType)
    }
}
