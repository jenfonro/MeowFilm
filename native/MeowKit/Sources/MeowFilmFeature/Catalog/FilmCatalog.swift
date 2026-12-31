import Foundation
import MeowRuntime
import MeowContracts

public struct FilmSourceDescriptor: Hashable, Sendable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

public enum FilmItemKind: String, Hashable, Codable, Sendable {
    case movie, tv
}

public struct FilmItemIdentity: Hashable, Codable, Sendable {
    public let sourceID: String
    public let itemID: String
    public let kind: FilmItemKind?
    public let entry: FilmEntry?

    public var targetID: String? { entry?.targetId }

    public init(sourceID: String, itemID: String, kind: FilmItemKind? = nil, entry: FilmEntry? = nil) {
        self.sourceID = sourceID
        self.itemID = itemID
        self.entry = entry
        self.kind = sourceID == "tmdb" ? kind : (entry?.kind ?? kind)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.entry?.siteEntry != nil || rhs.entry?.siteEntry != nil {
            guard let a = lhs.entry?.siteEntry, let b = rhs.entry?.siteEntry else { return false }
            return a.sourceKey == b.sourceKey && a.installationId == b.installationId &&
                a.siteKey == b.siteKey && a.detailId == b.detailId
        }
        if let a = lhs.targetID, !a.isEmpty, let b = rhs.targetID, !b.isEmpty {
            return a.utf8.elementsEqual(b.utf8)
        }
        guard (lhs.targetID ?? "").isEmpty, (rhs.targetID ?? "").isEmpty else { return false }
        return lhs.sourceID.utf8.elementsEqual(rhs.sourceID.utf8) &&
            lhs.itemID.utf8.elementsEqual(rhs.itemID.utf8) && lhs.kind == rhs.kind
    }

    public func hash(into hasher: inout Hasher) {
        if let site = entry?.siteEntry {
            hasher.combine("site-entry")
            hasher.combine(site.sourceKey)
            hasher.combine(site.installationId)
            hasher.combine(site.siteKey)
            hasher.combine(site.detailId)
            return
        }
        if let targetID, !targetID.isEmpty {
            hasher.combine(Data(targetID.utf8))
            return
        }
        hasher.combine(sourceID.utf8.count)
        for byte in sourceID.utf8 { hasher.combine(byte) }
        hasher.combine(itemID.utf8.count)
        for byte in itemID.utf8 { hasher.combine(byte) }
        hasher.combine(kind)
    }
}

public struct FilmItem: Equatable, Codable, Sendable {
    public let sourceID: String
    public let id: String
    public let title: String
    public let kind: FilmItemKind?
    public let posterURL: URL?
    public let posterFallbackURLs: [URL]
    public var posterURLs: [URL] { ([posterURL].compactMap { $0 } + posterFallbackURLs).reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
    /// Higher-resolution poster for full-width detail artwork; cards keep `posterURL`.
    public let largePosterURL: URL?
    public let score: String
    public let subtitle: String
    public let entry: FilmEntry?

    public var targetID: String? { entry?.targetId }

    public func resolvedForPlayback(category: FilmCategory? = nil, kind overrideKind: FilmPlaybackKind? = nil) throws -> FilmItem {
        if let overrideKind {
            return withResolvedKind(overrideKind.rawValue)
        }
        if let category {
            return withResolvedKind(category == .movie ? FilmItemKind.movie.rawValue : FilmItemKind.tv.rawValue)
        }
        if entry?.siteEntry != nil {
            return self
        }
        if let kind = entry?.kind ?? kind {
            return withResolvedKind(kind.rawValue)
        }
        throw FilmPlaybackError(code: "INVALID_REQUEST", detail: "缺少影片类型")
    }

    public func withResolvedKind(_ kind: String) -> FilmItem {
        let resolved = FilmItemKind(rawValue: kind)
        let entry = entry.map { base in
            FilmEntry(targetId: base.targetId, keyword: base.keyword, title: base.title,
                subtitle: base.subtitle, poster: base.poster, posters: base.posters, backdrop: base.backdrop, score: base.score,
                textBadge: base.textBadge, siteLabel: base.siteLabel, kind: resolved, year: base.year,
                season: base.season, episode: base.episode, seasonHint: base.seasonHint,
                tmdb: base.tmdb, douban: base.douban, siteEntry: base.siteEntry)
        }
        return FilmItem(sourceID: sourceID, id: id, title: title, kind: resolved,
            posterURL: posterURL, posterFallbackURLs: posterFallbackURLs, largePosterURL: largePosterURL, score: score, subtitle: subtitle, entry: entry)
    }

    public var identity: FilmItemIdentity {
        FilmItemIdentity(sourceID: sourceID, itemID: id, kind: kind, entry: entry)
    }

    public init(sourceID: String, id: String, title: String, kind: FilmItemKind? = nil, posterURL: URL? = nil,
                posterFallbackURLs: [URL] = [], largePosterURL: URL? = nil, score: String = "", subtitle: String = "",
                entry: FilmEntry? = nil) {
        self.sourceID = sourceID
        self.id = id
        self.title = title
        self.kind = kind ?? entry?.kind
        self.posterURL = posterURL
        self.posterFallbackURLs = posterFallbackURLs
        self.largePosterURL = largePosterURL
        self.score = score
        self.subtitle = subtitle
        self.entry = entry
    }
}

public struct FilmHomeSection: Equatable, Sendable {
    public let id: String
    public let title: String
    public let items: [FilmItem]
    public let cache: FilmMetadataCache?

