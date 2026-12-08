import Foundation
import MeowRuntime

public struct MusicBrowseCursor: Hashable, Sendable {
    private let data: Data

    package init?(_ value: RuntimeValue?) throws {
        guard let value, value != .null else { return nil }
        data = try RuntimeJSON.encode(value)
    }

    package func runtimeValue() throws -> RuntimeValue {
        try RuntimeJSON.decode(data)
    }
}

public struct MusicPublicBrowseCollection: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Codable { case playlist, album }
    public let platform: MusicPlatformID
    public let nativeID: String
    public let kind: Kind
    public let title: String
    public let creator: String
    public let artwork: URL?
    public let count: Int?
    public let playCount: Int?
    public var id: String { "\(platform.rawValue):\(kind.rawValue):\(nativeID)" }
    public init(platform: MusicPlatformID, nativeID: String, kind: Kind = .playlist,
                title: String, creator: String = "", artwork: URL? = nil, count: Int? = nil, playCount: Int? = nil) {
        self.platform = platform; self.nativeID = nativeID; self.kind = kind
        self.title = title; self.creator = creator; self.artwork = artwork; self.count = count
        self.playCount = playCount
    }
}

public struct MusicPublicBrowseChannel: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case featured, playlists, rankings, artists, chart, cube, vip, unsupported
        case newSongs = "new-songs"
        case artistActivity = "artist-activity"
    }
    public let id: String
    public let title: String
    public let kind: Kind
    public let pageCode: String
    public let platform: MusicPlatformID
    public var identity: String { "\(platform.rawValue):\(id)" }
    public init(id: String, title: String, kind: Kind, pageCode: String = "",
                platform: MusicPlatformID = .netease) {
        self.id = id; self.title = title; self.kind = kind; self.pageCode = pageCode; self.platform = platform
    }
}

public enum MusicPublicBrowseDestination: Sendable, Hashable {
    case home, featured, channels
    case channel(MusicPublicBrowseChannel, tag: String)
    case daily(MusicAccountPlatform)
}

public struct MusicPublicBrowseFilter: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let title: String
    public let group: String
    public let selected: Bool
    public init(id: String, title: String, group: String = "", selected: Bool = false) {
        self.id = id; self.title = title; self.group = group; self.selected = selected
    }
}

public enum MusicPublicBrowseContent: Sendable, Equatable {
    case collection(MusicPublicBrowseCollection)
    case track(MusicSong)
    case channel(MusicPublicBrowseChannel)
    case daily(MusicAccountPlatform)
    case action(MusicHomeAction)
    case unavailable
}

public struct MusicPublicBrowseRanking: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public let id: String
        public let title: String
        public let artist: String
        public let artwork: URL?
        public let rank: Int?
        public let lastRank: Int?
        public init(id: String, title: String, artist: String = "", artwork: URL? = nil,
                    rank: Int? = nil, lastRank: Int? = nil) {
            self.id = id; self.title = title; self.artist = artist; self.artwork = artwork
            self.rank = rank; self.lastRank = lastRank
        }
    }
    public let preview: [Entry]
    public let songArtwork: URL?
    public let updateFrequency: String
    public init(preview: [Entry] = [], songArtwork: URL? = nil, updateFrequency: String = "") {
        self.preview = Array(preview.prefix(3)); self.songArtwork = songArtwork; self.updateFrequency = updateFrequency
    }
}

public struct MusicPublicBrowseItem: Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case song, playlist, album, artist, channel, chart, daily, fm, similar, heartbeat, unsupported
        case songCollection = "song-collection"
    }
    public struct CoverReference: Codable, Sendable, Hashable {
        public let platform: MusicPlatformID
        public let kind: MusicPublicBrowseCollection.Kind
        public let id: String
        public init(platform: MusicPlatformID, kind: MusicPublicBrowseCollection.Kind = .playlist, id: String) {
            self.platform = platform; self.kind = kind; self.id = id
        }
    }
    public let id: String
    public let title: String
    public let subtitle: String
    public let artwork: URL?
    public let content: MusicPublicBrowseContent
    public let ranking: MusicPublicBrowseRanking?
    public let previewSongs: [MusicSong]
    public let coverLabel: String
    public let requiresAccount: Bool
    public let kind: Kind?
    public let label: String
    public let contextText: String
    public let playCount: Int?
    public let presentation: String
    public let coverRef: CoverReference?
    public init(id: String, title: String, subtitle: String = "", artwork: URL? = nil, content: MusicPublicBrowseContent,
                ranking: MusicPublicBrowseRanking? = nil, previewSongs: [MusicSong] = [],
                coverLabel: String = "", requiresAccount: Bool = false,
                kind: Kind? = nil, label: String = "", presentation: String = "", coverRef: CoverReference? = nil,
                contextText: String = "", playCount: Int? = nil) {
        self.id = id; self.title = title; self.subtitle = subtitle; self.artwork = artwork; self.content = content
        self.ranking = ranking; self.previewSongs = Array(previewSongs.prefix(3))
        self.coverLabel = coverLabel; self.requiresAccount = requiresAccount
        self.contextText = contextText; self.playCount = playCount
        self.kind = kind; self.label = label; self.presentation = presentation; self.coverRef = coverRef
    }
}

