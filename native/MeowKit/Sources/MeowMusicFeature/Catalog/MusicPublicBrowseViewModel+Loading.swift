#if os(iOS)
import Foundation
import MeowMusicPlatform
import MeowMusicNativeService

@MainActor
extension MusicPublicBrowseViewModel {
    func read(_ request: MusicPublicBrowseRequest, cursor: MusicBrowseCursor?, refresh: Bool) async throws -> Loaded {
        switch request {
        case .detail(let collection):
            let result = try await catalog.publicDetail(collection, cursor: cursor, refresh: refresh)
            return songPage(result.songs, id: collection.id, title: result.collection.title,
                collection: result.collection, notice: result.notice, consumed: result.consumed)
        case .accountRecommendation(let platform, let kind, let title):
            let rows = try await catalog.recommendationTracks(platform: platform, kind: kind)
            return songPage(.init(items: rows, total: rows.count),
                id: platform.rawValue + ":" + kind, title: title)
        case .homeAction(let action, let title):
            return songPage(try await catalog.actionPage(action), id: "action", title: title)
        case .discovery(.home):
            let source = try await preferences.homeSourceSelection()
            let page = try await catalog.homePage(cursor: cursor, refresh: refresh)
            return .init(page: page, consumed: page.consumed, homeSource: source)
        case .discovery(let destination):
            let page = try await catalog.publicDiscovery(destination, cursor: cursor)
            let source = destination == .channels ? try await preferences.homeSourceSelection() : nil
            return .init(page: page, consumed: page.consumed, homeSource: source)
        }
    }

    func songPage(_ result: MusicSongPage, id: String, title: String,
                  collection: MusicPublicBrowseCollection? = nil, notice: String? = nil,
                  consumed: Int? = nil) -> Loaded {
        let items = result.items.enumerated().map { index, song in
            MusicPublicBrowseItem(id: "\(result.offset ?? 0):\(index):\(song.songID)",
                title: song.title, subtitle: song.artistText, artwork: song.coverURL, content: .track(song))
        }
        return .init(page: .init(sections: [.init(id: id, title: title, items: items)],
            continuation: result.continuation, notice: notice), collection: collection,
            total: result.total, dailyStyle: result.dailyStyle, consumed: consumed ?? result.items.count)
    }
}
#endif
