import Foundation
import MeowContracts

enum FilmCatConfigSiteClassifier {
    private static let strong: Set<String> = ["baseset", "base_set", "base-set", "wexconfig", "wex_config", "wex-config", "configcenter", "config_center", "config-center", "siteconfig", "site_config", "site-config"]
    private static let generic: Set<String> = ["config", "setting", "settings", "website"]

    static func isConfigSite(siteKey: String, api: String, actions: [String]) -> Bool {
        let raw = api.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutFragment = String(raw.prefix { $0 != "?" && $0 != "#" })
        let path: String
        if withoutFragment.lowercased().hasPrefix("http://") || withoutFragment.lowercased().hasPrefix("https://") {
            path = URL(string: withoutFragment)?.path ?? ""
        } else { path = withoutFragment }
        let segments = path.split(separator: "/").map { $0.lowercased() }
        let apiSlug: String
        if segments.count >= 2 && (segments[0] == "spider" || segments[0] == "api") { apiSlug = segments[1] }
        else if segments.count == 1 || (segments.count == 2 && !segments[1].isEmpty && segments[1].allSatisfy(\.isASCII) && segments[1].allSatisfy(\.isNumber)) { apiSlug = segments.first ?? "" }
        else { apiSlug = "" }
        var keySlug = siteKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["nodejs", "node", "cat", "catvod", "csp", "js", "py", "spider"] {
            guard keySlug.hasPrefix(prefix) else { continue }
            let suffix = keySlug.dropFirst(prefix.count)
            guard suffix.first == "_" || suffix.first == "-" else { continue }
            keySlug = String(suffix.drop(while: { $0 == "_" || $0 == "-" }))
            break
        }
        if strong.contains(apiSlug) || strong.contains(keySlug) { return true }
        return (generic.contains(apiSlug) || generic.contains(keySlug)) && !actions.contains("play") && !actions.contains("search")
    }

    static func validatedManagementURL(_ raw: String?) -> URL? {
        guard let raw, !raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }),
              let url = URL(string: raw), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host == "127.0.0.1", let port = url.port, (1...65535).contains(port) else { return nil }
        return url
    }
}

public struct FilmSourceKey: Codable, Hashable, Sendable {
    public let installationId: String
    public let siteKey: String
    public init(installationId: String, siteKey: String) {
        self.installationId = installationId; self.siteKey = siteKey
    }

    // Cat identities use exact protocol strings, not Unicode canonical equivalence.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.installationId.utf8.elementsEqual(rhs.installationId.utf8) &&
            lhs.siteKey.utf8.elementsEqual(rhs.siteKey.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(installationId.utf8.count)
        for byte in installationId.utf8 { hasher.combine(byte) }
        hasher.combine(siteKey.utf8.count)
        for byte in siteKey.utf8 { hasher.combine(byte) }
    }

    static func ordered(_ lhs: Self, _ rhs: Self) -> Bool {
        if !lhs.installationId.utf8.elementsEqual(rhs.installationId.utf8) {
            return lhs.installationId.utf8.lexicographicallyPrecedes(rhs.installationId.utf8)
        }
        return lhs.siteKey.utf8.lexicographicallyPrecedes(rhs.siteKey.utf8)
    }
}

public struct FilmSourceSite: Codable, Equatable, Sendable {
    public let key: String
    public let name: String
    public let api: String
    public let actions: [String]
    public let methods: [String: String]
    public init(key: String, name: String, api: String, actions: [String], methods: [String: String]) {
        self.key = key; self.name = name; self.api = api; self.actions = actions; self.methods = methods
    }

    public var isConfigSite: Bool { FilmCatConfigSiteClassifier.isConfigSite(siteKey: key, api: api, actions: actions) }

    func identity(installationId: String) -> FilmSourceKey {
        FilmSourceKey(installationId: installationId, siteKey: key)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key.utf8.elementsEqual(rhs.key.utf8) && lhs.name == rhs.name && lhs.api == rhs.api &&
            lhs.actions == rhs.actions && lhs.methods == rhs.methods
    }
}

