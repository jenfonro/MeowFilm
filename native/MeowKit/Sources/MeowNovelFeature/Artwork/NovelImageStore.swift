#if os(iOS)
import UIKit
import MeowContracts
import MeowStorage
import MeowDebug
import MeowUI

/// Novel image cache and loader (covers + reader illustrations), delegating all
/// single-flight dedup, memory caching, and drain lifecycle to `MeowUI.SingleFlightImageStore`
/// and persistent byte storage to the shared `SQLiteArtworkByteCache`.
@MainActor
public final class NovelImageStore {
    public struct Key: Hashable, Sendable {
        public let installationId: String
        public let revision: Int
        public let bookUrl: String
        public let url: String
        public let kind: String

        public init(source: NovelSource, bookUrl: String, url: String, kind: String) {
            self.installationId = source.installationId
            self.revision = source.revision
            self.bookUrl = bookUrl
            self.url = url
            self.kind = kind
        }

        var resourceKey: String {
            "novel:\(installationId):\(revision):\(kind):\(bookUrl):\(url)"
        }
    }

    private let sourcesClient: NovelSourceClient
    private let store = SingleFlightImageStore<Key>(
        countLimit: 128,
        totalCostLimit: 24 * 1_024 * 1_024
    )
    private var byteCache: SQLiteArtworkByteCache?

    public init(sourcesClient: NovelSourceClient, byteCache: SQLiteArtworkByteCache? = nil) {
        self.sourcesClient = sourcesClient
        self.byteCache = byteCache
    }

    public func setByteCache(_ cache: SQLiteArtworkByteCache?) {
        store.reopen()
        byteCache = cache
    }

    public func cached(source: NovelSource, bookUrl: String, url: String, kind: String) -> UIImage? {
        store.cached(Key(source: source, bookUrl: bookUrl, url: url, kind: kind))
    }

    public func read(source: NovelSource, book: NovelBook, url: String, kind: String) async throws -> UIImage {
        let key = Key(source: source, bookUrl: book.bookUrl, url: url, kind: kind)
        let resourceKey = key.resourceKey
        let maxPixelSize = kind == "cover" ? 360 : 1_440
        let client = sourcesClient
        let byteCache = self.byteCache
        let revision = byteCache?.revision
        let output = try await store.read(key) {
            if let byteCache {
                if let saved = await byteCache.read(resourceKey: resourceKey) {
                    try Task.checkCancellation()
                    guard byteCache.revision == revision else { throw CancellationError() }
                    if saved.data.count <= SQLiteArtworkByteCache.maximumImageBytes,
                       let decoded = ArtworkImageDecoder.decode(
                        saved.data,
                        maxPixelSize: maxPixelSize,
                        requireCompleteContainer: false
                       ) {
                        return .init(image: decoded, data: saved.data, expiresAt: saved.expiresAt, cacheInMemory: true)
                    }
                    if let revision {
                        await byteCache.remove(resourceKey: resourceKey, revision: revision)
                    }
                }
            }
            let bytes = try await client.readImage(
                source: source,
                book: book,
                url: url,
                kind: kind
            )
            try Task.checkCancellation()
            if let byteCache, byteCache.revision != revision { throw CancellationError() }
            guard let decoded = ArtworkImageDecoder.decode(
                bytes,
                maxPixelSize: maxPixelSize,
                requireCompleteContainer: false
            ) else { throw NovelError.invalidResponse }
            if bytes.count <= SQLiteArtworkByteCache.maximumImageBytes,
               let byteCache,
               let revision {
                _ = await byteCache.store(bytes, forResourceKey: resourceKey, revision: revision)
                try Task.checkCancellation()
                guard byteCache.revision == revision else { throw CancellationError() }
            }
            return .init(image: decoded, data: bytes, expiresAt: nil, cacheInMemory: true)
        }
        return output.image
    }

    public func invalidate(activeSources: [NovelSource]) {
        let activePairs = Set(activeSources.filter(\.enabled).map { "\($0.installationId)\u{1F}\($0.revision)" })
        store.invalidate { key in
            !activePairs.contains("\(key.installationId)\u{1F}\(key.revision)")
        }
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
}
#endif