public struct MusicPublicBrowseSectionTab: Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let items: [MusicPublicBrowseItem]
    public init(id: String, title: String, items: [MusicPublicBrowseItem]) {
        self.id = id; self.title = title; self.items = items
    }
}

public struct MusicPublicBrowseSection: Sendable, Identifiable, Equatable {
    public enum Layout: String, Codable, Sendable, Equatable {
        case list = "song-list", featureRail = "feature-rail", playlistRail = "playlist-rail"
        case songColumns = "song-columns", grid = "playlist-grid", banner
        case artistGrid = "artist-grid", channelGrid = "channel-grid", artistUpdates = "artist-updates"
        case rankingStack = "ranking", rankedSongs = "ranked-songs", rankingSmall = "ranking-small"
        case vipSongs = "vip-songs", vipRankedSongs = "vip-ranked-songs", albumRanking = "album-ranking"
    }
    public let id: String
    public let title: String
    public let items: [MusicPublicBrowseItem]
    public let layout: Layout
    public let avatars: [URL]
    public let channel: MusicPublicBrowseChannel?
    public let filters: [MusicPublicBrowseFilter]
    public let selectedFilter: String
    public let error: MusicServiceError?
    public let tabs: [MusicPublicBrowseSectionTab]
    public let selectedTab: String
    public init(id: String, title: String, items: [MusicPublicBrowseItem], layout: Layout = .list,
                avatars: [URL] = [], channel: MusicPublicBrowseChannel? = nil,
                filters: [MusicPublicBrowseFilter] = [], selectedFilter: String = "", error: MusicServiceError? = nil,
                tabs: [MusicPublicBrowseSectionTab] = [], selectedTab: String = "") {
        self.id = id; self.title = title; self.items = items
        self.layout = layout; self.avatars = avatars; self.channel = channel
        self.filters = filters; self.selectedFilter = selectedFilter; self.error = error
        self.tabs = tabs; self.selectedTab = selectedTab
    }
}

public struct MusicPublicBrowsePage: Sendable, Equatable {
    public let sections: [MusicPublicBrowseSection]
    public let continuation: MusicBrowseCursor?
    public let filters: [MusicPublicBrowseFilter]
    public let selectedFilter: String
    public let notice: String?
    public let consumed: Int?
    public init(sections: [MusicPublicBrowseSection], continuation: MusicBrowseCursor? = nil,
                filters: [MusicPublicBrowseFilter] = [], selectedFilter: String = "", notice: String? = nil,
                consumed: Int? = nil) {
        self.sections = sections; self.continuation = continuation; self.filters = filters; self.selectedFilter = selectedFilter
        self.notice = notice; self.consumed = consumed
    }
}

public enum MusicHomeAction: Codable, Hashable, Sendable {
    public enum FMMode: String, Codable, Hashable, Sendable {
        case `default` = "DEFAULT", familiar = "FAMILIAR", explore = "EXPLORE"
        case puzzle = "PUZZLE_MODE_RCMD", scene = "SCENE_RCMD"
    }
    public enum FMEntry: String, Codable, Hashable, Sendable { case channel }
    public enum DailyBranch: String, Codable, Hashable, Sendable { case `default`, style }

    case fm(mode: FMMode, submode: String, entry: FMEntry?)
    case ruleFM(ruleID: String, tabTagID: String, sourceName: String)
    case similar(sourceIDs: [String], sourceName: String)
    case similarArtist(sourceIDs: [String], sourceName: String)
    case daily(branch: DailyBranch)
    case heartbeat
    case heartbeatSong(songID: String)
    case songCollection(ids: [String])

