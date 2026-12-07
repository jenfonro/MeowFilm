import Foundation
import MeowMusicPlatform

extension MusicHomeCatalogService {
    public func searchPreferences() throws -> MusicSearchPreferencesSnapshot {
        try check()
        let (preferences, revision) = try database.searchPreferences()
        return .init(preferences: preferences, revision: revision)
    }

    public func updateSearchPreferences(_ preferences: MusicSearchPreferences, expectedRevision: Int) throws -> MusicSearchPreferencesSnapshot {
        try check()
        let preferences = try preferences.validated()
        try musicRequire((0..<musicMaxSafeInteger).contains(expectedRevision), .limit)
        try database.saveSearchPreferences(preferences, expectedRevision: expectedRevision)
        return .init(preferences: preferences, revision: expectedRevision + 1)
    }

    public func platforms() async throws -> [MusicPlatform] {
        try check()
        let inventory: [MusicPlatform] = [
            .init(id: "wy", title: "网易云音乐"),
            .init(id: "tx", title: "QQ 音乐"),
            .init(id: "kg", title: "酷狗音乐"),
            .init(id: "kw", title: "酷我音乐", lyrics: true, accountState: "unsupported"),
            .init(id: "mg", title: "咪咕音乐", lyrics: true, accountState: "unsupported")
        ]
        return inventory.filter { platformEnabled($0.id) }
    }

    public func search(platform: String, query: String, page: Int, limit: Int) async throws -> MusicSearchPage {
        try check(); try requirePlatform(platform)
        let port = publicPlatforms
        let request = beginSourceDiscoveryObservation(platform: platform, query: query, page: page, limit: limit, scope: .page)
        do {
            let result = try await requests.perform { try await port.search(platform: platform, query: query, page: page, limit: limit) }
            let observation = finishSourceDiscoveryObservation(request)
            let observed = try await recordSearchPage(result, observation: observation)
            let candidates = try result.items.map { try MusicModel.normalize($0) }
            let items = try displayTracks(result.items, candidates: candidates, songs: observed)
            return .init(platform: platform, query: query, page: page, limit: limit, total: result.total,
                         nextPage: result.nextPage, items: items, observation: observation)
        } catch {
            await recordSearchFailure(request, failure: MusicServiceError.sanitized(error))
            throw error
        }
    }

    public func recommendations(platform: MusicAccountPlatform, kind: String, cursor: String?) async throws -> MusicBrowsePage {
        try check(); try requirePlatform(platform.rawValue)
        guard let accounts else { throw MusicServiceError.unavailable }
        let result = try await requests.perform { try await accounts.nativeRecommendations(platform: platform, kind: kind, cursor: cursor) }
        return try await metadataPage(result)
    }

    public func accountCollections(platform: MusicAccountPlatform, cursor: String?) async throws -> MusicAccountCollectionPage {
        try check(); try requirePlatform(platform.rawValue)
        guard let accounts else { throw MusicServiceError.unavailable }
        return try await requests.perform { try await accounts.nativeCollections(platform: platform, cursor: cursor) }
    }

    public func accountTracks(platform: MusicAccountPlatform, collectionID: String, cursor: String?) async throws -> MusicBrowsePage {
        try check(); try requirePlatform(platform.rawValue)
        guard let accounts else { throw MusicServiceError.unavailable }
        let result = try await requests.perform { try await accounts.nativeTracks(platform: platform, collectionID: collectionID, cursor: cursor) }
        return try await metadataPage(result)
    }
}
