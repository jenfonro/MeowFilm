import Foundation
import MeowRuntime

public final class MusicPlatformCatalog: Sendable {
    public let client: MusicPlatformClient
    public init(client: MusicPlatformClient) { self.client = client }
    private func call(_ platform: String, _ operation: String, _ parameters: RuntimeObject = [:]) async throws -> RuntimeValue {
        try await client.request(platform: platform, operation: operation, parameters: parameters)
    }
    public static func count(_ value: RuntimeValue) -> Int? { value.intValue }
    private static func page(_ value: RuntimeValue) throws -> MusicSongPage {
        .init(items: try MusicWireCodec.songs(value), total: count(value[music: "total"]) ?? value[music: "items"].musicArray.count,
              nextPage: count(value[music: "continuation"][music: "page"]),
              continuation: try MusicBrowseCursor(value[music: "continuation"]),
              dailyStyle: value[music: "category"].stringValue.flatMap { $0.isEmpty ? nil : $0 }.map { category in
                  .init(category: category, tags: value[music: "tags"].musicArray.map {
                      .init(id: $0[music: "id"].musicText, name: $0[music: "name"].musicText)
                  })
              },
              expiresAt: MusicWireCodec.date(value[music: "expiresAt"]), hasMore: value[music: "hasMore"].boolValue,
              offset: count(value[music: "offset"]), artwork: MusicArtworkURL.normalized(value[music: "cover"].musicText),
              recommendations: value[music: "recommendations"].musicArray.map { row in
                  .init(id: MusicWireCodec.exactID(MusicWireCodec.fromRuntimeValue(row[music: "id"])),
                        algorithm: MusicWireCodec.durableString(row[music: "alg"].musicText),
                        source: MusicWireCodec.durableString(row[music: "source"].musicText),
                        feedbackSource: MusicWireCodec.durableString(row[music: "feedbackSource"].musicText),
                        feedbackSourceID: MusicWireCodec.durableString(row[music: "feedbackSourceId"].musicText))
              })
    }
    public func search(platform: MusicPlatformID, query: String, page: Int = 1, limit: Int = 30) async throws -> MusicSongPage {
        var result = try Self.page(await call(platform.rawValue, "search", ["keyword": .string(query), "kind": .string("songs"),
            "page": .number(Double(page)), "limit": .number(Double(limit))]))
        // A provider may return display metadata without a recording. Keep the
        // original page positions for ranking, but never adopt such rows.
        result.items = result.items.enumerated().compactMap { index, item in
            guard !item.sources.isEmpty else { return nil }
            var song = item
            song.sourcePosition = index
            return song
        }
        return result
    }
    public func searchCollections(platform: MusicPlatformID, query: String, page: Int = 1, limit: Int = 30) async throws -> MusicCollectionPage {
        let value = try await call(platform.rawValue, "search", ["keyword": .string(query), "kind": .string("playlists"),
            "page": .number(Double(page)), "limit": .number(Double(limit))])
        return .init(items: try Self.collections(value[music: "items"], platform: platform), total: Self.count(value[music: "total"]) ?? 0,
            nextPage: Self.count(value[music: "continuation"][music: "page"]))
    }
    public func browse(_ destination: MusicPublicBrowseDestination, platform: MusicPlatformID,
                       continuation cursor: MusicBrowseCursor? = nil, refresh: Bool = false) async throws -> MusicPublicBrowsePage {
        let continuation = try cursor?.runtimeValue() ?? .null
        let operation: String, params: RuntimeObject
        switch destination {
        case .home, .featured:
            operation = "home"
            var next: RuntimeObject = ["featured": .bool(destination == .featured), "continuation": continuation]
            if refresh { next["refresh"] = .bool(true) }
            params = next
        case .channels: operation = "channels"; params = [:]
        case .channel(let channel, let tag):
            switch channel.kind {
            case .chart: operation = "charts"; params = ["kind": .string(channel.id)]
            case .artistActivity: operation = "artistActivity"; params = ["before": continuation[music: "before"]]
            default: operation = "channel"; params = ["id": .string(channel.id), "name": .string(channel.title),
                "pageCode": .string(channel.pageCode), "tag": .string(tag), "continuation": continuation]
            }
        case .daily: throw MusicServiceError.unsupported
        }
        let result = try await call(platform.rawValue, operation, params)
        return try operation == "channels" ? Self.directory(result, platform: platform) : Self.discovery(result, platform: platform)
    }
    public func detail(_ collection: MusicPublicBrowseCollection, continuation cursor: MusicBrowseCursor? = nil,
                       complete: Bool = false, target: RuntimeObject? = nil) async throws -> MusicPublicBrowseDetail {
        let continuation = try cursor?.runtimeValue() ?? .null
        var params = target ?? ["id": .string(collection.nativeID)]
        params["continuation"] = continuation; params["page"] = continuation[music: "page"].musicNumber.map(RuntimeValue.number) ?? .number(1)
        params["limit"] = .number(30)
        let operation = complete && collection.kind == .playlist ? "playlist.complete" : collection.kind.rawValue
        let value = try await call(collection.platform.rawValue, operation, params)
        return .init(collection: try Self.collection(value, platform: collection.platform, kind: collection.kind),
            songs: try Self.page(value), notice: value[music: "notice"].stringValue.flatMap { $0.isEmpty ? nil : $0 }, consumed: Self.count(value[music: "consumed"]))
    }
    public func playlistSummaries(platform: MusicPlatformID, ids: [String]) async throws -> [MusicPublicBrowseCollection] {
        try Self.collections(await call(platform.rawValue, "playlists", ["ids": .array(ids.map(RuntimeValue.string))])[music: "items"], platform: platform)
    }
    public func song(platform: MusicPlatformID, id: String) async throws -> MusicSong? {
        let detail = try MusicWireCodec.song(await call(platform.rawValue, "song", ["id": .string(id)]))
        return detail.sources.isEmpty ? nil : detail
    }
    public func songs(platform: MusicPlatformID, ids: [String]) async throws -> [MusicSong] {
        try MusicWireCodec.songs(await call(platform.rawValue, "songs", ["ids": .array(ids.map(RuntimeValue.string))]))
    }
    public func searchDiscovery(components: Set<MusicSearchDiscoveryFailure.Component>) async throws -> MusicSearchDiscoverySnapshot {
        let value = try await call("wy", "searchDiscovery", ["components": .array(components.map { .string($0.rawValue) })])
        return .init(hot: value[music: "hot"].musicArray.enumerated().map { index, row in
            .init(keyword: row[music: "keyword"].musicText, rank: Self.count(row[music: "rank"]) ?? index + 1, score: row[music: "score"].musicNumber)
        }, hotCanPlay: value[music: "hotCanPlay"].musicBool,
        charts: try Self.collections(value[music: "charts"], platform: .netease),
        failures: value[music: "failures"].musicArray.compactMap { row in
            guard let component = MusicSearchDiscoveryFailure.Component(rawValue: row[music: "stage"].musicText) else { return nil }
            return .init(component: component, error: MusicPlatformClient.error(RuntimeHTTPError.remote(row[music: "code"].musicText)))
        }, validUntil: MusicWireCodec.date(value[music: "expiresAt"]) ?? Date())
    }
    public func hotPlayback(keywords: [String]) async throws -> [MusicSong] {
        try MusicWireCodec.songs(await call("wy", "searchHotPlayback", ["keywords": .array(keywords.map(RuntimeValue.string))]))
    }
    public func lyrics(_ source: MusicSongSource) async throws -> MusicLyricsResult {
        let value = try await call(source.platform, "lyrics", ["musicInfo": try MusicWireCodec.toRuntimeValue(source.musicInfo)])
        guard let text = value[music: "text"].stringValue else { throw MusicServiceError.upstreamInvalid }
        return .init(sourceKey: source.sourceKey, text: text, translation: value[music: "translation"].musicText,
                     romanization: value[music: "romanization"].musicText)
    }
    public func chorus(platform: MusicAccountPlatform, nativeID: String) async throws -> MusicChorusPoint? {
        let point = try await call(platform.rawValue, "chorus", ["id": .string(nativeID)])[music: "point"]
        if point == .null { return nil }
        guard let start = point[music: "start"].musicNumber, let end = point[music: "end"].musicNumber else { throw MusicServiceError.upstreamInvalid }
        return .init(start: start, end: end)
    }
    public func officialOptions(platform: MusicAccountPlatform, nativeID: String, candidate: RuntimeValue? = nil) async throws -> [String] {
        try await client.request(platform: platform.rawValue, operation: "audio.options",
                                 parameters: ["id": .string(nativeID)], candidate: candidate)[music: "qualities"].musicRequiredArray().map { try $0.musicRequiredText() }
    }
    public func officialAudio(platform: MusicAccountPlatform, nativeID: String, quality: String, candidate: RuntimeValue? = nil) async throws -> MusicAudioDeliveryResult {
        let value = try await client.request(platform: platform.rawValue, operation: "audio",
                                             parameters: ["id": .string(nativeID), "quality": .string(quality)],
                                             candidate: candidate)
        guard let url = URL(string: try value[music: "url"].musicRequiredText()) else { throw MusicServiceError.upstreamInvalid }
        let measured = value[music: "actualQuality"].stringValue.flatMap { $0.isEmpty ? nil : $0 }
        return .init(url: url, expiresAt: MusicWireCodec.date(value[music: "expiresAt"]), fileCachePolicy: value[music: "full"] != .bool(false),
            delivery: measured.map { .init(quality: $0, evidence: .officialResponse, bitrate: value[music: "bitrate"].musicNumber,
                sampleRate: value[music: "sampleRate"].musicNumber, duration: value[music: "duration"].musicNumber) },
            duration: value[music: "duration"].musicNumber)
    }
    public func recommendations(platform: MusicAccountPlatform, kind: String, page: Int = 1) async throws -> MusicSongPage {
        try Self.page(await call(platform.rawValue, platform == .netease ? kind : "recommendations",
            ["kind": .string(kind), "page": .number(Double(page))]))
    }
    public func dailyStyle(platform: MusicAccountPlatform = .netease) async throws -> [MusicDailyStyleCategory] {
        try await call(platform.rawValue, "dailyStyle.get")[music: "categories"].musicArray.map { row in
            .init(id: row[music: "id"].musicText, name: row[music: "name"].musicText,
                tags: row[music: "tags"].musicArray.map { .init(id: $0[music: "id"].musicText, name: $0[music: "name"].musicText) })
        }
    }
    public func saveDailyStyle(_ selection: MusicDailyStyleSelection, authorization: MusicQueueAuthorization) async throws -> MusicDailyStyleSave {
        try authorization.check()
        let value = try await client.request(platform: "wy", operation: "dailyStyle.save", parameters: ["categoryId": .string(selection.category),
            "tagIds": .array(selection.tags.map { .string($0.id) })], authorize: { try authorization.check() })
        if ["notSent", "rejected"].contains(value[music: "status"].musicText) {
            throw MusicPlatformClient.error(RuntimeHTTPError.remote(value[music: "errorCode"].musicText))
        }
        let page = try Self.page(value[music: "readback"])
        return .init(page: page, saveConfirmed: value[music: "status"] == .string("confirmed"),
                     selectionChanged: value[music: "selectionMatches"] == .bool(false))
    }
    public static func actionRequest(_ action: MusicHomeAction, preview: Bool = false, unplaySongIDs: [String] = []) -> (String, RuntimeObject) {
        switch action {
        case .fm(let mode, let submode, _): return ("fm", ["mode": .string(mode.rawValue), "submode": .string(submode),
            "preview": .bool(preview), "unplaySongIds": .array(unplaySongIDs.map(RuntimeValue.string))])
        case .ruleFM(let rule, let tab, _): return ("fm", ["ruleId": .string(rule), "tabTagId": .string(tab),
            "preview": .bool(preview), "unplaySongIds": .array(unplaySongIDs.map(RuntimeValue.string))])
        case .daily(let branch): return ("daily", ["branch": .string(branch.rawValue)])
        case .heartbeat: return ("heartbeat", ["entry": .string("favorites")])
        case .heartbeatSong(let id): return ("heartbeat", ["songId": .string(id), "entry": .string("favorites")])
        case .similar(let ids, _): return ("similar", ["sourceType": .string("song"), "sourceIds": .array(ids.map(RuntimeValue.string))])
        case .similarArtist(let ids, _): return ("similar", ["sourceType": .string("artist"), "sourceIds": .array(ids.map(RuntimeValue.string))])
        case .songCollection(let ids): return ("songs", ["ids": .array(ids.map(RuntimeValue.string))])
        }
    }
    public func fm(_ action: MusicHomeAction, preview: Bool = false, unplaySongIDs: [String] = []) async throws -> MusicSongPage {
        let (operation, params) = Self.actionRequest(action, preview: preview, unplaySongIDs: unplaySongIDs)
        return try Self.page(await call("wy", operation, params))
    }
    public func similarMode(_ request: MusicSimilarModeRequest) async throws -> MusicSongPage {
        let operation: String, params: RuntimeObject
        switch request {
        case .heartbeat(let last, let fromHome, let context):
            operation = "heartbeat"; params = ["songId": last.map(RuntimeValue.string) ?? .null,
                "entry": .string(fromHome ? "favorites" : "song"), "continuation": context.map {
                    .object(["playlistId": .string($0.playlistID), "startMusicId": .string($0.seedID), "count": .number(Double($0.count))])
                } ?? .null]
        case .songRoaming(let ids): operation = "similar"; params = ["sourceType": .string("song"), "sourceIds": .array(ids.map(RuntimeValue.string))]
        case .artistRoaming(let ids): operation = "similar"; params = ["sourceType": .string("artist"), "sourceIds": .array(ids.map(RuntimeValue.string))]
        case .songRecommendations(let seed, let offset): operation = "queueRecommendations"; params = ["seedSongId": .string(seed), "offset": .number(Double(offset))]
        }
        let value = try await call("wy", operation, params)
        var result = try Self.page(value)
        if case .heartbeat = request, value[music: "continuation"] != .null {
            let context = value[music: "continuation"]
            result.heartbeatContext = .init(playlistID: context[music: "playlistId"].musicText,
                seedID: context[music: "startMusicId"].musicText, count: Self.count(context[music: "count"]) ?? 0)
        }
        return result
    }
    public func accountCollections(platform: MusicAccountPlatform, page: Int = 1, continuation cursor: MusicBrowseCursor? = nil) async throws -> MusicCollectionPage {
        let continuation = try cursor?.runtimeValue() ?? .null
        let value = try await call(platform.rawValue, "personalPlaylists", ["page": .number(Double(page)), "kind": .string("all"), "continuation": continuation])
        var targets: [String: RuntimeObject] = [:]
        let rows = try value[music: "items"].musicArray.map { row -> MusicPublicBrowseCollection in
            let id = row[music: "id"].musicText, action = row[music: "action"]
            var target: RuntimeObject = ["id": action[music: "id"] == .null ? .string(id) : action[music: "id"]]
            if row[music: "owned"].musicBool, row[music: "locator"] != .null { target["personal"] = row[music: "locator"] }
            if !id.isEmpty, action[music: "type"] != .string("unsupported") { targets[id] = target }
            return try Self.collection(row, platform: .init(accountPlatform: platform))
        }
        return .init(items: rows, total: Self.count(value[music: "total"]) ?? rows.count,
            nextPage: value[music: "more"].musicBool ? Self.count(value[music: "continuation"][music: "page"]) : nil,
            continuation: try MusicBrowseCursor(value[music: "continuation"]), targets: targets)
    }
    public static func collection(_ value: RuntimeValue, platform: MusicPlatformID,
                           kind: MusicPublicBrowseCollection.Kind = .playlist) throws -> MusicPublicBrowseCollection {
        let source = MusicPlatformID(rawValue: value[music: "source"].musicText) ?? platform
        let rawCount = value[music: "count"] == .null ? value[music: "total"] : value[music: "count"]
        return .init(platform: source, nativeID: value[music: "id"].musicText, kind: kind,
            title: value[music: "name"].musicText, creator: value[music: "creator"].musicText,
            artwork: MusicArtworkURL.normalized(value[music: "cover"].musicText),
            count: count(rawCount), playCount: count(value[music: "playCount"]))
    }
    public static func collections(_ value: RuntimeValue, platform: MusicPlatformID) throws -> [MusicPublicBrowseCollection] {
        try value.musicArray.map { try collection($0, platform: platform) }
    }
    public static func channel(_ value: RuntimeValue, platform: MusicPlatformID) throws -> MusicPublicBrowseChannel {
        .init(id: value[music: "id"].musicText, title: value[music: "name"].musicText,
            kind: MusicPublicBrowseChannel.Kind(rawValue: value[music: "channelKind"].musicText) ?? .unsupported,
            pageCode: value[music: "pageCode"].musicText, platform: platform)
    }
    public static func action(_ value: RuntimeValue) throws -> MusicHomeAction? {
        switch value[music: "type"].musicText {
        case "fm":
            if value[music: "provider"].musicText == "rule" {
                return .ruleFM(ruleID: value[music: "ruleId"].musicText, tabTagID: value[music: "tabTagId"].musicText,
                               sourceName: value[music: "sourceName"].musicText)
            }
            let modes = ["default": "DEFAULT", "familiar": "FAMILIAR", "explore": "EXPLORE",
                         "puzzle": "PUZZLE_MODE_RCMD", "scene": "SCENE_RCMD"]
            let raw = value[music: "mode"].musicText
            guard let mode = MusicHomeAction.FMMode(rawValue: modes[raw] ?? raw) else { return nil }
            return .fm(mode: mode, submode: value[music: "submode"].musicText, entry: nil)
        case "daily":
            guard let branch = MusicHomeAction.DailyBranch(rawValue: value[music: "branch"].musicText) else { return nil }
            return .daily(branch: branch)
        case "heartbeat":
            let id = value[music: "songId"].musicText
            return id.isEmpty ? .heartbeat : .heartbeatSong(songID: id)
        case "similar":
            let ids = value[music: "sourceIds"].musicArray.map(\.musicText)
            let name = value[music: "sourceName"].musicText
            switch value[music: "sourceType"].musicText {
            case "song": return .similar(sourceIDs: ids, sourceName: name)
            case "artist": return .similarArtist(sourceIDs: ids, sourceName: name)
            default: return nil
            }
        case "song-collection": return .songCollection(ids: value[music: "ids"].musicArray.map(\.musicText))
        default: return nil
        }
    }
    public static func item(_ value: RuntimeValue, platform: MusicPlatformID, key: String) throws -> MusicPublicBrowseItem {
        let kind = MusicPublicBrowseItem.Kind(rawValue: value[music: "kind"].musicText) ?? .unsupported
        let descriptor = value[music: "action"]
        var content: MusicPublicBrowseContent
        switch kind {
        case .song:
            content = value[music: "song"] == .null || descriptor[music: "type"].musicText != "song" ?
                .unavailable : .track(try MusicWireCodec.song(value[music: "song"]))
        case .playlist, .album:
            content = descriptor[music: "type"].musicText != kind.rawValue || descriptor[music: "id"].musicText.isEmpty ? .unavailable : .collection(.init(
                platform: platform, nativeID: descriptor[music: "id"].musicText,
                kind: kind == .album ? .album : .playlist, title: value[music: "title"].musicText,
                creator: value[music: "creator"].musicText,
                artwork: MusicArtworkURL.normalized(value[music: "cover"].musicText),
                count: count(value[music: "count"]),
                playCount: count(value[music: "playCount"])))
        case .channel:
            content = descriptor[music: "type"].musicText != "channel" || descriptor[music: "channel"] == .null ? .unavailable :
                .channel(try channel(descriptor[music: "channel"], platform: platform))
        case .chart:
            content = descriptor[music: "type"].musicText == "chart" && !descriptor[music: "id"].musicText.isEmpty ?
                .channel(.init(id: descriptor[music: "id"].musicText, title: value[music: "title"].musicText,
                    kind: .chart, platform: platform)) : .unavailable
        case .daily, .fm, .similar, .heartbeat, .songCollection:
            content = descriptor[music: "type"].musicText == kind.rawValue ?
                try action(descriptor).map(MusicPublicBrowseContent.action) ?? .unavailable : .unavailable
        case .artist, .unsupported: content = .unavailable
        }
        if value[music: "available"] == .bool(false) { content = .unavailable }
        let reference = value[music: "coverRef"]
        // A rejected/nonempty URL remains an image-resource failure, not a missing-field demand.
        let coverRef: MusicPublicBrowseItem.CoverReference? =
            value[music: "cover"].musicText.isEmpty && reference[music: "kind"].musicText == "playlist" &&
            !reference[music: "id"].musicText.isEmpty ? .init(platform: platform, id: reference[music: "id"].musicText) : nil
        let previewRows = value[music: "preview"].musicArray
        let previews = previewRows.map { row in
            MusicPublicBrowseRanking.Entry(id: row[music: "song"][music: "sources"].musicArray.first?[music: "musicInfo"][music: "songmid"].musicText
                ?? row[music: "id"].musicText, title: row[music: "title"].musicText,
                artist: row[music: "artist"].musicText, artwork: MusicArtworkURL.normalized(row[music: "cover"].musicText),
                rank: row[music: "rank"].musicNumber.flatMap(Int.init(exactly:)),
                lastRank: row[music: "lastRank"].musicNumber.flatMap(Int.init(exactly:)))
        }
        let ranking = previews.isEmpty && value[music: "updateFrequency"].musicText.isEmpty ? nil : MusicPublicBrowseRanking(
            preview: previews, songArtwork: MusicArtworkURL.normalized(value[music: "songCover"].musicText),
            updateFrequency: value[music: "updateFrequency"].musicText)
        return .init(id: value[music: "key"].musicText.isEmpty ? key : value[music: "key"].musicText,
            title: value[music: "title"].musicText,
            subtitle: value[music: "subtitle"].musicText,
            artwork: MusicArtworkURL.normalized(value[music: "cover"].musicText),
            content: content, ranking: ranking, previewSongs: try previewRows.compactMap {
                $0[music: "song"] == .null ? nil : $0[music: "song"]
            }.map { try MusicWireCodec.song($0) },
            coverLabel: value[music: "coverLabel"].musicText, requiresAccount: value[music: "requiresAccount"].musicBool,
            kind: kind, label: value[music: "label"].musicText,
            presentation: value[music: "presentation"].musicText, coverRef: coverRef,
            contextText: value[music: "contextText"].musicText, playCount: count(value[music: "playCount"]))
    }
    private static func visibleItems(_ value: RuntimeValue, platform: MusicPlatformID,
                                     key: String) throws -> [MusicPublicBrowseItem] {
        try value.musicArray.enumerated().filter { $0.element[music: "display"] != .bool(false) }.map {
            try item($0.element, platform: platform, key: key + "\($0.offset)")
        }
    }
    public static func filters(_ value: RuntimeValue) -> [MusicPublicBrowseFilter] {
        var seen = Set<String>()
        var result: [MusicPublicBrowseFilter] = []
        for row in value.musicArray {
            let id = row[music: "id"].musicText
            let title = row[music: "name"].musicText
            let group = row[music: "group"].musicText
            guard !title.isEmpty else { continue }
            guard seen.insert("\(group)\0\(id)").inserted else { continue }
            result.append(.init(id: id, title: title, group: group, selected: row[music: "selected"].musicBool))
        }
        return result
    }
    public static func layout(_ value: RuntimeValue) -> MusicPublicBrowseSection.Layout {
        MusicPublicBrowseSection.Layout(rawValue: value[music: "layout"].musicText) ?? .list
    }
    private static func section(_ value: RuntimeValue, id: String, platform: MusicPlatformID) throws -> MusicPublicBrowseSection {
        let tabs = try value[music: "tabs"].musicArray.enumerated().map { index, tab in
            let tabID = tab[music: "id"].musicText
            return MusicPublicBrowseSectionTab(id: tabID, title: tab[music: "name"].musicText,
                items: try visibleItems(tab[music: "items"], platform: platform, key: id + ":tab:\(index):"))
        }
        let link = value[music: "action"], errorCode = value[music: "errorCode"].musicText
        return .init(id: id, title: value[music: "title"].musicText,
            items: try visibleItems(value[music: "items"], platform: platform, key: id + ":item:"), layout: layout(value),
            avatars: value[music: "avatars"].musicArray.compactMap { MusicArtworkURL.normalized($0.musicText) },
            channel: link[music: "type"].musicText == "channel" ? try channel(link[music: "channel"], platform: platform) : nil,
            filters: filters(value[music: "tags"]), selectedFilter: value[music: "selectedTag"].musicText,
            error: errorCode.isEmpty ? nil : MusicPlatformClient.error(RuntimeHTTPError.remote(errorCode)),
            tabs: tabs, selectedTab: value[music: "selectedTab"].musicText)
    }
    public static func discovery(_ value: RuntimeValue, platform: MusicPlatformID) throws -> MusicPublicBrowsePage {
        let sections = try value[music: "sections"].musicArray.enumerated().map { index, row in
            let id = row[music: "id"].musicText.isEmpty ? "section:\(index)" : row[music: "id"].musicText
            return try section(row, id: id, platform: platform)
        }
        return .init(sections: sections,
            continuation: try MusicBrowseCursor(value[music: "continuation"]),
            filters: filters(value[music: "tags"]), selectedFilter: value[music: "selectedTag"].musicText,
            notice: value[music: "notice"].musicText.isEmpty ? nil : value[music: "notice"].musicText,
            consumed: count(value[music: "consumed"]))
    }
    public static func directory(_ value: RuntimeValue, platform: MusicPlatformID) throws -> MusicPublicBrowsePage {
        let items = try value[music: "items"].musicArray.enumerated().map { index, row in
            let descriptor = try channel(row, platform: platform)
            return MusicPublicBrowseItem(id: "channel:\(index)", title: row[music: "name"].musicText,
                artwork: MusicArtworkURL.normalized(row[music: "cover"].musicText),
                content: descriptor.id.isEmpty || descriptor.kind == .unsupported || row[music: "available"] == .bool(false) ?
                    .unavailable : .channel(descriptor), kind: .channel)
        }
        return .init(sections: [.init(id: "channels", title: "", items: items, layout: .channelGrid)])
    }
}