    public var isSimilar: Bool {
        switch self { case .similar, .similarArtist: return true; default: return false }
    }
    public var isHeartbeat: Bool {
        switch self { case .heartbeat, .heartbeatSong: return true; default: return false }
    }
    public var isPersonalFM: Bool {
        switch self { case .fm, .ruleFM: return true; default: return false }
    }
    public var fmConfiguration: MusicHomeAction? {
        switch self {
        case .fm(let mode, let submode, _): return .fm(mode: mode, submode: submode, entry: nil)
        case .ruleFM(let rule, let tab, _): return .ruleFM(ruleID: rule, tabTagID: tab, sourceName: "")
        default: return nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, provider, mode, submode, entry, ruleId, tabTagId, sourceName
        case sourceType, sourceIds, branch, ids, songId
    }
    public init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        switch try data.decode(String.self, forKey: .type) {
        case "fm":
            let provider = try data.decodeIfPresent(String.self, forKey: .provider) ?? ""
            if provider == "rule" {
                self = .ruleFM(ruleID: try data.decode(String.self, forKey: .ruleId),
                               tabTagID: try data.decode(String.self, forKey: .tabTagId),
                               sourceName: try data.decodeIfPresent(String.self, forKey: .sourceName) ?? "")
            } else {
                guard provider.isEmpty else {
                    throw DecodingError.dataCorruptedError(forKey: .provider, in: data, debugDescription: "Unknown FM provider")
                }
                self = .fm(mode: try data.decode(FMMode.self, forKey: .mode),
                           submode: try data.decode(String.self, forKey: .submode),
                           entry: try data.decodeIfPresent(FMEntry.self, forKey: .entry))
            }
        case "similar":
            let type = try data.decode(String.self, forKey: .sourceType)
            let ids = try data.decode([String].self, forKey: .sourceIds)
            let name = try data.decodeIfPresent(String.self, forKey: .sourceName) ?? ""
            switch type {
            case "song": self = .similar(sourceIDs: ids, sourceName: name)
            case "artist": self = .similarArtist(sourceIDs: ids, sourceName: name)
            default: throw MusicServiceError.invalidRequest
            }
        case "daily": self = .daily(branch: try data.decode(DailyBranch.self, forKey: .branch))
        case "heartbeat":
            if let id = try data.decodeIfPresent(String.self, forKey: .songId) { self = .heartbeatSong(songID: id) }
            else { self = .heartbeat }
        case "song-collection":
            self = .songCollection(ids: try data.decode([String].self, forKey: .ids))
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: data, debugDescription: "Unknown home action")
        }
    }
    public func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .fm(let mode, let submode, let entry):
            try data.encode("fm", forKey: .type)
            try data.encode(mode, forKey: .mode)
            try data.encode(submode, forKey: .submode)
            try data.encodeIfPresent(entry, forKey: .entry)
        case .ruleFM(let ruleID, let tabTagID, let sourceName):
            try data.encode("fm", forKey: .type)
            try data.encode("rule", forKey: .provider)
            try data.encode(ruleID, forKey: .ruleId)
            try data.encode(tabTagID, forKey: .tabTagId)
            try data.encode(sourceName, forKey: .sourceName)
        case .similar(let sourceIDs, let sourceName):
            try data.encode("similar", forKey: .type)
            try data.encode("song", forKey: .sourceType)
            try data.encode(sourceIDs, forKey: .sourceIds)
            if !sourceName.isEmpty { try data.encode(sourceName, forKey: .sourceName) }
        case .similarArtist(let sourceIDs, let sourceName):
            try data.encode("similar", forKey: .type)
            try data.encode("artist", forKey: .sourceType)
            try data.encode(sourceIDs, forKey: .sourceIds)
            if !sourceName.isEmpty { try data.encode(sourceName, forKey: .sourceName) }
        case .heartbeatSong(let id):
            try data.encode("heartbeat", forKey: .type)
            try data.encode(id, forKey: .songId)
        case .daily(let branch):
            try data.encode("daily", forKey: .type)
            try data.encode(branch, forKey: .branch)
        case .heartbeat: try data.encode("heartbeat", forKey: .type)
        case .songCollection(let ids):
            try data.encode("song-collection", forKey: .type)
            try data.encode(ids, forKey: .ids)
        }
    }
}

public struct MusicHomeSourceSelection: Sendable, Equatable {
    public let selected: MusicPlatformID
    public let revision: Int
    public let available: [MusicPlatformID]
    public init(selected: MusicPlatformID, revision: Int, available: [MusicPlatformID]) {
        self.selected = selected; self.revision = revision; self.available = available
    }
}

