#if os(iOS)
import MeowContracts
import MeowMusicPlatform

@MainActor
enum MusicPlaybackMatch {
    static func isActivelyPlaying(_ phase: PlaybackPhase) -> Bool { phase == .playing }
    static func isPlaybackLoading(wantsPlayback: Bool, isChangingQueue: Bool, isResolving: Bool, phase: PlaybackPhase) -> Bool {
        wantsPlayback && (isChangingQueue || isResolving || phase == .preparing || phase == .buffering)
    }
    static func songCollectionSourceID(ids: [String]) -> String { "song-collection:" + ids.joined(separator: ",") }

    static func matchesCollection(_ col: MusicPublicBrowseCollection, queue: MusicQueueController) -> Bool {
        let context = queue.current?.context
        return context?.sourceType == (col.kind == .album ? "album" : "playlist") &&
            context?.platform == col.platform.rawValue && context?.sourceId == col.nativeID
    }
    static func matchesHotSearch(queue: MusicQueueController) -> Bool {
        queue.current?.context.sourceType == "search-hot" && queue.current?.context.sourceId == "search.hot"
    }
    static func matchesSearchBatch(query: String, queue: MusicQueueController) -> Bool {
        queue.current?.context.sourceType == "search-song" && queue.current?.context.searchKeyword == query
    }
    static func matchesBrowseItem(_ item: MusicPublicBrowseItem, isHome: Bool, queue: MusicQueueController) -> Bool {
        let context = queue.current?.context
        switch item.content {
        case .collection(let col): return matchesCollection(col, queue: queue)
        case .daily(let platform): return context?.sourceType == "daily" && context?.platform == MusicPlatformID(accountPlatform: platform).rawValue && (context?.sourceId == "daily" || context?.dailyBranch != "style")
        case .action(.daily(let branch)): return context?.sourceType == "daily" && context?.platform == "wy" && context?.sourceId == (branch == .style ? "daily:style" : "daily")
        case .action(let action) where action.isPersonalFM:
            if queue.fmPlayback?.action.fmConfiguration == action.fmConfiguration { return true }
            if isHome, case .fm(.default, "", _) = action, queue.isFMActive, queue.fmPlayback?.action.isPersonalFM == true { return true }
            return false
        case .action(let action) where action.isHeartbeat: return queue.similarMode?.active == true && queue.similarMode?.provider == .heartbeat
        case .action(.similar(let ids, _)): return queue.similarMode?.active == true && queue.similarMode?.provider == .songRoaming && queue.similarMode?.sourceIDs == ids
        case .action(.similarArtist(let ids, _)): return queue.similarMode?.active == true && queue.similarMode?.provider == .artistRoaming && queue.similarMode?.sourceIDs == ids
        case .action(.songCollection(let ids)): return context?.sourceType == "song-collection" && context?.sourceId == songCollectionSourceID(ids: ids)
        case .track(let song): return queue.current?.songID == song.songID
        default: return false
        }
    }
    static func matchesBrowseSection(_ section: MusicPublicBrowseSection, isHome: Bool, queue: MusicQueueController) -> Bool {
        section.items.contains { matchesBrowseItem($0, isHome: isHome, queue: queue) }
    }
}
#endif
