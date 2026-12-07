import Foundation
import MeowMusicPlatform
import MeowRuntime

/// Page continuation belongs to one native request/access lifetime. It carries
/// the provider's continuation, never a content digest or platform authority.
struct MusicNativePublicBrowseCursor {
    let offset: Int
    let remote: RuntimeValue
    static func read(_ text: String?, key: String) throws -> Self {
        guard let text else { return .init(offset: 0, remote: .object([:])) }
        guard let data = Data(base64Encoded: text) else { throw MusicServiceError.invalidRequest }
        let row: RuntimeValue
        do { row = try RuntimeJSON.decode(data) } catch { throw MusicServiceError.invalidRequest }
        try musicRequire(row[music: "key"].musicText == key, .staleResult)
        guard let num = row[music: "offset"].musicNumber, num.isFinite, num.rounded(.towardZero) == num,
              let offset = Int(exactly: num) else {
            throw MusicServiceError.invalidRequest
        }
        let remote = row[music: "remote"]
        return .init(offset: offset, remote: remote == .null ? .object([:]) : remote)
    }
    func encode(key: String, offset: Int, remote: RuntimeValue = .object([:])) throws -> String {
        let payload: RuntimeValue = .object([
            "key": .string(key),
            "offset": .number(Double(offset)),
            "remote": remote
        ])
        return try RuntimeJSON.encode(payload).base64EncodedString()
    }
}

