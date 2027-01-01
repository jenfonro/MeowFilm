#if os(iOS)
import UIKit
import MeowContracts
import MeowDebug

public enum ArtworkLoadError: Error, Sendable, Equatable {
    case invalidAddress
    case httpStatus(Int)
    case decodeFailed
    case transport

    public var isDeterministic: Bool {
        switch self {
        case .invalidAddress, .decodeFailed:
            return true
        case .httpStatus(let code):
            return [400, 401, 403, 404, 410].contains(code)
        case .transport:
            return false
        }
    }
}

/// Domain artwork image cache for Film and Music, backed by `SingleFlightImageStore<String>`.
/// Owns persistent byte-cache integration (`ArtworkByteCaching`) and HTTP data fetching.
@MainActor
public final class ArtworkImages {
    public enum DecodeBucket: Int, Hashable, Sendable {
        case thumbnail = 240, card = 480, full = 720

        public var satisfactoryBuckets: [DecodeBucket] {
            switch self {
            case .thumbnail: return [.thumbnail, .card, .full]
            case .card: return [.card, .full]
            case .full: return [.full]
            }
        }
    }

    public static func decodeBucket(forMaxPixelSize maxPixelSize: Int?) -> DecodeBucket {
        guard let maxPixelSize else { return .full }
        if maxPixelSize <= 240 { return .thumbnail }
        if maxPixelSize <= 480 { return .card }
        return .full
    }

