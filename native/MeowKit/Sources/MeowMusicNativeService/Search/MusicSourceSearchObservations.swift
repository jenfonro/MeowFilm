import Foundation
import MeowMusicPlatform

extension MusicSourceResolutionService {
    public func observeSearchPages(_ pages: [MusicSearchPage], references: [MusicReference]) async throws {
        try await recordObservedSearchPages(pages, references: references)
    }
}
