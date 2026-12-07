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
    /// Encoded bytes admitted to caches; never a network or decoding input limit.
    private let maximumBytes: Int
    private let loadData: @Sendable (URL) async throws -> Data
    private let store = SingleFlightImageStore<String>(
        countLimit: 128,
        totalCostLimit: 24 * 1_024 * 1_024
    )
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
    }

    public func cached(_ url: URL) -> UIImage? {
        store.cached(Self.normalizedCacheKey(for: url))
    }

    public func close() async {
        await store.close()
    }

    public func debugCacheStats() -> DebugJSONValue {
        store.debugCacheStats()
    }

    public func debugClearMemoryCache() {
        store.debugClearMemoryCache()
    }

    public func read(_ url: URL, cachedData: Data? = nil) async throws -> (UIImage, Data?) {
        let cacheKey = Self.normalizedCacheKey(for: url)
        let byteCache = self.byteCache
        let revision = byteCache?.revision
        let maximumBytes = self.maximumBytes
        let loadData = self.loadData
        let output = try await store.read(
            cacheKey,
            bypassMemoryCache: cachedData != nil
        ) {
            try await Self.readBytes(
                url,
                cacheKey: cacheKey,
                cachedData: cachedData,
                maximumBytes: maximumBytes,
                byteCache: byteCache,
                revision: revision,
                loadData: loadData
            )
        }
        return (output.image, output.data)
    }

    /// Decoding and disk I/O stay off the UI actor.
    nonisolated private static func readBytes(
        _ url: URL,
        cacheKey: String,
        cachedData: Data?,
        maximumBytes: Int,
        byteCache: (any ArtworkByteCaching)?,
        revision: UUID?,
        loadData: @Sendable (URL) async throws -> Data
    ) async throws -> SingleFlightImageStore<String>.LoadOutput {
        try Task.checkCancellation()
        if let cachedData, let value = ArtworkImageDecoder.decode(cachedData) {
            try Task.checkCancellation()
            return .init(
                image: value,
                data: cachedData,
                expiresAt: nil,
                cacheInMemory: cachedData.count <= maximumBytes
            )
        }
        if let byteCache {
            let saved = await byteCache.read(resourceKey: cacheKey)
            try Task.checkCancellation()
            guard byteCache.revision == revision else { throw CancellationError() }
            if let saved {
                let notExpired = saved.expiresAt.map { $0 > Date() } ?? true
                if notExpired, saved.data.count <= maximumBytes,
                   let value = ArtworkImageDecoder.decode(saved.data) {
                    try Task.checkCancellation()
                    return .init(
                        image: value,
                        data: saved.data,
                        expiresAt: saved.expiresAt,
                        cacheInMemory: saved.data.count <= maximumBytes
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
        guard let value = ArtworkImageDecoder.decode(data) else {
            throw ArtworkLoadError.decodeFailed
        }
        try Task.checkCancellation()
        let cacheable = data.count <= maximumBytes
        if cacheable, let byteCache, let revision {
            let saved = await byteCache.store(data, forResourceKey: cacheKey, revision: revision)
            try Task.checkCancellation()
            guard byteCache.revision == revision else { throw CancellationError() }
            return .init(
                image: value,
                data: data,
                expiresAt: saved?.expiresAt,
                cacheInMemory: true
            )
        }
        return .init(image: value, data: data, expiresAt: nil, cacheInMemory: cacheable)
    }
}
#endif