    private actor ByteLoadCoalescer {
        struct FlightKey: Hashable, Sendable {
            let cacheKey: String
            let storeRevision: UUID
            let byteCacheRevision: UUID?
        }

        struct ByteResult: @unchecked Sendable {
            let data: Data
            let expiresAt: Date?
            let cacheInMemory: Bool
            let image: UIImage
            let decodedPixelSize: Int
        }

        private var inFlight: [FlightKey: Task<ByteResult, Error>] = [:]

        func fetchAndCacheBytes(
            url: URL,
            cacheKey: String,
            storeRevision: UUID,
            maximumBytes: Int,
            byteCache: (any ArtworkByteCaching)?,
            byteCacheRevision: UUID?,
            loadData: @escaping @Sendable (URL) async throws -> Data,
            validationMaxPixelSize: Int
        ) async throws -> ByteResult {
            let key = FlightKey(
                cacheKey: cacheKey,
                storeRevision: storeRevision,
                byteCacheRevision: byteCacheRevision
            )
            let task: Task<ByteResult, Error>
            if let existing = inFlight[key] {
                task = existing
            } else {
                let created = Task<ByteResult, Error> {
                    try await Self.performFetch(
                        url: url,
                        cacheKey: cacheKey,
                        maximumBytes: maximumBytes,
                        byteCache: byteCache,
                        revision: byteCacheRevision,
                        loadData: loadData,
                        validationMaxPixelSize: validationMaxPixelSize
                    )
                }
                inFlight[key] = created
                task = created
            }
            defer {
                if inFlight[key] == task {
                    inFlight[key] = nil
                }
            }
            return try await task.value
        }

        func cancelAll() async {
            let tasks = Array(inFlight.values)
            inFlight.removeAll()
            for task in tasks { task.cancel() }
            for task in tasks { _ = try? await task.value }
        }

        private static func performFetch(
            url: URL,
            cacheKey: String,
            maximumBytes: Int,
            byteCache: (any ArtworkByteCaching)?,
            revision: UUID?,
            loadData: @Sendable (URL) async throws -> Data,
            validationMaxPixelSize: Int
        ) async throws -> ByteResult {
            try Task.checkCancellation()
            if let byteCache {
                let saved = await byteCache.read(resourceKey: cacheKey)
                try Task.checkCancellation()
                guard byteCache.revision == revision else { throw CancellationError() }
                if let saved {
                    let notExpired = saved.expiresAt.map { $0 > Date() } ?? true
                    if notExpired, saved.data.count <= maximumBytes,
                       let decoded = ArtworkImageDecoder.decode(saved.data, maxPixelSize: validationMaxPixelSize) {
                        try Task.checkCancellation()
                        return ByteResult(
                            data: saved.data,
                            expiresAt: saved.expiresAt,
                            cacheInMemory: saved.data.count <= maximumBytes,
                            image: decoded,
                            decodedPixelSize: validationMaxPixelSize
                        )
                    }
                    if let revision {
                        await byteCache.remove(resourceKey: cacheKey, revision: revision)
                    }
                }
            }
            try Task.checkCancellation()
            let data: Data
            do {
                data = try await loadData(url)
            } catch let error as ArtworkLoadError {
                throw error
            } catch let error as URLError {
                switch error.code {
                case .cancelled:
                    throw CancellationError()
                case .badURL, .unsupportedURL:
                    throw ArtworkLoadError.invalidAddress
                case .cannotDecodeRawData, .cannotDecodeContentData:
                    throw ArtworkLoadError.decodeFailed
                default:
                    throw ArtworkLoadError.transport
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ArtworkLoadError.transport
            }
            try Task.checkCancellation()
            if let byteCache, byteCache.revision != revision { throw CancellationError() }
            guard let decoded = ArtworkImageDecoder.decode(data, maxPixelSize: validationMaxPixelSize) else {
                throw ArtworkLoadError.decodeFailed
            }
            try Task.checkCancellation()
            let cacheable = data.count <= maximumBytes
            if cacheable, let byteCache, let revision {
                let saved = await byteCache.store(data, forResourceKey: cacheKey, revision: revision)
                try Task.checkCancellation()
                guard byteCache.revision == revision else { throw CancellationError() }
                return ByteResult(
                    data: data,
                    expiresAt: saved?.expiresAt,
                    cacheInMemory: true,
                    image: decoded,
                    decodedPixelSize: validationMaxPixelSize
                )
            }
            return ByteResult(
                data: data,
                expiresAt: nil,
                cacheInMemory: true,
                image: decoded,
                decodedPixelSize: validationMaxPixelSize
            )
        }
    }

    /// Encoded bytes admitted to caches; never a network or decoding input limit.
    private let maximumBytes: Int
    private let loadData: @Sendable (URL) async throws -> Data
    private let store = SingleFlightImageStore<String>(
        countLimit: 512,
        totalCostLimit: 48 * 1_024 * 1_024
    )
    private let byteCoalescer = ByteLoadCoalescer()
    private var byteCache: (any ArtworkByteCaching)?

    public var revision: UUID { byteCache?.revision ?? store.revision }

    public init(
        maximumBytes: Int,
        byteCache: (any ArtworkByteCaching)? = nil,
        loadData: @escaping @Sendable (URL) async throws -> Data
    ) {
        self.maximumBytes = maximumBytes
        self.byteCache = byteCache
        self.loadData = loadData
    }

    public nonisolated static func normalizedCacheKey(for url: URL) -> String {
        if let host = url.host?.lowercased(),
           ["127.0.0.1", "localhost", "::1"].contains(host),
           url.path.hasPrefix("/v1/douban/images/") || url.path.hasPrefix("/v1/tmdb/images/") {
            if let query = url.query, !query.isEmpty {
                return "\(url.path)?\(query)"
            }
            return url.path
        }
        return url.absoluteString
    }

    public func setByteCache(_ value: (any ArtworkByteCaching)?) {
        store.reopen()
        byteCache = value
        Task { [byteCoalescer] in
            await byteCoalescer.cancelAll()
        }
    }

    public func cachedBucketed(_ url: URL, maxPixelSize: Int? = nil) -> (image: UIImage, bucket: DecodeBucket)? {
        let key = Self.normalizedCacheKey(for: url)
        for bucket in Self.decodeBucket(forMaxPixelSize: maxPixelSize).satisfactoryBuckets {
            if let image = store.cached(Self.memoryKey(key, bucket: bucket)) { return (image, bucket) }
        }
        return nil
    }

    public func cached(_ url: URL, maxPixelSize: Int? = nil) -> UIImage? {
        cachedBucketed(url, maxPixelSize: maxPixelSize)?.image
    }

    public func close() async {
        await store.close()
        await byteCoalescer.cancelAll()
    }

    public func debugCacheStats() -> DebugJSONValue {
        store.debugCacheStats()
    }

    public func debugClearMemoryCache() {
        store.debugClearMemoryCache()
    }

    public func read(_ url: URL, cachedData: Data? = nil, maxPixelSize: Int? = nil) async throws -> (UIImage, Data?) {
        if cachedData == nil, let image = cached(url, maxPixelSize: maxPixelSize) { return (image, nil) }
        let cacheKey = Self.normalizedCacheKey(for: url)
        let bucket = Self.decodeBucket(forMaxPixelSize: maxPixelSize)
        let memoryKey = Self.memoryKey(cacheKey, bucket: bucket)
        let storeRevision = store.revision
        let byteCache = self.byteCache
        let byteCacheRevision = byteCache?.revision
        let maximumBytes = self.maximumBytes
        let loadData = self.loadData
        let byteCoalescer = self.byteCoalescer
        let output = try await store.read(
            memoryKey,
            bypassMemoryCache: cachedData != nil
        ) {
            try await Self.readBytes(
                url,
                cacheKey: cacheKey,
                cachedData: cachedData,
                storeRevision: storeRevision,
                maximumBytes: maximumBytes,
                byteCache: byteCache,
                byteCacheRevision: byteCacheRevision,
                loadData: loadData,
                byteCoalescer: byteCoalescer,
                maxPixelSize: bucket.rawValue
            )
        }
        return (output.image, output.data)
    }

    public func load(_ url: URL, maxPixelSize: Int? = nil) async throws -> UIImage {
        try await read(url, maxPixelSize: maxPixelSize).0
    }

    private static func memoryKey(_ key: String, bucket: DecodeBucket) -> String { "\(key)#\(bucket.rawValue)" }

    /// Decoding and disk I/O stay off the UI actor.
    nonisolated private static func readBytes(
        _ url: URL,
        cacheKey: String,
        cachedData: Data?,
        storeRevision: UUID,
        maximumBytes: Int,
        byteCache: (any ArtworkByteCaching)?,
        byteCacheRevision: UUID?,
        loadData: @escaping @Sendable (URL) async throws -> Data,
        byteCoalescer: ByteLoadCoalescer,
        maxPixelSize: Int
    ) async throws -> SingleFlightImageStore<String>.LoadOutput {
        try Task.checkCancellation()
        if let cachedData, let value = ArtworkImageDecoder.decode(cachedData, maxPixelSize: maxPixelSize) {
            try Task.checkCancellation()
            return .init(
                image: value,
                data: cachedData,
                expiresAt: nil,
                cacheInMemory: cachedData.count <= maximumBytes
            )
        }
        let fetched = try await byteCoalescer.fetchAndCacheBytes(
            url: url,
            cacheKey: cacheKey,
            storeRevision: storeRevision,
            maximumBytes: maximumBytes,
            byteCache: byteCache,
            byteCacheRevision: byteCacheRevision,
            loadData: loadData,
            validationMaxPixelSize: maxPixelSize
        )
        try Task.checkCancellation()
        let value: UIImage
        if fetched.decodedPixelSize == maxPixelSize {
            value = fetched.image
        } else {
            guard let decoded = ArtworkImageDecoder.decode(fetched.data, maxPixelSize: maxPixelSize) else {
                throw ArtworkLoadError.decodeFailed
            }
            value = decoded
        }
        try Task.checkCancellation()
        return .init(
            image: value,
            data: fetched.data,
            expiresAt: fetched.expiresAt,
            cacheInMemory: fetched.cacheInMemory
        )
    }
}
#endif