extension MusicHomeCatalogService {
    public func publicPlaylistSummaries(platform: MusicPublicBrowsePlatform, ids: [String]) async throws -> [MusicPublicBrowseCollection] {
        try check(); try requirePlatform(platform.rawValue)
        let port = publicPlatforms
        let result = try await requests.perform(label: "publicBrowse") {
            try await port.playlistSummaries(platform: platform, ids: ids)
        }
        try check()
        return result
    }
    public func refreshPublicCollection(_ collection: MusicPublicBrowseCollection) async {
        guard !closed else { return }
        await publicPlatforms.invalidateCollection(collection)
    }
    public func publicPlaylists(platform: MusicPublicBrowsePlatform, query: String,
                                cursor: String?) async throws -> MusicPublicBrowseCollectionPage {
        try check(); try requirePlatform(platform.rawValue)
        let limit = 30, key = "search:" + platform.rawValue + ":" + query
        let position = try MusicNativePublicBrowseCursor.read(cursor, key: key)
        let page = position.offset / limit + 1
        let result = try await searchPublicPlaylists(platform: platform, query: query, page: page, limit: limit)
        try check()
        let next = try result.nextPage.map { try position.encode(key: key, offset: ($0 - 1) * limit) }
        return .init(items: result.items, total: result.total, cursor: next)
    }
    public func searchPublicPlaylists(platform: MusicPublicBrowsePlatform, query: String,
                                      page: Int, limit: Int) async throws -> MusicPlaylistSearchPage {
        try check(); try requirePlatform(platform.rawValue)
        let port = publicPlatforms
        let result = try await requests.perform(label: "publicBrowse") {
            try await port.browsePlaylists(platform: platform, query: query, page: page, limit: limit)
        }
        try check()
        return .init(platform: platform, query: query, page: page, limit: limit, total: result.total,
                     nextPage: result.nextPage, items: result.items)
    }
    public func publicDetail(_ collection: MusicPublicBrowseCollection, cursor: String?) async throws -> MusicPublicBrowseDetail {
        try check(); try requirePlatform(collection.platform.rawValue)
        let key = "detail:" + collection.id
        let position = try MusicNativePublicBrowseCursor.read(cursor, key: key)
        let port = publicPlatforms
        let result = try await requests.perform(label: "publicBrowse") {
            try await port.browseDetail(collection, continuation: position.remote)
        }
        try check()
        let next = try result.continuation.map { try position.encode(key: key,
            offset: position.offset + result.consumed, remote: $0) }
        let rows = try await metadataPage(.init(items: result.tracks)).items
        try check()
        let members = try rows.enumerated().map { index, track in
            MusicPublicBrowseMember(nativeID: try MusicWireCodec.extractSongmid(from: result.tracks[index].data),
                sourcePosition: result.sourcePositions.indices.contains(index) ? result.sourcePositions[index] : nil, track: track)
        }
        return .init(collection: result.collection, members: members, total: result.total, cursor: next,
                     notice: result.notice, consumed: result.consumed)
    }
    public func publicDiscovery(_ destination: MusicPublicBrowseDestination, cursor: String?) async throws -> MusicPublicBrowsePage {
        try check()
        if destination == .home { return try await homePage(cursor: cursor, refresh: false) }
        if destination == .featured { return try await scopedHomePage(destination, cursor: cursor, refresh: false) }
        if case .channel(let channel, _) = destination,
           channel.kind == .artistActivity || channel.kind == .featured || channel.kind == .vip {
            return try await scopedHomePage(destination, cursor: cursor, refresh: false)
        }
        if case .daily(let platform) = destination {
            try requirePlatform(platform.rawValue)
            let key = "daily:" + platform.rawValue
            let position = try MusicNativePublicBrowseCursor.read(cursor, key: key)
            guard let accounts else { throw MusicServiceError.authRequired }
            let remote = position.remote[music: "cursor"].musicText
            let page = try await requests.perform(label: "publicBrowse") {
                try await accounts.nativeRecommendations(platform: platform, kind: "daily", cursor: remote.isEmpty ? nil : remote)
            }
            try check()
            let tracks = try await metadataPage(page).items
            let items = tracks.map { MusicPublicBrowseItem(id: $0.songId, title: $0.title, subtitle: $0.artist,
                artwork: $0.artwork, content: .track($0)) }
            let next = try page.cursor.map { try position.encode(key: key, offset: position.offset + items.count,
                remote: .object(["cursor": .string($0)])) }
            return .init(sections: [.init(id: key, title: "每日推荐", items: items)], cursor: next)
        }
        let selectedSource = try currentHomeSource(), sourceRevision = try loadHomeSource().revision
        let source: MusicPublicBrowsePlatform
        if case .channel(let channel, _) = destination {
            try requireHomeSource(channel.platform); source = channel.platform
        } else { source = selectedSource }
        let key = source.rawValue + ":" + MusicNativePublicBrowseDiscovery.key(destination) + ":" + String(sourceRevision)
        let position = try MusicNativePublicBrowseCursor.read(cursor, key: key), port = publicPlatforms
        let result = try await requests.perform(label: "musicHome") {
            try await port.browseDiscovery(destination, source: source, remote: position.remote)
        }
        try checkHomeSource(selectedSource, revision: sourceRevision)
        let songs = try await publicSongMetadata(result)
        try checkHomeSource(selectedSource, revision: sourceRevision)
        let sections = try publicSections(result, prefix: key + ":", songs: songs)
        let next = try result.next.map { try position.encode(key: key, offset: position.offset + 1, remote: $0) }
        return .init(sections: sections, cursor: next, filters: result.filters, selectedFilter: result.selected,
                     notice: result.notice, consumed: result.consumed)
    }
    func publicSections(_ result: MusicNativePublicBrowseDiscovery, prefix: String,
                        songs: [Data: MusicSongRecord]) throws -> [MusicPublicBrowseSection] {
        try result.sections.map { section in
            let tabs = try section.tabs.map { tab in
                MusicPublicBrowseSectionTab(id: tab.id, title: tab.title,
                    items: try publicItems(tab.items, layout: section.layout, songs: songs))
            }
            let items = tabs.isEmpty ? try publicItems(section.items, layout: section.layout, songs: songs) :
                (tabs.first { $0.id == section.selectedTab } ?? tabs.first)?.items ?? []
            return .init(id: prefix + section.id, title: section.title, items: items, layout: section.layout,
                avatars: section.avatars, channel: section.channel, filters: section.filters,
                selectedFilter: section.selectedFilter, error: section.error, tabs: tabs, selectedTab: section.selectedTab)
        }
    }
    private func publicItems(_ rows: [MusicNativePublicBrowseItem], layout: MusicPublicBrowseSection.Layout,
                             songs: [Data: MusicSongRecord]) throws -> [MusicPublicBrowseItem] {
        try rows.map { item in
            let content: MusicPublicBrowseContent
            var title = item.title, subtitle = item.subtitle, artwork = item.artwork
            switch item.content {
            case .collection(let value): content = .collection(value)
            case .channel(let value): content = .channel(value)
            case .daily: content = .daily(.netease)
            case .unavailable: content = .unavailable
            case .action(let action): content = .action(action)
            case .song(let value):
                if let song = songs[publicSongMetadataKey(value)] { content = .track(try repositoryTrack(song)) }
                else { content = .unavailable }
            case .record(let id):
                let track = try repositoryTrack(repositorySong(id, read())); content = .track(track)
                if item.kind == nil { title = track.title; subtitle = track.artist; artwork = track.artwork }
            }
            let displayPreviews = try item.previewSongs.map { value -> MusicRemoteTrack in
                guard let song = songs[publicSongMetadataKey(value)] else { return MusicModel.displayTrack(value) }
                return try repositoryTrack(song)
            }
            var displayOnly = displayPreviews.makeIterator()
            let preview = item.previewSongIDs.isEmpty ? displayPreviews : try item.previewSongIDs.compactMap { id in
                if let id { return try repositoryTrack(repositorySong(id, read())) }
                return displayOnly.next()
            }
            let ranking = item.ranking.map { ranking in
                MusicPublicBrowseRanking(preview: ranking.preview.map { entry in
                    guard let track = preview.first(where: {
                        $0.songId == entry.id || $0.sources.contains { $0.nativeId == entry.id }
                    }) else { return entry }
                    return .init(id: track.songId, title: track.title, artist: track.artist, artwork: track.artwork,
                                 rank: entry.rank, lastRank: entry.lastRank)
                }, songArtwork: preview.isEmpty ? ranking.songArtwork : preview[0].artwork,
                   updateFrequency: ranking.updateFrequency)
            }
            return .init(id: item.id, title: title, subtitle: subtitle, artwork: artwork, content: content,
                ranking: ranking, previewSongs: preview,
                coverLabel: item.coverLabel, requiresAccount: item.requiresAccount,
                kind: item.kind, label: item.label, presentation: item.presentation, coverRef: item.coverRef,
                contextText: item.contextText, playCount: item.playCount)
        }
    }
}