public struct MusicDailyStyleTag: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}

public struct MusicDailyStyleCategory: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let tags: [MusicDailyStyleTag]
    public init(id: String, name: String, tags: [MusicDailyStyleTag]) {
        self.id = id; self.name = name; self.tags = tags
    }
}

public struct MusicDailyStyleSelection: Sendable, Equatable {
    public let category: String
    public let tags: [MusicDailyStyleTag]
    public init(category: String, tags: [MusicDailyStyleTag]) { self.category = category; self.tags = tags }
    public func validate(in categories: [MusicDailyStyleCategory]) throws {
        guard let value = categories.first(where: { $0.id == category }), !tags.isEmpty,
              Set(tags.map(\.id)).count == tags.count,
              tags.allSatisfy({ tag in value.tags.contains { $0.id == tag.id } }) else {
            throw MusicServiceError.invalidRequest
        }
    }
}

public struct MusicDailyStyleSave: Sendable {
    public let page: MusicSongPage
    public let saveConfirmed: Bool
    public let selectionChanged: Bool
    public init(page: MusicSongPage, saveConfirmed: Bool, selectionChanged: Bool) {
        self.page = page; self.saveConfirmed = saveConfirmed; self.selectionChanged = selectionChanged
    }
}

public struct MusicSearchHotKeyword: Sendable, Equatable, Identifiable {
    public let keyword: String
    public let rank: Int
    public let score: Double?
    public var id: String { Data(keyword.utf8).base64EncodedString() }
    public init(keyword: String, rank: Int, score: Double? = nil) {
        self.keyword = keyword; self.rank = rank; self.score = score
    }
}

public struct MusicSearchDiscoveryFailure: Sendable, Identifiable {
    public enum Component: String, Sendable, Hashable, CaseIterable { case hot, charts }
    public let component: Component
    public let error: MusicServiceError
    public var id: String { component.rawValue }
    public init(component: Component, error: MusicServiceError) { self.component = component; self.error = error }
}

public struct MusicSearchDiscoverySnapshot: Sendable {
    public let hot: [MusicSearchHotKeyword]
    public let hotCanPlay: Bool
    public let charts: [MusicPublicBrowseCollection]
    public let failures: [MusicSearchDiscoveryFailure]
    public let validUntil: Date
    public init(hot: [MusicSearchHotKeyword], hotCanPlay: Bool = false,
                charts: [MusicPublicBrowseCollection],
                failures: [MusicSearchDiscoveryFailure] = [], validUntil: Date) {
        self.hot = hot; self.hotCanPlay = hotCanPlay; self.charts = charts
        self.failures = failures; self.validUntil = validUntil
    }
}

public struct MusicSearchObservation: Codable, Equatable, Sendable {
    public enum Scope: String, Codable, Sendable { case page, recording }
    public enum Outcome: String, Codable, Sendable { case found, notFound, incomplete, failed }
    public let requestID: UUID
    public let startedAt: Double
    public let order: UInt64
    public let checkedAt: Double
    public let platform: String
    public let query: String
    public let context: String
    public let page: Int
    public let limit: Int
    public let scope: Scope
    public let outcome: Outcome
    public let failureCode: String?

    public init(requestID: UUID = UUID(), startedAt: Double, order: UInt64 = 0,
                checkedAt: Double, platform: String, query: String, context: String = "public",
                page: Int = 1, limit: Int = 30, scope: Scope = .page,
                outcome: Outcome, failure: MusicServiceError? = nil) {
        self.requestID = requestID; self.startedAt = startedAt; self.order = order
        self.checkedAt = checkedAt; self.platform = platform; self.query = query
        self.context = context; self.page = page; self.limit = limit; self.scope = scope
        self.outcome = outcome; failureCode = failure?.rawValue
    }

    public func result(_ outcome: Outcome, scope: Scope? = nil,
                       checkedAt: Double? = nil, failure: MusicServiceError? = nil) -> Self {
        .init(requestID: requestID, startedAt: startedAt, order: order, checkedAt: checkedAt ?? self.checkedAt,
              platform: platform, query: query, context: context, page: page, limit: limit,
              scope: scope ?? self.scope, outcome: outcome, failure: failure)
    }

    public func isNewer(than other: Self) -> Bool {
        startedAt > other.startedAt || startedAt == other.startedAt && order > other.order
    }