    public init(id: String, title: String, items: [FilmItem], cache: FilmMetadataCache? = nil) {
        self.id = id
        self.title = title
        self.items = items
        self.cache = cache
    }
}

public struct FilmDetail: Equatable, Sendable {
    public let item: FilmItem
    public let backdropURL: URL?
    public let title: String
    public let logoURL: URL?
    public let summary: String
    public let releaseDate: String?
    public let seasonCount: Int?
    public let episodeCount: Int?
    public let cast: [FilmCastMember]
    public let similarItems: [FilmItem]

    public init(item: FilmItem, backdropURL: URL? = nil, title: String? = nil,
                logoURL: URL? = nil, summary: String = "", releaseDate: String? = nil,
                seasonCount: Int? = nil, episodeCount: Int? = nil,
                cast: [FilmCastMember] = [],
                similarItems: [FilmItem] = []) {
        self.item = item
        self.backdropURL = backdropURL
        self.title = title ?? item.title
        self.logoURL = logoURL
        self.summary = summary
        self.releaseDate = releaseDate
        self.seasonCount = seasonCount
        self.episodeCount = episodeCount
        self.cast = cast
        self.similarItems = similarItems
    }
}

public struct FilmEpisode: Equatable, Sendable {
    public let id: String
    public let title: String
    public let number: Int?
    public let summary: String
    public let artworkURL: URL?
    public let releaseDate: String?
    public let duration: String?

    public init(id: String, title: String, number: Int? = nil, summary: String = "",
                artworkURL: URL? = nil, releaseDate: String? = nil, duration: String? = nil) {
        self.id = id
        self.title = title
        self.number = number
        self.summary = summary
        self.artworkURL = artworkURL
        self.releaseDate = releaseDate
        self.duration = duration
    }
}

public struct FilmCastMember: Equatable, Sendable {
    public let id: String
    public let name: String
    public let role: String
    public let portraitURL: URL?

    public init(id: String, name: String, role: String = "", portraitURL: URL? = nil) {
        self.id = id
        self.name = name
        self.role = role
        self.portraitURL = portraitURL
    }
}

public enum FilmHomeError: Error, Equatable, Sendable, LocalizedError, CancellationErrorRepresentable {
    public var isCancellationError: Bool {
        switch self {
        case .runtime("CANCELLED"): return true
        default: return false
        }
    }
    case network
    case timeout
    case invalidRequest
    case invalidResponse
    case runtimeUnavailable
    case runtimeClosed
    case runtimeConnectionFailed(Int)
    case runtimeLaunchFailed(String)
    case upstream(statusCode: Int)
    case runtime(code: String)

    public var errorDescription: String? {
        switch self {
        case .network: return "影视数据网络连接失败"
        case .timeout: return "影视数据请求超时"
        case .invalidRequest: return "影视数据请求参数无效"
        case .invalidResponse: return "影视数据格式无效"
        case .runtimeUnavailable: return "本地运行器尚未就绪"
        case .runtimeClosed: return "本地运行器已关闭"
        case .runtimeConnectionFailed(let code): return "本地运行器连接中断（错误码 \(code)）"
        case .runtimeLaunchFailed(let message): return message.isEmpty ? "本地运行器启动失败" : message
        case .upstream(let statusCode): return "影视数据源返回错误（HTTP \(statusCode)）"
        case .runtime(let code):
            switch code {
            case "TIMEOUT": return "影视数据请求超时"
            case "CLOSED", "HOST_CLOSED": return "本地运行器已关闭"
            case "NETWORK_ERROR": return "影视数据网络连接失败"
            case "UPSTREAM_HTTP", "UPSTREAM_ERROR": return "影视上游服务请求失败"
            case "UPSTREAM_FORMAT", "INVALID_RESPONSE": return "影视数据格式无效"
            case "NOT_CONFIGURED": return "尚未完成数据源配置"
            case "AUTH_FAILED": return "数据源认证失败，请检查凭据"
            case "WEB_INTERACTION_REQUIRED": return "需要完成网页验证，请在数据源设置中检查 Cookie 或代理后重试"
            default: return FilmPlaybackError.knownMessage(for: code) ?? "影视数据加载失败"
            }
        }
    }

    static func from(_ error: Error) -> FilmHomeError {
        if error is CancellationError { return .runtime(code: "CANCELLED") }
        if let error = error as? FilmHomeError { return error }
        if let error = error as? RuntimeHTTPError {
            switch error {
            case .timeout: return .timeout
            case .closed: return .runtimeClosed
            case .connectionFailed(let code): return .runtimeConnectionFailed(code)
            case .invalidRequest: return .invalidRequest
            case .invalidResponse: return .invalidResponse
            case .remote(let code): return .runtime(code: code)
            case .cancelled: return .runtime(code: "CANCELLED")
            }
        }
        if let error = error as? RuntimeLaunchError {
            return .runtimeLaunchFailed(error.localizedDescription)
        }
        if (error as? URLError)?.code == .timedOut { return .timeout }
        return .network
    }
}

public struct FilmMetadataCache: Equatable, Sendable {
    public enum Status: String, Sendable {
        case fresh, stale
    }

    public let status: Status
    public let errorCode: String?
    public let components: RuntimeObject

    init(value: RuntimeValue) {
        let fields = value.filmObject
        let components = fields?["components"]?.filmObject
        // Unrecognized cache evidence must not grant fresh-only actions.
        status = fields?["status"] == .string("fresh") && components != nil ? .fresh : .stale
        self.components = components ?? [:]
        errorCode = fields?["error"]?.filmObject?["code"]?.filmText
    }
}