public struct FilmCatSource: Codable, Equatable, Sendable {
    public let installationId: String
    public var name: String
    public let sourceType: String
    public let sourceUrl: String?
    public let enabled: Bool
    public let importedAt: Int64?
    public let updatedAt: Int64?
    public let updateState: String
    public let updateError: String?
    public var generation: Int64
    public var state: String
    public let sourceHash: String?
    public var error: String?
    public var sites: [FilmSourceSite]
    public let inputRevision: Int64
    public init(installationId: String, name: String, sourceType: String, sourceUrl: String? = nil,
                enabled: Bool = true, importedAt: Int64? = nil, updatedAt: Int64? = nil,
                updateState: String = "idle", updateError: String? = nil, generation: Int64 = 0,
                state: String = "stopped", sourceHash: String? = nil, error: String? = nil,
                sites: [FilmSourceSite] = [], inputRevision: Int64 = 0, managementUrl: String? = nil) {
        self.installationId = installationId; self.name = name; self.sourceType = sourceType
        self.sourceUrl = sourceUrl; self.enabled = enabled; self.importedAt = importedAt
        self.updatedAt = updatedAt; self.updateState = updateState; self.updateError = updateError
        self.generation = generation; self.state = state; self.sourceHash = sourceHash
        self.error = error; self.sites = sites; self.inputRevision = inputRevision; self.managementUrl = managementUrl
    }
    public var managementUrl: String?
    public var validatedManagementURL: URL? { FilmCatConfigSiteClassifier.validatedManagementURL(managementUrl) }
    public var canConfigure: Bool { enabled && state == "ready" && generation > 0 && validatedManagementURL != nil }
    public var modifiedAt: Int64? { updatedAt ?? importedAt }
    public var canRestart: Bool { enabled }
    public var canDetect: Bool { enabled && state == "ready" && generation > 0 }
}

public struct FilmVideoOptions: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var homeVisible: Bool
    public var searchEnabled: Bool
    public var aggregateImages: Bool
    public init(enabled: Bool = true, homeVisible: Bool = true,
                searchEnabled: Bool = true, aggregateImages: Bool = false) {
        self.enabled = enabled; self.homeVisible = homeVisible
        self.searchEnabled = searchEnabled; self.aggregateImages = aggregateImages
    }
}

public struct FilmSourceProbeStep: Codable, Equatable, Sendable {
    public let operation: String
    public let state: String
    public let error: String?
    public init(_ operation: String, _ state: String, _ error: String? = nil) {
        self.operation = operation; self.state = state; self.error = error
    }

    public static func localizedOperationTitle(_ op: String) -> String {
        switch op {
        case "home": return "首页"
        case "category": return "分类"
        case "search": return "搜索"
        case "detail": return "详情"
        case "play": return "播放"
        default: return "检测"
        }
    }
}

public struct FilmSourceDetection: Codable, Equatable, Sendable {
    public let result: String
    public let checkedAt: Int64
    public let playbackResolved: Bool
    public let steps: [FilmSourceProbeStep]
    public init(result: String, checkedAt: Int64, playbackResolved: Bool, steps: [FilmSourceProbeStep]) {
        self.result = result; self.checkedAt = checkedAt; self.playbackResolved = playbackResolved; self.steps = steps
    }
    public var error: String? {
        let text = steps.compactMap { step in
            step.error.map { "\(FilmSourceProbeStep.localizedOperationTitle(step.operation))：\(FilmSourceError.localizedMessage(for: $0))" }
        }.joined(separator: "  ")
        return text.isEmpty ? nil : text
    }
}

public struct FilmVideoSource: Codable, Equatable, Sendable {
    public static let builtinDoubanKey = FilmSourceKey(installationId: "builtin", siteKey: "douban")
    public var isBuiltin: Bool { key == Self.builtinDoubanKey }
    public var isConfigSite: Bool { !isBuiltin && FilmCatConfigSiteClassifier.isConfigSite(siteKey: key.siteKey, api: api, actions: actions) }

    public static func builtinDouban() -> Self {
        .init(key: builtinDoubanKey, name: "豆瓣首页", api: "builtin:douban",
              actions: ["home", "category"], methods: [:], options: .init(searchEnabled: false))
    }

