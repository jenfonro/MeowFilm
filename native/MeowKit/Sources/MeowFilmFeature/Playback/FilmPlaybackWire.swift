import Foundation
import MeowContracts
import MeowDebug
import MeowRuntime

public enum FilmPlaybackKind: String, Codable, Sendable { case movie, tv }

public enum FilmMetadataProvider: String, Codable, Sendable {
    case tmdb, douban
    public var title: String { self == .tmdb ? "TMDB" : "豆瓣" }
}

/// Provider identifiers preserve their wire prototype, including numeric zero.
public enum FilmPlaybackIdentifier: Hashable, Codable, Sendable {
    case string(String)
    case number(Int64)

    public init(_ value: RuntimeValue) throws {
        switch value {
        case .string(let text) where !text.isEmpty:
            self = .string(text)
        case .number(let number) where number.isFinite &&
            abs(number) <= 9_007_199_254_740_991 && number.rounded(.towardZero) == number:
            self = .number(Int64(number))
        default:
            throw FilmPlaybackError.invalidResponse
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        do { self = .string(try container.decode(String.self)) }
        catch DecodingError.typeMismatch { self = .number(try container.decode(Int64.self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let text): try container.encode(text)
        case .number(let num): try container.encode(num)
        }
    }

    public var value: RuntimeValue {
        switch self {
        case .string(let text): .string(text)
        case .number(let number): .number(Double(number))
        }
    }

    public var display: String {
        switch self {
        case .string(let text): text
        case .number(let number): String(number)
        }
    }
}

public struct FilmTmdbRef: Hashable, Codable, Sendable {
    public let kind: String
    public let id: Int
    public init(kind: String, id: Int) { self.kind = kind; self.id = id }
}

public struct FilmDoubanRef: Hashable, Codable, Sendable {
    public let kind: String
    public let id: String
    public init(kind: String, id: String) { self.kind = kind; self.id = id }
}

public struct FilmSiteEntryRef: Hashable, Codable, Sendable {
    public let sourceKey: String
    public let installationId: String?
    public let siteKey: String?
    public let detailId: FilmPlaybackIdentifier
    public let rawTitle: String
    public let remark: String
    public let poster: String

    public init(sourceKey: String, installationId: String? = nil, siteKey: String? = nil,
                detailId: FilmPlaybackIdentifier, rawTitle: String = "", remark: String = "", poster: String = "") {
        self.sourceKey = sourceKey
        self.installationId = installationId
        self.siteKey = siteKey
        self.detailId = detailId
        self.rawTitle = rawTitle
        self.remark = remark
        self.poster = poster
    }
}

/// Unified lightweight card entry shared across Home, Category, Search, Favorites, and History.
public struct FilmEntry: Hashable, Codable, Sendable {
    public let targetId: String
    public let keyword: String
    public let title: String
    public let subtitle: String
    public let poster: String
    public let posters: [String]
    public let backdrop: String
    public let score: String
    public let textBadge: String
    public let siteLabel: String
    public let kind: FilmItemKind?
    public let year: Int?
    public let season: Int?
    public let episode: Int?
    public let seasonHint: Int?
    public let tmdb: FilmTmdbRef?
    public let douban: FilmDoubanRef?
    public let siteEntry: FilmSiteEntryRef?

    public init(targetId: String, keyword: String, title: String, subtitle: String = "",
                poster: String = "", posters: [String] = [], backdrop: String = "", score: String = "",
                textBadge: String = "", siteLabel: String = "", kind: FilmItemKind? = nil,
                year: Int? = nil, season: Int? = nil, episode: Int? = nil, seasonHint: Int? = nil,
                tmdb: FilmTmdbRef? = nil, douban: FilmDoubanRef? = nil, siteEntry: FilmSiteEntryRef? = nil) {
        self.targetId = targetId
        self.keyword = keyword
        self.title = title
        self.subtitle = subtitle
        self.poster = poster
        self.posters = posters.isEmpty ? (poster.isEmpty ? [] : [poster]) : posters
        self.backdrop = backdrop
        self.score = score
        self.textBadge = textBadge
        self.siteLabel = siteLabel
        self.kind = kind
        self.year = year
        self.season = season
        self.episode = episode
        self.seasonHint = seasonHint
        self.tmdb = tmdb
        self.douban = douban
        self.siteEntry = siteEntry
    }

    public init(value: RuntimeValue) throws {
        let fields = try value.filmRequiredObject()
        let titleText = fields["title"]?.filmRuleDisplayText ?? ""
        let keywordText = fields["keyword"]?.filmRuleDisplayText ?? titleText
        let targetText = fields["targetId"]?.filmRuleDisplayText ?? ""
        guard !titleText.isEmpty, !targetText.isEmpty else { throw FilmPlaybackError.invalidResponse }

        let parsedKind = fields["kind"]?.filmText.flatMap(FilmItemKind.init(rawValue:))

        var parsedTmdb: FilmTmdbRef?
        if let tmdbObj = fields["tmdb"]?.filmObject,
           let tk = tmdbObj["kind"]?.filmText, (tk == "movie" || tk == "tv"),
           let tid = tmdbObj["id"]?.filmInteger, tid > 0 {
            parsedTmdb = FilmTmdbRef(kind: tk, id: tid)
        }

        var parsedDouban: FilmDoubanRef?
        if let doubanObj = fields["douban"]?.filmObject,
           let dk = doubanObj["kind"]?.filmText, (dk == "movie" || dk == "tv"),
           let did = doubanObj["id"]?.filmScalar, !did.isEmpty {
            parsedDouban = FilmDoubanRef(kind: dk, id: did)
        }

        var parsedSite: FilmSiteEntryRef?
        if let siteObj = fields["siteEntry"]?.filmObject,
           let sourceKey = siteObj["sourceKey"]?.filmText, !sourceKey.isEmpty,
           let detailRaw = siteObj["detailId"] {
            let detailId = try FilmPlaybackIdentifier(detailRaw)
            parsedSite = FilmSiteEntryRef(
                sourceKey: sourceKey,
                installationId: siteObj["installationId"]?.filmText.flatMap { $0.isEmpty ? nil : $0 },
                siteKey: siteObj["siteKey"]?.filmText.flatMap { $0.isEmpty ? nil : $0 },
                detailId: detailId,
                rawTitle: siteObj["rawTitle"]?.filmRuleDisplayText ?? "",
                remark: siteObj["remark"]?.filmRuleDisplayText ?? "",
                poster: siteObj["poster"]?.filmRuleDisplayText ?? ""
            )
        }

        self.init(
            targetId: targetText,
            keyword: keywordText.isEmpty ? titleText : keywordText,
            title: titleText,
            subtitle: fields["subtitle"]?.filmRuleDisplayText ?? "",
            poster: fields["poster"]?.filmRuleDisplayText ?? "",
            posters: fields["posters"]?.arrayValue?.compactMap(\.filmText) ?? [],
            backdrop: fields["backdrop"]?.filmRuleDisplayText ?? "",
            score: fields["score"]?.filmRuleDisplayText ?? "",
            textBadge: fields["textBadge"]?.filmRuleDisplayText ?? "",
            siteLabel: fields["siteLabel"]?.filmRuleDisplayText ?? "",
            kind: parsedKind,
            year: fields["year"]?.filmInteger,
            season: fields["season"]?.filmInteger,
            episode: fields["episode"]?.filmInteger,
            seasonHint: fields["seasonHint"]?.filmInteger,
            tmdb: parsedTmdb,
            douban: parsedDouban,
            siteEntry: parsedSite
        )
    }

    public var wireValue: RuntimeValue {
        var fields: RuntimeObject = [
            "targetId": .string(targetId),
            "keyword": .string(keyword),
            "title": .string(title),
            "subtitle": .string(subtitle),
            "poster": .string(poster),
            "posters": .array(posters.map(RuntimeValue.string)),
            "backdrop": .string(backdrop),
            "score": .string(score),
            "textBadge": .string(textBadge),
            "siteLabel": .string(siteLabel),
        ]
        if let kind { fields["kind"] = .string(kind.rawValue) }
        if let year { fields["year"] = .number(Double(year)) }
        if let season { fields["season"] = .number(Double(season)) }
        if let episode { fields["episode"] = .number(Double(episode)) }
        if let seasonHint { fields["seasonHint"] = .number(Double(seasonHint)) }
        if let tmdb {
            fields["tmdb"] = .object(["kind": .string(tmdb.kind), "id": .number(Double(tmdb.id))])
        }
        if let douban {
            fields["douban"] = .object(["kind": .string(douban.kind), "id": .string(douban.id)])
        }
        if let siteEntry {
            var siteObj: RuntimeObject = [
                "sourceKey": .string(siteEntry.sourceKey),
                "detailId": siteEntry.detailId.value,
                "rawTitle": .string(siteEntry.rawTitle),
                "remark": .string(siteEntry.remark),
                "poster": .string(siteEntry.poster),
            ]
            if let inst = siteEntry.installationId { siteObj["installationId"] = .string(inst) }
            if let sk = siteEntry.siteKey { siteObj["siteKey"] = .string(sk) }
            fields["siteEntry"] = .object(siteObj)
        }
        return .object(fields)
    }
}

public struct FilmPlaybackRequest: Sendable {
    public let entry: FilmEntry
    public let searchReference: RuntimeValue?
    public var restoreOnly: Bool
    public var hydrate: RuntimeValue?

    public init(entry: FilmEntry, searchReference: RuntimeValue? = nil, restoreOnly: Bool = false, hydrate: RuntimeValue? = nil) {
        self.entry = entry
        self.searchReference = searchReference
        self.restoreOnly = restoreOnly
        self.hydrate = hydrate
    }

    var value: RuntimeValue {
        var fields: RuntimeObject = [
            "entry": entry.wireValue,
        ]
        if let searchReference { fields["searchReference"] = searchReference }
        if restoreOnly { fields["restoreOnly"] = .bool(true) }
        if let hydrate { fields["hydrate"] = hydrate }
        return .object(fields)
    }
}

public enum FilmPanProvider: String, CaseIterable, Sendable {
    case yidong, tianyi, quark, uc, baidu
    public var shortTitle: String {
        switch self {
        case .yidong: "移动"
        case .tianyi: "天翼"
        case .quark: "夸克"
        case .uc: "UC"
        case .baidu: "百度"
        }
    }
    public var title: String {
        switch self {
        case .yidong: "移动云盘"
        case .tianyi: "天翼云盘"
        case .quark: "夸克网盘"
        case .uc: "UC 网盘"
        case .baidu: "百度网盘"
        }
    }
}

public enum FilmResourceQuality: String, CaseIterable, Sendable {
    case uhd8K = "8k", hdr = "4k_hdr", highFrameRate = "4k_fps", uhd = "4k", qhd = "2k", fullHD = "1080p", hd = "720p"
    public var title: String {
        switch self {
        case .uhd8K: "8K"
        case .hdr: "4K·HDR"
        case .highFrameRate: "4K·60帧"
        case .uhd: "4K"
        case .qhd: "2K"
        case .fullHD: "1080P"
        case .hd: "720P"
        }
    }

    public static func normalizedKey(from raw: String?) -> String {
        guard let raw else { return "" }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let direct = FilmResourceQuality(rawValue: text) { return direct.rawValue }
        switch text {
        case "8k", "4320p":
            return FilmResourceQuality.uhd8K.rawValue
        case "4k·hdr", "4k hdr", "4k-hdr", "4k_hdr", "4khdr":
            return FilmResourceQuality.hdr.rawValue
        case "4k·60帧", "4k 60帧", "4k-60帧", "4k_60帧", "4k60帧",
             "4k·fps", "4k fps", "4k-fps", "4k_fps", "4kfps",
             "4k·60fps", "4k 60fps", "4k-60fps", "4k_60fps", "4k60fps",
             "4k·60", "4k 60", "4k-60", "4k_60", "4k60":
            return FilmResourceQuality.highFrameRate.rawValue
        case "4k", "2160p", "uhd":
            return FilmResourceQuality.uhd.rawValue
        case "2k", "1440p", "qhd":
            return FilmResourceQuality.qhd.rawValue
        case "1080p", "1080i", "fhd":
            return FilmResourceQuality.fullHD.rawValue
        case "720p", "hd":
            return FilmResourceQuality.hd.rawValue
        default:
            return ""
        }
    }
}

public enum FilmPreferenceDimension: String, CaseIterable, Sendable {
    case quality, pan, keyword
    public var title: String {
        switch self {
        case .quality: "画质"
        case .pan: "网盘"
        case .keyword: "关键词"
        }
    }
}

public struct FilmPlaybackPreferences: Equatable, Sendable {
    public var ruleOrder: [FilmPreferenceDimension]
    public var panOrder: [FilmPanProvider]
    public var keywords: [String]
    public var siteCleanKeywords: [String]
    public var iosAutoPrepare: Bool
    public var historyFastStart: Bool
    public var metadataViewProvider: FilmMetadataProvider

    public static let defaults = Self(ruleOrder: [.quality, .pan, .keyword],
        panOrder: [.yidong, .tianyi, .quark, .uc, .baidu], keywords: [],
        siteCleanKeywords: ["直播", "体育", "听书", "舞曲", "哔哩"], iosAutoPrepare: true)

    public init(ruleOrder: [FilmPreferenceDimension], panOrder: [FilmPanProvider],
                keywords: [String], siteCleanKeywords: [String], iosAutoPrepare: Bool,
                historyFastStart: Bool = false, metadataViewProvider: FilmMetadataProvider = .tmdb) {
        self.ruleOrder = ruleOrder; self.panOrder = panOrder; self.keywords = keywords
        self.siteCleanKeywords = siteCleanKeywords; self.iosAutoPrepare = iosAutoPrepare
        self.historyFastStart = historyFastStart
        self.metadataViewProvider = metadataViewProvider
    }


}

public struct FilmSelectionOption: Equatable, Sendable {
    public let id: String
    public let label: String
    public let kind: String
    public let sourceKey: String?
    public let detailID: FilmPlaybackIdentifier?
    public let subtitle: String
    public let season: Int?
    public let provider: String?
    public let state: String?
    public let error: String?
    public let triggerLabel: String

    public var displayTitle: String {
        subtitle.isEmpty ? label : "\(label) · \(subtitle)"
    }

    init(id: String, label: String, kind: String, sourceKey: String? = nil,
         detailID: FilmPlaybackIdentifier? = nil, subtitle: String = "", season: Int? = nil,
         provider: String? = nil, state: String? = nil, error: String? = nil,
         triggerLabel: String? = nil) {
        self.id = id
        self.label = label
        self.kind = kind
        self.sourceKey = sourceKey
        self.detailID = detailID
        self.subtitle = subtitle
        self.season = season
        self.provider = provider
        self.state = state
        self.error = error
        self.triggerLabel = triggerLabel.flatMap { $0.isEmpty ? nil : $0 } ?? label
    }
}

public struct FilmSourceInspectLine: Equatable, Sendable {
    public let id: String
    public let label: String
    public let provider: String?
    public let isPan: Bool
    public let requiresPanExpand: Bool
    public let episodeCount: Int?

    public init(id: String, label: String, provider: String? = nil,
                isPan: Bool, requiresPanExpand: Bool, episodeCount: Int? = nil) {
        self.id = id
        self.label = label
        self.provider = provider
        self.isPan = isPan
        self.requiresPanExpand = requiresPanExpand
        self.episodeCount = episodeCount
    }

    init(_ value: RuntimeValue) throws {
        let fields = try value.filmRequiredObject()
        guard let id = fields["id"]?.filmScalar, !id.isEmpty else {
            throw FilmPlaybackError.invalidResponse
        }
        self.id = id
        label = fields["label"]?.filmText.flatMap { $0.isEmpty ? nil : $0 } ?? id
        provider = fields["provider"]?.filmText.flatMap { $0.isEmpty ? nil : $0 }
        isPan = fields["isPan"] == .bool(true)
        requiresPanExpand = fields["requiresPanExpand"] == .bool(true)
        episodeCount = fields["episodeCount"]?.filmInteger
    }
}

public struct FilmSourceInspectResult: Equatable, Sendable {
    public let sessionID: UUID
    public let sourceID: String
    public let kind: String
    public let lines: [FilmSourceInspectLine]
    public let autoSelectLineID: String?

    public init(sessionID: UUID, sourceID: String, kind: String,
                lines: [FilmSourceInspectLine], autoSelectLineID: String?) {
        self.sessionID = sessionID
        self.sourceID = sourceID
        self.kind = kind
        self.lines = lines
        self.autoSelectLineID = autoSelectLineID
    }

    public init(value: RuntimeValue) throws {
        let fields = try value.filmRequiredObject()
        guard let sessionID = UUID(uuidString: try fields.filmString("sessionId")) else {
            throw FilmPlaybackError.invalidResponse
        }
        self.sessionID = sessionID
        sourceID = try fields.filmString("sourceId")
        kind = try fields.filmString("kind")
        lines = try fields.filmArray("lines").map(FilmSourceInspectLine.init)
        autoSelectLineID = fields["autoSelectLineId"]?.filmScalar.flatMap { $0.isEmpty ? nil : $0 }
    }
}

private extension FilmSelectionOption {
    enum Menu { case source, line, season }
    init(_ value: RuntimeValue, menu: Menu) throws {
        let fields = try value.filmRequiredObject()
        let number = menu == .season ? fields["season"]?.filmInteger ?? 1 : nil
        self.init(id: try number.map { "season:\($0)" } ?? fields.filmString("id"),
                  label: fields["label"]?.filmText.flatMap { $0.isEmpty ? nil : $0 } ?? number.map { "第\($0)季" } ?? "",
                  kind: menu == .source ? fields["kind"]?.filmText ?? "" : menu == .line ? "line" : "season",
                  sourceKey: menu == .source ? fields["sourceKey"]?.filmText : nil,
                  detailID: menu == .source ? (try? fields["detailId"].flatMap { try FilmPlaybackIdentifier($0) }) : nil,
                  subtitle: menu == .source ? fields["subtitle"]?.filmText ?? "" : "",
                  season: number,
                  provider: menu == .line ? fields["provider"]?.filmText.flatMap { $0.isEmpty ? nil : $0 } : nil,
                  state: menu == .source ? fields["state"]?.filmText : nil,
                  error: menu == .source ? fields["error"]?.filmText.flatMap { $0.isEmpty ? nil : $0 } : nil,
                  triggerLabel: fields["triggerLabel"]?.filmText)
    }
}

public struct FilmWorkSnapshot: Equatable, Sendable {
    public let targetID: String
    public let keyword: String
    public let kind: FilmPlaybackKind?
    public let title: String
    public let subtitle: String
    public let poster: String
    public let backdrop: String
    public let logo: String
    public let year: String
    public let countries: String
    public let duration: String
    public let seasonCount: Int?
    public let episodeCount: Int?
    public let genres: [String]
    public let score: String
    public let scoreProvider: String
    public let directors: String
    public let cast: [FilmCastMember]
    public let summary: String
    public let tmdb: FilmTmdbRef?
    public let douban: FilmDoubanRef?
    public let relatedItems: [FilmItem]

    init(_ value: RuntimeValue) throws {
        let fields = try value.filmRequiredObject()
        targetID = fields["targetId"]?.filmText ?? ""
        keyword = fields["keyword"]?.filmText ?? ""
        if let raw = fields["kind"]?.filmText, !raw.isEmpty {
            guard let parsed = FilmPlaybackKind(rawValue: raw) else { throw FilmPlaybackError.invalidResponse }
            kind = parsed
        } else {
            kind = nil
        }
        title = fields["title"]?.filmText ?? ""
        subtitle = fields["subtitle"]?.filmText ?? ""
        poster = fields["poster"]?.filmText ?? ""
        backdrop = fields["backdrop"]?.filmText ?? ""
        logo = fields["logo"]?.filmText ?? ""
        year = fields["year"]?.filmText ?? ""
        countries = fields["countries"]?.filmText ?? ""
        duration = fields["duration"]?.filmText ?? ""
        seasonCount = fields["seasonCount"]?.filmInteger
        episodeCount = fields["episodeCount"]?.filmInteger
        genres = (fields["genres"]?.filmArray ?? []).compactMap { $0.filmText }.filter { !$0.isEmpty }
        score = fields["score"]?.filmText ?? ""
        scoreProvider = fields["scoreProvider"]?.filmText ?? ""
        directors = fields["directors"]?.filmText ?? ""
        summary = fields["summary"]?.filmText ?? ""

        if let tmdbObj = fields["tmdb"]?.filmObject,
           let tk = tmdbObj["kind"]?.filmText, (tk == "movie" || tk == "tv"),
           let tid = tmdbObj["id"]?.filmInteger, tid > 0 {
            tmdb = FilmTmdbRef(kind: tk, id: tid)
        } else {
            tmdb = nil
        }

        if let doubanObj = fields["douban"]?.filmObject,
           let dk = doubanObj["kind"]?.filmText, (dk == "movie" || dk == "tv"),
           let did = doubanObj["id"]?.filmScalar, !did.isEmpty {
            douban = FilmDoubanRef(kind: dk, id: did)
        } else {
            douban = nil
        }

        cast = (fields["cast"]?.filmArray ?? []).compactMap { raw -> FilmCastMember? in
            guard let row = raw.filmObject, let name = row["name"]?.filmText, !name.isEmpty else { return nil }
            let id = row["id"]?.filmScalar ?? name
            let role = row["role"]?.filmText ?? ""
            let avatarURL = FilmPlaybackPresentation.artwork(row["avatar"])
            return FilmCastMember(id: id, name: name, role: role, portraitURL: avatarURL)
        }

        relatedItems = try (fields["relatedCards"]?.filmArray ?? []).compactMap { raw -> FilmItem? in
            guard let row = raw.filmObject,
                  let id = row["id"]?.filmText, !id.isEmpty else { return nil }
            let entry = try FilmEntry(value: raw)
            return FilmItem(
                sourceID: entry.tmdb != nil ? "tmdb" : entry.douban != nil ? "douban" : "related",
                id: entry.tmdb.map { String($0.id) } ?? entry.douban?.id ?? id,
                title: entry.title,
                kind: entry.kind,
                posterURL: FilmPlaybackPresentation.artwork(.string(entry.poster)),
                score: entry.score,
                subtitle: entry.subtitle,
                entry: entry
            )
        }
    }
}

public struct FilmDirectoryItem: Equatable, Sendable {
    public let id: String
    public let candidateID: String?
    public let index: Int
    public let season: Int?
    public let episode: Int?
    public let globalEpisode: Int?
    public let numberLabel: String
    public let title: String
    public let fileName: String
    public let path: String
    public let sourceLabel: String
    public let summary: String
    public let still: String
    public let duration: String
    public let airDate: String
    public let quality: String
    public let active: Bool
    public let direct: RuntimeObject?

    init(_ value: RuntimeValue) throws {
        let fields = try value.filmRequiredObject()
        let id = try fields.filmString("id")
        self.id = id
        candidateID = fields["candidateId"]?.filmText ?? (id.hasPrefix("cand:") ? String(id.dropFirst(5)) : nil)
        index = fields["index"]?.filmInteger ?? 0
        season = fields["season"]?.filmInteger
        episode = fields["episode"]?.filmInteger
        let encodedGlobal = id.hasPrefix("ep:") ? id.split(separator: ":").dropFirst(3).first.flatMap { Int($0) } : nil
        globalEpisode = fields["globalEpisode"]?.filmInteger ?? encodedGlobal
        numberLabel = fields["numberLabel"]?.filmText ?? ""
        title = fields["title"]?.filmRuleDisplayText ?? ""
        fileName = fields["fileName"]?.filmRuleDisplayText ?? ""
        path = fields["path"]?.filmRuleDisplayText ?? ""
        sourceLabel = fields["sourceLabel"]?.filmText ?? ""
        summary = fields["summary"]?.filmText ?? ""
        still = fields["still"]?.filmText ?? ""
        duration = fields["duration"]?.filmText ?? ""
        airDate = fields["airDate"]?.filmText ?? ""
        quality = fields["quality"]?.filmText ?? ""
        active = fields["active"] == .bool(true)
        direct = fields["direct"]?.filmObject
    }

    public var isPlayable: Bool { !id.hasPrefix("raw:") || direct != nil }
}

public struct FilmPlayerOption: Equatable, Sendable {
    public let key: String
    public let label: String
    public let active: Bool
}

public struct PlayerHistory: Equatable, Sendable {
    public let candidateID: String?
    public let fileName: String?
    public let season: Int?
    public let episode: Int?
    public let globalEpisode: Int?
    public let position: Double
    public let duration: Double
    public let ended: Bool
    public let hasSourceBinding: Bool

    init?(_ value: RuntimeValue?) throws {
        guard let value, value != .null else { return nil }
        let fields = try value.filmRequiredObject()
        candidateID = fields["candidateId"]?.filmText
        fileName = fields["fileName"]?.filmText
        season = fields["season"]?.filmInteger
        episode = fields["episode"]?.filmInteger
        globalEpisode = fields["globalEpisode"]?.filmInteger
        position = fields["position"]?.filmNumber ?? 0
        duration = fields["duration"]?.filmNumber ?? 0
        ended = fields["ended"] == .bool(true)
        if case .bool(let flag)? = fields["hasSourceBinding"] {
            hasSourceBinding = flag
        } else {
            hasSourceBinding = true
        }
    }

    func matches(_ item: FilmDirectoryItem) -> Bool {
        if let season, let other = item.season, season != other { return false }
        if let episode, let other = item.episode, episode != other { return false }
        if let globalEpisode, let other = item.globalEpisode, globalEpisode != other { return false }

        if let candidateID, !candidateID.isEmpty, candidateID == item.candidateID { return true }
        if let globalEpisode, globalEpisode > 0, globalEpisode == item.globalEpisode { return true }
        if let season, let episode, episode > 0, season == item.season, episode == item.episode { return true }
        return false
    }
}

public struct FilmPlayerCurrent: Equatable, Sendable {
    public let occurrenceID: String
    public let candidateID: String
    public let position: Double
    public let duration: Double
    public let prewarm: Bool?
    public let paused: Bool
    public let title: String
    public let season: Int?
    public let episode: Int?
    public let globalEpisode: Int?
    public let episodeLabel: String
    public let sourceLabel: String
    public let quality: String
    public let provider: String?
    public let siteLabel: String?
    public let lineLabel: String?
    public let path: String?
    public let fileName: String?

    init(occurrenceID: String, candidateID: String, position: Double, duration: Double,
         prewarm: Bool?, paused: Bool, title: String, season: Int?, episode: Int?,
         globalEpisode: Int?, episodeLabel: String, sourceLabel: String, quality: String,
         provider: String?, siteLabel: String?, lineLabel: String?, path: String?, fileName: String?) {
        self.occurrenceID = occurrenceID
        self.candidateID = candidateID
        self.position = position
        self.duration = duration
        self.prewarm = prewarm
        self.paused = paused
        self.title = title
        self.season = season
        self.episode = episode
        self.globalEpisode = globalEpisode
        self.episodeLabel = episodeLabel
        self.sourceLabel = sourceLabel
        self.quality = quality
        self.provider = provider
        self.siteLabel = siteLabel
        self.lineLabel = lineLabel
        self.path = path
        self.fileName = fileName
    }

    init?(_ value: RuntimeValue?) throws {
        guard let value, value != .null else { return nil }
        let fields = try value.filmRequiredObject()
        occurrenceID = try fields.filmString("occurrenceId")
        candidateID = fields["candidateId"]?.filmText ?? ""
        position = fields["position"]?.filmNumber ?? 0
        duration = fields["duration"]?.filmNumber ?? 0
        if case .bool(let flag)? = fields["prewarm"] { prewarm = flag } else { prewarm = nil }
        paused = fields["paused"] == .bool(true)
        title = fields["title"]?.filmText ?? ""
        season = fields["season"]?.filmInteger
        episode = fields["episode"]?.filmInteger
        globalEpisode = fields["globalEpisode"]?.filmInteger
        episodeLabel = fields["episodeLabel"]?.filmText ?? ""
        sourceLabel = fields["sourceLabel"]?.filmText ?? ""
        quality = fields["quality"]?.filmText ?? ""
        provider = fields["provider"]?.filmText.flatMap { $0.isEmpty ? nil : $0 }
        siteLabel = fields["siteLabel"]?.filmText; lineLabel = fields["lineLabel"]?.filmText
        path = fields["path"]?.filmText; fileName = fields["fileName"]?.filmText
    }
}

public struct FilmResumePreview: Equatable, Sendable {
    public let position: Double
    public let duration: Double
}

public struct FilmPlaybackSnapshot: Equatable, Sendable {
    public let sessionID: UUID
    public let sequence: Int64
    public let targetID: String
    public let keyword: String
    public let entryResolution: String?
    public let stage: String
    public let error: String?
    public let errorStage: String?
    public let reportError: String?
    public let noSources: Bool
    public let sourcesPending: Bool
    public let hydrate: RuntimeValue?
    public private(set) var work: FilmWorkSnapshot

    public struct SourceMenu: Equatable, Sendable {
        public var selectedID: String?
        public var placeholder: String
        public var disabled: Bool
        public var canLoadMore: Bool
        public var loadingMore: Bool
        public var options: [FilmSelectionOption]
    }
    public private(set) var sourceMenu: SourceMenu
    public struct LineMenu: Equatable, Sendable {
        public var visible: Bool
        public var selectedID: String?
        public var options: [FilmSelectionOption]
    }
    public private(set) var lineMenu: LineMenu
    public struct Directory: Equatable, Sendable {
        public var mode: String
        public var loading: Bool
        public var refreshing: Bool
        public var error: String?
        public var selectedSeason: Int?
        public var canLoadMore: Bool
        public var loadingMore: Bool
        public var previewEpisodes: Bool
        public var canTogglePreview: Bool
        public var seasons: [FilmSelectionOption]
        public var items: [FilmDirectoryItem]
        public var rawItems: [FilmDirectoryItem]
    }
    public private(set) var directory: Directory
    public struct Player: Equatable, Sendable {
        public var current: FilmPlayerCurrent?
        public var history: PlayerHistory?
        public var shortVideo: Bool
        public var canPrevious: Bool
        public var canNext: Bool
        public var canSwitchSource: Bool
        public var canBlockSource: Bool
        public var activeSourceLabel: String
        public var activeEpisodeLabel: String
        public var activeSeason: Int?
        public var activeEpisode: Int?
        public var resumePreview: FilmResumePreview?
        public var activeQuality: String
        public var activePan: String
        public var availableQualities: [FilmPlayerOption]
        public var availablePans: [FilmPlayerOption]
        public var mode: String
        public var canAutoSwitch: Bool
        public var canRetry: Bool
    }
    public private(set) var player: Player

    public var current: FilmPlayerCurrent? { player.current }

    public init(value: RuntimeValue) throws {
        let fields = try value.filmRequiredObject()
        guard let id = UUID(uuidString: try fields.filmString("sessionId")),
              let sequence = fields["sequence"]?.filmInteger else {
            throw FilmPlaybackError.invalidResponse
        }
        sessionID = id
        self.sequence = Int64(sequence)
        targetID = try fields.filmString("targetId")
        keyword = fields["keyword"]?.filmText ?? ""
        entryResolution = fields["entryResolution"]?.filmText
        stage = try fields.filmString("stage")
        error = fields["error"]?.filmText.flatMap { $0.isEmpty ? nil : $0 }
        errorStage = fields["errorStage"]?.filmText.flatMap { $0.isEmpty ? nil : $0 }
        reportError = fields["reportError"]?.filmText.flatMap { $0.isEmpty ? nil : $0 }
        noSources = fields["noSources"] == .bool(true)
        sourcesPending = fields["sourcesPending"] == .bool(true)
        hydrate = fields["hydrate"]
        work = try FilmWorkSnapshot(fields.filmValue("work"))

        let sm = try fields.filmValue("sourceMenu").filmRequiredObject()
        sourceMenu = SourceMenu(
            selectedID: sm["selectedId"]?.filmText.flatMap { $0.isEmpty ? nil : $0 },
            placeholder: sm["placeholder"]?.filmText.flatMap { $0.isEmpty ? nil : $0 } ?? "选择站点源",
            disabled: sm["disabled"] == .bool(true), canLoadMore: sm["canLoadMore"] == .bool(true),
            loadingMore: sm["loadingMore"] == .bool(true),
            options: try sm.filmArray("options").map { try FilmSelectionOption($0, menu: .source) })
        let lm = try fields.filmValue("lineMenu").filmRequiredObject()
        lineMenu = LineMenu(visible: lm["visible"] == .bool(true),
            selectedID: lm["selectedId"]?.filmScalar.flatMap { $0.isEmpty ? nil : $0 },
            options: try lm.filmArray("options").map { try FilmSelectionOption($0, menu: .line) })
        let dir = try fields.filmValue("directory").filmRequiredObject()
        directory = Directory(
            mode: dir["mode"]?.filmText.flatMap { $0.isEmpty ? nil : $0 } ?? "empty",
            loading: dir["loading"] == .bool(true), refreshing: dir["refreshing"] == .bool(true),
            error: dir["error"]?.filmText.flatMap { $0.isEmpty ? nil : $0 },
            selectedSeason: dir["selectedSeason"]?.filmInteger,
            canLoadMore: dir["canLoadMore"] == .bool(true), loadingMore: dir["loadingMore"] == .bool(true),
            previewEpisodes: dir["previewEpisodes"] == .bool(true), canTogglePreview: dir["canTogglePreview"] == .bool(true),
            seasons: try dir.filmArray("seasons").map { try FilmSelectionOption($0, menu: .season) },
            items: try dir.filmArray("items").map(FilmDirectoryItem.init),
            rawItems: try (dir["rawItems"]?.filmArray ?? []).map(FilmDirectoryItem.init))
        let pl = try fields.filmValue("player").filmRequiredObject()
        func playerOptions(_ name: String, key: String) throws -> [FilmPlayerOption] {
            try (pl[name]?.filmArray ?? []).map { raw in
                let fields = try raw.filmRequiredObject()
                return FilmPlayerOption(key: try fields.filmString(key), label: fields["label"]?.filmText ?? "", active: fields["active"] == .bool(true))
            }
        }
        player = Player(
            current: try FilmPlayerCurrent(pl["current"]), history: try PlayerHistory(pl["history"]),
            shortVideo: pl["shortVideo"] == .bool(true), canPrevious: pl["canPrevious"] == .bool(true),
            canNext: pl["canNext"] == .bool(true), canSwitchSource: pl["canSwitchSource"] == .bool(true),
            canBlockSource: pl["canBlockSource"] == .bool(true), activeSourceLabel: pl["activeSourceLabel"]?.filmText ?? "",
            activeEpisodeLabel: pl["activeEpisodeLabel"]?.filmText ?? "",
            activeSeason: pl["activeSeason"]?.filmInteger, activeEpisode: pl["activeEpisode"]?.filmInteger,
            resumePreview: try Self.resumePreview(pl["resumePreview"]), activeQuality: pl["activeQuality"]?.filmText ?? "",
            activePan: pl["activePan"]?.filmText ?? "", availableQualities: try playerOptions("availableQualities", key: "key"),
            availablePans: try playerOptions("availablePans", key: "provider"), mode: pl["mode"]?.filmText ?? "smart",
            canAutoSwitch: try pl.filmBool("canAutoSwitch"), canRetry: pl["canRetry"] == .bool(true))
    }

    private static func resumePreview(_ value: RuntimeValue?) throws -> FilmResumePreview? {
        guard let value, value != .null else { return nil }
        let fields = try value.filmRequiredObject()
        return FilmResumePreview(position: try fields.filmNumber("position"), duration: try fields.filmNumber("duration"))
    }

    func applyingFastStartDisplay(_ binding: EpisodeCacheBinding, occurrenceID: String, position: Double) -> Self {
        var result = self
        let normalizedQuality = FilmResourceQuality.normalizedKey(from: binding.qualityKey)
        let qualityKeyValue = normalizedQuality.isEmpty ? binding.qualityKey : normalizedQuality
        let qualityBadge = FilmResourceQuality(rawValue: qualityKeyValue)?.title ?? binding.qualityKey
        let panProvider = binding.panProvider.trimmingCharacters(in: .whitespacesAndNewlines)
        let providerValue = panProvider.isEmpty ? nil : panProvider
        let resolvedSeason = binding.season > 0 ? binding.season : player.activeSeason
        let resolvedEpisode = binding.episode > 0 ? binding.episode : player.activeEpisode
        let resolvedGlobal = binding.globalEpisode > 0 ? binding.globalEpisode : nil
        result.player.current = FilmPlayerCurrent(
            occurrenceID: occurrenceID,
            candidateID: binding.candidateID,
            position: position,
            duration: binding.durationSec,
            prewarm: false,
            paused: false,
            title: work.title,
            season: resolvedSeason,
            episode: resolvedEpisode,
            globalEpisode: resolvedGlobal,
            episodeLabel: player.activeEpisodeLabel,
            sourceLabel: binding.sourceLabel,
            quality: qualityBadge,
            provider: providerValue,
            siteLabel: binding.siteLabel.isEmpty ? nil : binding.siteLabel,
            lineLabel: binding.lineLabel.isEmpty ? nil : binding.lineLabel,
            path: binding.filePath.isEmpty ? nil : binding.filePath,
            fileName: binding.fileName.isEmpty ? nil : binding.fileName
        )
        if !binding.sourceLabel.isEmpty { result.player.activeSourceLabel = binding.sourceLabel }
        if !qualityKeyValue.isEmpty {
            result.player.activeQuality = qualityKeyValue
            result.player.availableQualities = result.player.availableQualities.map {
                FilmPlayerOption(key: $0.key, label: $0.label, active: $0.key == qualityKeyValue)
            }
        }
        if !panProvider.isEmpty {
            result.player.activePan = panProvider
            result.player.availablePans = result.player.availablePans.map {
                FilmPlayerOption(key: $0.key, label: $0.label, active: $0.key == panProvider)
            }
        }
        return result
    }

    var isSettledForDetailRestore: Bool {
        entryResolution != "loading" && !directory.loading && !(noSources && sourcesPending)
    }

    func retainingLoadedPresentation(_ previous: Self?) -> Self {
        guard let previous else { return self }
        var result = self
        let previousHasDirectory = !previous.directory.items.isEmpty || !previous.directory.rawItems.isEmpty
        let currentDirectoryEmpty = directory.items.isEmpty && directory.rawItems.isEmpty
        let sameBrowseScope = sourceMenu.selectedID == previous.sourceMenu.selectedID &&
            lineMenu.selectedID == previous.lineMenu.selectedID &&
            directory.selectedSeason == previous.directory.selectedSeason
        let pendingSourcesWithoutSelection = noSources && sourcesPending && sourceMenu.selectedID == nil
        if previousHasDirectory && currentDirectoryEmpty &&
           (directory.loading || (noSources && sourcesPending)) &&
           (sameBrowseScope || pendingSourcesWithoutSelection) {
            result.directory.items = previous.directory.items
            result.directory.rawItems = previous.directory.rawItems
            result.directory.seasons = previous.directory.seasons
        }
        return result
    }

    var loadingStageTitle: String? {
        switch stage {
        case "loading": "加载片源…"
        case "searching", "cached", "history", "manual": "匹配片源…"
        case "resolving": "正在获取播放地址…"
        case "pending": "准备播放…"
        default: nil
        }
    }

    func hasSamePresentation(as other: Self) -> Bool {
        // Timeline samples belong to the media store, not directory presentation.
        var lhs = player, rhs = other.player
        lhs.current = nil; rhs.current = nil
        return sessionID == other.sessionID && targetID == other.targetID && keyword == other.keyword &&
        entryResolution == other.entryResolution && stage == other.stage && error == other.error && errorStage == other.errorStage &&
        reportError == other.reportError && noSources == other.noSources && sourcesPending == other.sourcesPending && work == other.work &&
        sourceMenu == other.sourceMenu && lineMenu == other.lineMenu && directory == other.directory &&
        lhs == rhs && current?.prewarm == other.current?.prewarm &&
        current?.occurrenceID == other.current?.occurrenceID &&
        current?.candidateID == other.current?.candidateID &&
        current?.siteLabel == other.current?.siteLabel && current?.lineLabel == other.current?.lineLabel &&
        current?.path == other.current?.path && current?.fileName == other.current?.fileName
    }

    public func hasSameDetailPresentation(as other: Self) -> Bool {
        let lhsSource = sourceMenu.selectedID.flatMap { id in sourceMenu.options.first { $0.id == id } }
        let rhsSource = other.sourceMenu.selectedID.flatMap { id in other.sourceMenu.options.first { $0.id == id } }
        let lhsLine = lineMenu.selectedID.flatMap { id in lineMenu.options.first { $0.id == id } }
        let rhsLine = other.lineMenu.selectedID.flatMap { id in other.lineMenu.options.first { $0.id == id } }
        return sessionID == other.sessionID && targetID == other.targetID && keyword == other.keyword &&
        entryResolution == other.entryResolution &&
        noSources == other.noSources && sourcesPending == other.sourcesPending && work == other.work &&
        sourceMenu.selectedID == other.sourceMenu.selectedID &&
        lhsSource?.kind == rhsSource?.kind &&
        lhsSource?.displayTitle == rhsSource?.displayTitle &&
        lhsSource?.triggerLabel == rhsSource?.triggerLabel &&
        lineMenu.selectedID == other.lineMenu.selectedID &&
        lhsLine?.displayTitle == rhsLine?.displayTitle &&
        lhsLine?.triggerLabel == rhsLine?.triggerLabel &&
        directory == other.directory &&
        player.history == other.player.history
    }

}

public struct FilmFastStartCache: Sendable, Equatable {
    public enum Branch: String, Sendable { case complete, partial }
    public let entityID: String; public let branch: Branch; public let candidateID: String; public let routeKey: String
    public let skipMediaResolve: Bool
    public let quality: String; public let panProvider: String; public let sourceKey: String; public let sourceLabel: String
    public let siteLabel: String; public let lineLabel: String; public let path: String; public let fileName: String; public let displayURL: String
    public init(entityID: String, branch: Branch, candidateID: String, routeKey: String, quality: String, panProvider: String, sourceKey: String, sourceLabel: String, siteLabel: String, lineLabel: String, path: String, fileName: String, displayURL: String, skipMediaResolve: Bool = false) {
        self.entityID = entityID; self.branch = branch; self.candidateID = candidateID; self.routeKey = routeKey; self.quality = quality; self.panProvider = panProvider; self.sourceKey = sourceKey; self.sourceLabel = sourceLabel; self.siteLabel = siteLabel; self.lineLabel = lineLabel; self.path = path; self.fileName = fileName; self.displayURL = displayURL; self.skipMediaResolve = skipMediaResolve
    }
    public var value: RuntimeObject { ["skipMediaResolve": .bool(skipMediaResolve), "entityId": .string(entityID), "branch": .string(branch.rawValue), "candidateId": .string(candidateID), "routeKey": .string(routeKey), "quality": .string(quality), "panProvider": .string(panProvider), "sourceKey": .string(sourceKey), "sourceLabel": .string(sourceLabel), "siteLabel": .string(siteLabel), "lineLabel": .string(lineLabel), "path": .string(path), "fileName": .string(fileName), "displayUrl": .string(displayURL)] }
}

public struct FilmFastStartMeta: Sendable, Equatable {
    public let sourceKey: String; public let candidateID: String; public let lineLabel: String; public let fileName: String
    public let season: Int; public let episode: Int; public let globalEpisode: Int
    public var value: RuntimeObject { ["sourceKey": .string(sourceKey), "candidateId": .string(candidateID), "lineLabel": .string(lineLabel), "fileName": .string(fileName), "season": .number(Double(season)), "episode": .number(Double(episode)), "globalEpisode": .number(Double(globalEpisode))] }
}

public struct FilmPlayResolution: Sendable {
    public let sessionID: UUID
    public let occurrenceID: String
    public let candidateID: String
    public let mode: String
    public let canAutoSwitch: Bool
    public let play: RuntimeValue?
    public let mediaResolved: Bool
    public let sourceInfo: RuntimeObject
    public let resumePosition: Double
    public let routeKey: String?
    public let probeMeta: RuntimeObject?
    public let entityID: String?
    public let snapshot: FilmPlaybackSnapshot

    init(sessionID: UUID, occurrenceID: String, candidateID: String, mode: String,
         canAutoSwitch: Bool, play: RuntimeValue?, mediaResolved: Bool = true, sourceInfo: RuntimeObject,
         resumePosition: Double, routeKey: String?, probeMeta: RuntimeObject?,
         entityID: String?, snapshot: FilmPlaybackSnapshot) {
        self.sessionID = sessionID
        self.occurrenceID = occurrenceID
        self.candidateID = candidateID
        self.mode = mode
        self.canAutoSwitch = canAutoSwitch
        self.play = play
        self.mediaResolved = mediaResolved
        self.sourceInfo = sourceInfo
        self.resumePosition = resumePosition
        self.routeKey = routeKey
        self.probeMeta = probeMeta
        self.entityID = entityID
        self.snapshot = snapshot
    }

    public init(value: RuntimeValue) throws {
        let fields = try value.filmRequiredObject()
        guard let sessionID = UUID(uuidString: try fields.filmString("sessionId")),
              let position = fields["resumePosition"]?.filmNumber, position.isFinite, position >= 0 else {
            throw FilmPlaybackError.invalidResponse
        }
        self.sessionID = sessionID
        occurrenceID = try fields.filmString("occurrenceId")
        candidateID = try fields.filmString("candidateId")
        mode = try fields.filmString("mode")
        canAutoSwitch = try fields.filmBool("canAutoSwitch")
        mediaResolved = fields["mediaResolved"] == nil ? true : try fields.filmBool("mediaResolved")
        play = fields["play"]
        guard mediaResolved == false || play != nil else { throw FilmPlaybackError.invalidResponse }
        sourceInfo = try fields.filmValue("sourceInfo").filmRequiredObject()
        resumePosition = position
        routeKey = fields["routeKey"]?.filmText
        probeMeta = fields["probeMeta"]?.filmObject
        entityID = fields["entityId"]?.filmText
        snapshot = try FilmPlaybackSnapshot(value: fields.filmValue("snapshot"))
        guard snapshot.sessionID == sessionID, snapshot.current?.occurrenceID == occurrenceID,
              snapshot.current?.candidateID == candidateID else { throw FilmPlaybackError.invalidResponse }
    }
}

public struct FilmPrefetchedNeighbor: Sendable {
    public let sessionID: UUID
    public let direction: Int
    public let occurrenceID: String
    public let candidateID: String
    public let mode: String
    public let play: RuntimeValue
    public let sourceInfo: RuntimeObject
    public let resumePosition: Double
    public let routeKey: String?
    public let probeMeta: RuntimeObject?
    public let entityID: String?
    public let season: Int?
    public let episode: Int?
    public let globalEpisode: Int?

    public static func decode(from value: RuntimeValue) throws -> FilmPrefetchedNeighbor? {
        let fields = try value.filmRequiredObject()
        guard let sessionID = UUID(uuidString: try fields.filmString("sessionId")),
              let rawDirection = fields["direction"]?.filmNumber,
              let direction = Int(exactly: rawDirection),
              (direction == 1 || direction == -1) else {
            throw FilmPlaybackError.invalidResponse
        }
        guard try fields.filmBool("available") else { return nil }
        let occurrenceID = try fields.filmString("occurrenceId")
        let candidateID = try fields.filmString("candidateId")
        let mode = try fields.filmString("mode")
        let play = try fields.filmValue("play")
        let sourceInfo = try fields.filmValue("sourceInfo").filmRequiredObject()
        let position = fields["resumePosition"]?.filmNumber ?? 0
        let routeKey = fields["routeKey"]?.filmText
        let probeMeta = fields["probeMeta"]?.filmObject
        let entityID = fields["entityId"]?.filmText
        let intent = fields["intent"]?.filmObject
        let season = intent?["season"]?.filmNumber.flatMap(Int.init(exactly:))
        let episode = intent?["episode"]?.filmNumber.flatMap(Int.init(exactly:))
        let globalEpisode = intent?["globalEpisode"]?.filmNumber.flatMap(Int.init(exactly:))
        guard !occurrenceID.isEmpty, !candidateID.isEmpty, position.isFinite, position >= 0 else {
            throw FilmPlaybackError.invalidResponse
        }
        return FilmPrefetchedNeighbor(
            sessionID: sessionID, direction: direction, occurrenceID: occurrenceID,
            candidateID: candidateID, mode: mode, play: play,
            sourceInfo: sourceInfo, resumePosition: position,
            routeKey: routeKey, probeMeta: probeMeta, entityID: entityID,
            season: season, episode: episode, globalEpisode: globalEpisode
        )
    }
}

/// Sensitive input: consumed by the native media owner, never ordinary presentation.
public struct FilmPlaybackError: Error, Equatable, Sendable, LocalizedError, CancellationErrorRepresentable {
    public let code: String
    public let detail: String?
    public init(code: String, detail: String? = nil) {
        self.code = code
        self.detail = detail
    }
    public var isCancellationError: Bool { ["CANCELLED", "MEDIA_CANCELLED"].contains(code) }
    static let invalidResponse = Self(code: "INVALID_RESPONSE")
    static let closed = Self(code: "CLOSED")
    public var errorDescription: String? {
        if let detail, !detail.isEmpty { return detail }
        return Self.knownMessage(for: code) ?? "操作失败"
    }

    public static func knownMessage(for code: String) -> String? {
        switch code {
        case "EMPTY_DIRECTORY": return "该线路暂无可播内容"
        case "NO_VIDEO_SOURCES": return "暂无可用视频源"
        case "NO_MATCH": return "未找到匹配片源"
        case "NO_MATCH_PAN": return "暂无匹配网盘片源"
        case "NO_MATCH_QUALITY": return "暂无匹配画质片源"
        case "NO_MATCH_SWITCH": return "暂无其他可用片源"
        case "NO_EPISODE_MAPPING": return "未找到对应集数"
        case "NOT_FOUND": return "请求的内容不存在"
        case "STALE_SOURCE": return "来源已变更，请重新选择"
        case "SOURCE_DISABLED": return "来源已停用，请切换来源"
        case "SOURCE_NOT_FOUND": return "来源不存在，请切换来源"
        case "SOURCE_FAILURE": return "来源请求失败"
        case "SHARE_EXPIRED": return "分享已取消或已过期"
        case "SHARE_NOT_FOUND": return "分享不存在或文件已删除"
        case "SHARE_PASSWORD_REQUIRED": return "该分享需要提取码"
        case "SHARE_PASSWORD_INVALID": return "分享提取码错误"
        case "MEDIA_URL_EXPIRED": return "上游视频已失效"
        case "RATE_LIMITED": return "请求过于频繁，请稍后重试"
        case "UPSTREAM_FORMAT", "INVALID_DETAIL", "INVALID_RESULT", "INVALID_RESPONSE": return "返回数据格式错误"
        case "UPSTREAM_HTTP", "UPSTREAM_ERROR", "MEDIA_UPSTREAM_ERROR": return "上游服务请求失败"
        case "NETWORK_ERROR", "MEDIA_HTTP_NETWORK_FAILED": return "网络连接失败"
        case "TIMEOUT", "MEDIA_HTTP_DEADLINE", "MEDIA_UPSTREAM_TIMEOUT": return "请求超时，请稍后重试"
        case "SCRIPT_FAILURE", "CAT_FAILURE": return "脚本执行失败"
        case "SCRIPT_PROTOCOL_ERROR": return "脚本响应格式错误"
        case "UNSUPPORTED_OPERATION", "METHOD_NOT_FOUND": return "当前站点不支持此操作"
        case "CAPABILITY_UNAVAILABLE": return "来源暂不可用，请稍后重试"
        case "RESOURCE_LIMIT": return "请求超出处理限制"
        case "NOT_CONFIGURED": return "尚未配置对应网盘账号"
        case "AUTH_REQUIRED": return "请先登录对应网盘账号"
        case "LOGIN_EXPIRED": return "网盘登录已失效，请重新登录"
        case "AUTH_FAILED": return "网盘登录态已失效，请重新登录"
        case "CHALLENGE_REQUIRED": return "需要完成账号安全验证"
        case "WEB_INTERACTION_REQUIRED": return "需要完成网页验证，请在数据源设置中检查 Cookie 或代理后重试"
        case "STALE_ACCOUNT": return "账号已变更，请重试"
        case "PAN_FAILURE": return "网盘请求失败"
        case "PAN_INTERCEPTION_UNSUPPORTED": return "网盘请求未能接管，请关闭对应网盘接管后重试"
        case "SESSION_NOT_FOUND": return "会话不存在或已失效"
        case "STALE_SESSION": return "会话已失效，请重试"
        case "STALE_METADATA": return "影片资料已变更，请重试"
        case "INVALID_REQUEST", "INVALID_ARGUMENT": return "请求参数无效"
        case "INVALID_RULES": return "识别规则配置无效"
        case "INVALID_PREFERENCES": return "播放偏好设置无效"
        case "PERMISSION_DENIED": return "无权访问该资源"
        case "CLOSED", "HOST_CLOSED", "DISCONNECTED": return "本地运行器已关闭"
        case "CANCELLED", "MEDIA_CANCELLED": return "操作已取消"
        case "CORRUPT_STORAGE": return "本地数据已损坏"
        case "STORAGE_ERROR", "STORAGE_CONFLICT", "STORAGE_CHANGED", "STORAGE_CLOSED", "STORAGE_BUSY", "CACHE_LOAD_FAILED", "LIBRARY_UPDATE_FAILED": return "本地存储读写失败，请重试"
        case "FAILED": return "操作失败"
        case "HOST_UNAVAILABLE": return "本地运行器不可用"
        case "RUNTIME_CONNECTION_FAILED": return "本地运行器连接中断"
        case "RUNTIME_LAUNCH_FAILED": return "本地运行器启动失败"
        case "INVALID_DATA": return "本地数据格式无效"
        case "INVALID_PAN_CREDENTIALS": return "网盘凭据无效"
        case "PICTURE_IN_PICTURE_UNAVAILABLE": return "画中画不可用"
        case "PICTURE_IN_PICTURE_FAILED": return "画中画启动失败"
        case "OBSERVATION_CLOSED": return "播放状态连接已断开"
        case "SEARCH_OBSERVATION_CLOSED": return "搜索状态连接已断开"
        case "HISTORY_LOAD_FAILED": return "历史记录加载失败"
        case "HOME_LOAD_FAILED": return "影视数据加载失败"
        case "BUSY": return "操作尚未完成"
        case "DISABLED": return "功能已停用"
        case "NOT_READY": return "尚未准备就绪"
        case "INVALID_SOURCE": return "数据源无效"
        case "INVALID_DOCUMENT": return "配置文件格式无效"
        case "RECOVERING": return "运行器正在恢复"
        case "SHUTTING_DOWN": return "正在关闭"
        case "MEDIA_UNAVAILABLE": return "媒体暂不可用"
        case "MEDIA_HTTP_TLS_FAILED": return "安全连接失败"
        case "MEDIA_HTTP_UNAUTHORIZED": return "媒体认证失败"
        case "MEDIA_HTTP_NOT_FOUND", "MEDIA_NOT_FOUND": return "媒体资源不存在"
        case "MEDIA_HTTP_EXPIRED": return "媒体地址已过期"
        case "MEDIA_HTTP_THROTTLED": return "媒体请求过于频繁"
        case "MEDIA_HTTP_TRUNCATED", "MEDIA_READ_TRUNCATED": return "媒体响应不完整"
        case "MEDIA_RESOURCE_REVOKED", "MEDIA_READ_REVOKED": return "媒体授权已失效"
        case "MEDIA_INPUT_INVALID", "MEDIA_INVALID_REQUEST": return "媒体请求无效"
        case "MEDIA_DRM_UNSUPPORTED": return "当前媒体加密方式不受支持"
        case "MEDIA_FORMAT_UNSUPPORTED", "MEDIA_HTTP_FORMAT_UNSUPPORTED", "MEDIA_READ_FORMAT_UNSUPPORTED": return "媒体格式不受支持"
        case "MEDIA_DECODING_FAILED": return "媒体解码失败"
        case "MEDIA_OUTPUT_FAILED", "MEDIA_PLAYBACK_FAILED": return "媒体播放失败"
        case "MEDIA_OPEN_FAILED": return "媒体打开失败"
        case "MEDIA_READ_FAILED": return "媒体读取失败"
        case "MEDIA_SEEK_FAILED", "MEDIA_READ_SEEK_FAILED": return "媒体跳转失败"
        case "MEDIA_DECRYPTION_FAILED": return "媒体解密失败"
        case "MEDIA_CENC_AUXILIARY_UNAVAILABLE", "MEDIA_CENC_INIT_UNAVAILABLE": return "媒体加密初始化数据不可用"
        case "MEDIA_CENC_INIT_INVALID", "MEDIA_CENC_INVALID", "MEDIA_CENC_SEGMENT_MALFORMED": return "媒体加密数据无效"
        case "MEDIA_CENC_KEY_UNAVAILABLE": return "媒体解密密钥不可用"
        case "MEDIA_CENC_LIMIT": return "媒体加密数据超出处理限制"
        case "MEDIA_CENC_TRACK_UNAVAILABLE": return "媒体加密轨道不可用"
        case "MEDIA_CENC_UNSUPPORTED", "MEDIA_CENC_UNSUPPORTED_SCHEME_CENC", "MEDIA_CENC_UNSUPPORTED_SCHEME_CBCS": return "媒体加密方案不受支持"
        case "MEDIA_RELEASE_FAILED": return "媒体关闭失败"
        default: return code.hasPrefix("MEDIA_") ? "媒体加载失败" : nil
        }
    }
}

extension RuntimeValue {
    var filmText: String? { if case .string(let text) = self { text } else { nil } }
    var filmNumber: Double? { if case .number(let number) = self { number } else { nil } }
    var filmInteger: Int? {
        guard let number = filmNumber, number.isFinite, number >= 0,
              number <= 9_007_199_254_740_991, number.rounded(.towardZero) == number else { return nil }
        return Int(number)
    }
    var filmArray: [RuntimeValue]? { if case .array(let values) = self { values } else { nil } }
    var filmObject: RuntimeObject? { if case .object(let fields) = self { fields } else { nil } }
    var filmScalar: String? { filmText ?? filmNumber.map { String(format: "%.0f", $0) } }
    var filmRuleDisplayText: String? { filmText }
    func filmRequiredObject() throws -> RuntimeObject {
        guard let fields = filmObject else { throw FilmPlaybackError.invalidResponse }
        return fields
    }
}

extension RuntimeObject {
    func filmValue(_ key: String) throws -> RuntimeValue {
        guard let value = self[key] else { throw FilmPlaybackError.invalidResponse }
        return value
    }
    func filmString(_ key: String) throws -> String {
        guard let value = self[key]?.filmText else { throw FilmPlaybackError.invalidResponse }
        return value
    }
    func filmArray(_ key: String) throws -> [RuntimeValue] {
        guard let value = self[key]?.filmArray else { throw FilmPlaybackError.invalidResponse }
        return value
    }
    func filmBool(_ key: String) throws -> Bool {
        guard case .bool(let value)? = self[key] else { throw FilmPlaybackError.invalidResponse }
        return value
    }
    func filmNumber(_ key: String) throws -> Double {
        guard let value = self[key]?.filmNumber, value.isFinite, value >= 0 else {
            throw FilmPlaybackError.invalidResponse
        }
        return value
    }
}