    public func sameQuery(as other: Self) -> Bool {
        platform == other.platform && context == other.context &&
            MusicRecordingIdentity.normalize(query) == MusicRecordingIdentity.normalize(other.query) &&
            page == other.page && limit == other.limit && scope == other.scope
    }

    public func sameEvidence(as other: Self) -> Bool {
        func kind(_ outcome: Outcome) -> Int {
            switch outcome {
            case .found, .notFound: return 0
            case .incomplete: return 1
            case .failed: return 2
            }
        }
        return sameQuery(as: other) && kind(outcome) == kind(other.outcome)
    }
}

public enum MusicPublicBrowseRequest: Sendable, Hashable {
    case detail(MusicPublicBrowseCollection)
    case discovery(MusicPublicBrowseDestination)
    case homeAction(MusicHomeAction, title: String)
    case accountRecommendation(MusicAccountPlatform, kind: String, title: String)

    public var dailyPlatform: MusicAccountPlatform? {
        switch self {
        case .discovery(.daily(let platform)): return platform
        case .homeAction(.daily, _): return .netease
        case .accountRecommendation(let platform, let kind, _) where kind == "daily": return platform
        default: return nil
        }
    }

    public var dailyBranch: MusicHomeAction.DailyBranch? {
        guard dailyPlatform != nil else { return nil }
        if case .homeAction(.daily(let branch), _) = self { return branch }
        return .default
    }
}


/// Ephemeral upstream evidence; queue occurrences acquire live proof only after a successful queue commit.
public struct MusicRecommendationMetadata: Sendable, Equatable {
    public let id: String
    public let algorithm: String
    public let source: String
    public let feedbackSource: String
    public let feedbackSourceID: String
    public init(id: String, algorithm: String, source: String, feedbackSource: String, feedbackSourceID: String) {
        self.id = id
        self.algorithm = algorithm
        self.source = source
        self.feedbackSource = feedbackSource
        self.feedbackSourceID = feedbackSourceID
    }
}

public struct MusicSongPage: Sendable {
    public var items: [MusicSong]
    public var total: Int
    public var nextPage: Int?
    public var continuation: MusicBrowseCursor?
    public var dailyStyle: MusicDailyStyleSelection?
    public var expiresAt: Date?
    public var heartbeatContext: MusicSimilarHeartbeatContext?
    public var hasMore: Bool?
    public var offset: Int?
    public var artwork: URL?
    public var observation: MusicSearchObservation?
    public var recommendations: [MusicRecommendationMetadata]
    public init(items: [MusicSong], total: Int = 0, nextPage: Int? = nil, continuation: MusicBrowseCursor? = nil,
                dailyStyle: MusicDailyStyleSelection? = nil, expiresAt: Date? = nil,
                heartbeatContext: MusicSimilarHeartbeatContext? = nil, hasMore: Bool? = nil, offset: Int? = nil, artwork: URL? = nil, observation: MusicSearchObservation? = nil, recommendations: [MusicRecommendationMetadata] = []) {
        self.items = items; self.total = total; self.nextPage = nextPage; self.continuation = continuation
        self.dailyStyle = dailyStyle; self.expiresAt = expiresAt; self.heartbeatContext = heartbeatContext
        self.hasMore = hasMore; self.offset = offset; self.artwork = artwork; self.observation = observation
        self.recommendations = recommendations
    }
}
public struct MusicCollectionPage: Sendable {
    public var items: [MusicPublicBrowseCollection]
    public var total: Int
    public var nextPage: Int?
    public var continuation: MusicBrowseCursor?
    public var targets: [String: RuntimeObject]
    public init(items: [MusicPublicBrowseCollection], total: Int = 0, nextPage: Int? = nil,
                continuation: MusicBrowseCursor? = nil, targets: [String: RuntimeObject] = [:]) {
        self.items = items; self.total = total; self.nextPage = nextPage
        self.continuation = continuation; self.targets = targets
    }
}
public struct MusicPublicBrowseDetail: Sendable {
    public let collection: MusicPublicBrowseCollection
    public let songs: MusicSongPage
    public let notice: String?
    public let consumed: Int
    public init(collection: MusicPublicBrowseCollection, songs: MusicSongPage, notice: String? = nil, consumed: Int? = nil) {
        self.collection = collection; self.songs = songs; self.notice = notice; self.consumed = consumed ?? songs.items.count
    }
}