    public let key: FilmSourceKey
    public var name: String
    public var api: String
    public var actions: [String]
    public var methods: [String: String]
    public var options: FilmVideoOptions
    public var order: Int
    public var detection: FilmSourceDetection?
    public init(key: FilmSourceKey, name: String, api: String, actions: [String], methods: [String: String],
                options: FilmVideoOptions = .init(), order: Int = 0, detection: FilmSourceDetection? = nil) {
        self.key = key; self.name = name; self.api = api; self.actions = actions; self.methods = methods
        self.options = options; self.order = order; self.detection = detection
    }
}

public struct FilmSourceSnapshot: Equatable, Sendable {
    public let cats: [FilmCatSource]
    public let videos: [FilmVideoSource]
    public let runtimeError: String?
    /// Home source menu presentation keeps the directory's order and exact source identities.
    public var homeVideos: [FilmVideoSource] {
        videos.filter { $0.options.enabled && $0.options.homeVisible }
    }
    public init(cats: [FilmCatSource] = [], videos: [FilmVideoSource] = [], runtimeError: String? = nil) {
        self.cats = cats; self.videos = videos; self.runtimeError = runtimeError
    }
}

public struct FilmSourceError: Error, Equatable, Sendable, LocalizedError, CancellationErrorRepresentable {
    public let code: String
    public let message: String
    public init(code: String, message: String? = nil) { self.code = code; self.message = message ?? code }
    public var errorDescription: String? { message != code ? message : Self.localizedMessage(for: code) }
    public var isCancellationError: Bool { code == "CANCELLED" }
    public static func localizedMessage(for code: String) -> String {
        let messages = [
            "CANCELLED": "操作已取消", "TIMEOUT": "请求超时，请重试", "HOST_CLOSED": "本地运行器已关闭",
            "HOST_UNAVAILABLE": "本地运行器不可用", "RUNTIME_CONNECTION_FAILED": "本地运行器连接中断",
            "RUNTIME_LAUNCH_FAILED": "本地运行器启动失败", "CLOSED": "本地运行器已关闭", "SHUTTING_DOWN": "正在关闭",
            "BUSY": "操作尚未完成", "DISABLED": "功能已停用", "NOT_FOUND": "请求的内容不存在",
            "NOT_READY": "来源尚未就绪", "INVALID_ARGUMENT": "请求参数无效", "INVALID_REQUEST": "请求参数无效",
            "INVALID_RESPONSE": "返回数据格式错误", "INVALID_SOURCE": "数据源无效", "INVALID_DOCUMENT": "配置文件格式无效",
            "RECOVERING": "运行器正在恢复",
            "STORAGE_ERROR": "本地存储读写失败，请重试", "STORAGE_CONFLICT": "本地存储读写失败，请重试",
            "AUTH_FAILED": "网盘账号认证失败或已失效",
            "SHARE_EXPIRED": "分享已取消或已过期", "SHARE_NOT_FOUND": "分享不存在或文件已删除", "SHARE_PASSWORD_REQUIRED": "该分享需要提取码",
            "SHARE_PASSWORD_INVALID": "提取码错误", "PERMISSION_DENIED": "没有访问该分享的权限", "CHALLENGE_REQUIRED": "网盘需要完成安全验证",
            "AUTH_REQUIRED": "请先登录对应网盘账号", "RATE_LIMITED": "网盘请求过于频繁",
            "NOT_CONFIGURED": "网盘账号尚未配置", "UNSUPPORTED_OPERATION": "网盘暂不支持该操作", "UPSTREAM_HTTP": "网盘服务请求失败",
            "UPSTREAM_FORMAT": "网盘服务返回格式错误", "UPSTREAM_ERROR": "网盘服务暂不可用",
            "STALE_ACCOUNT": "网盘账号状态已变化，请重试", "LOGIN_EXPIRED": "网盘登录已过期", "PAN_FAILURE": "网盘操作失败",
        ]
        return messages[code] ?? FilmPlaybackError.knownMessage(for: code) ?? "操作失败"
    }
    public static func localizedMessage(for error: Error) -> String {
        if let e = error as? FilmSourceError, e.message != e.code { return e.message }
        guard let e = error as? FilmSourceError else { return (error as NSError).localizedDescription }
        return localizedMessage(for: e.code)
    }
}
