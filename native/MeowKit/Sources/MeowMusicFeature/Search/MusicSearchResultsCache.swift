// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import MeowMusicPlatform
import MeowContracts
import Foundation

/// One successful-page budget per business owner and search access generation.
public enum MusicSearchResultsCache {
    public struct Key: Hashable, Sendable {
        let kind: MusicSearchSection
        let platform: MusicPlatformID
        let query: String
        let access: String
        let request: MusicSearchPagination.Request
    }
    public enum Page: Sendable {
        case songs(MusicSongPage)
        case playlists(MusicCollectionPage)
    }
    public typealias Storage = AsyncValueCache<Key, Page>

    public static func make() -> Storage {
        .init(capacity: nil, maximumCost: 32 * 1024 * 1024, cost: { (value: Page) -> Int in
            switch value {
            case .songs(let page):
                var cost = 256
                for track in page.items {
                    cost += track.songID.utf8.count + track.title.utf8.count
                    cost += track.artistText.utf8.count + track.album.utf8.count
                    cost += (track.coverURL?.absoluteString.utf8.count ?? 0) + 256
                    for source in track.sources {
                        cost += source.sourceKey.utf8.count + source.nativeID.utf8.count + 64
                    }
                }
                return cost
            case .playlists(let page):
                var cost = 256
                for playlist in page.items {
                    cost += playlist.id.utf8.count + playlist.title.utf8.count
                    cost += playlist.creator.utf8.count + (playlist.artwork?.absoluteString.utf8.count ?? 0) + 192
                }
                return cost
            }
        })
    }
}
#endif
