import Foundation
import MeowRuntime
import MeowContracts

public enum NovelError: Error, Equatable, Sendable, LocalizedError, CancellationErrorRepresentable {
    public var isCancellationError: Bool {
        switch self {
        case .ruleExecution("CANCELLED"): return true
        default: return false
        }
    }
    static func isCancelled(_ error: Error) -> Bool {
        error is CancellationError || (error as? any CancellationErrorRepresentable)?.isCancellationError == true ||
            (error as? URLError)?.code == .cancelled
    }
    case closed, runtimeClosed, runtimeConnectionFailed(Int), runtimeLaunchFailed(String), invalidResponse, corruptStorage, noSource, noChapter, emptyContent, differentBook, imageReleaseFailed, invalidInput(String), invalidRule([String]), importFailures([String]), ruleExecution(String)
    public var errorDescription: String? {
        switch self {
        case .closed: return "小说会话已关闭"
        case .runtimeClosed: return "本地运行器已关闭"
        case .runtimeConnectionFailed(let code): return "本地运行器连接中断（错误码 \(code)）"
        case .runtimeLaunchFailed(let message): return message.isEmpty ? "本地运行器启动失败" : message
        case .invalidResponse: return "书源返回的数据无效"
        case .corruptStorage: return "小说本地数据损坏，原文件已保留"
        case .noSource: return "没有可用书源"
        case .noChapter: return "未获取到章节目录"
        case .emptyContent: return "未获取到有效正文内容"
        case .differentBook: return "候选书籍的书名或作者不匹配"
        case .imageReleaseFailed: return "书源图片资源释放失败"
        case .invalidInput(let message): return message.isEmpty ? "输入参数无效" : message
        case .invalidRule(let errors): return errors.joined(separator: "\n")
        case .importFailures(let errors): return errors.joined(separator: "\n")
        case .ruleExecution(let code): return code == "TIMEOUT" ? "小说规则执行超时" : "小说规则执行失败（\(code)）"
        }
    }
    public static func describe(_ error: Error) -> String {
        if let error = error as? NovelError { return error.localizedDescription }
        if let error = error as? URLError {
            if error.code == .timedOut { return "请求超时（TIMEOUT）" }
            return "网络连接失败（URLError \(error.code.rawValue)）"
        }
        if let error = error as? RuntimeHTTPError {
            switch error {
            case .timeout: return "请求超时（TIMEOUT）"
            case .connectionFailed(let code): return "网络连接失败（连接错误 \(code)）"
            case .remote(let code):
                switch code {
                case "TIMEOUT": return "请求超时（TIMEOUT）"
                case "NETWORK_ERROR": return "网络连接失败（NETWORK_ERROR）"
                case "HTTP_ERROR": return "HTTP 请求失败（HTTP_ERROR）"
                case "WEB_INTERACTION_REQUIRED": return "书源需要网页验证（WEB_INTERACTION_REQUIRED）"
                case "INVALID_RESPONSE": return "书源返回的数据无效（INVALID_RESPONSE）"
                case "UNSUPPORTED_RULE": return "书源规则不受支持（UNSUPPORTED_RULE）"
                case "UNSUPPORTED_ACTION": return "书源操作不受支持（UNSUPPORTED_ACTION）"
                case "UNSUPPORTED_PROTOCOL": return "书源协议不受支持（UNSUPPORTED_PROTOCOL）"
                case "SOURCE_DISABLED": return "书源已停用（SOURCE_DISABLED）"
                case "SOURCE_NOT_FOUND": return "未找到书源（SOURCE_NOT_FOUND）"
                case "STALE_SOURCE": return "书源已更新（STALE_SOURCE）"
                case "LIMIT": return "请求次数受限（LIMIT）"
                case "SOURCE_FAILURE": return "书源请求失败（SOURCE_FAILURE）"
                default: return "书源请求失败（\(code)）"
                }
            default: return error.localizedDescription
            }
        }
        return error.localizedDescription
    }
}

public struct NovelSource: Codable, Equatable, Sendable, Identifiable {
    public var installationId: String
    public var revision: Int
    public var name: String
    public var sourceUrl: String
    public var group: String
    public var order: Double
    public var enabled: Bool
    public var enabledExplore: Bool
    public var enabledSearch: Bool
    public var `protocol`: String
    public var actions: [String]
    public var errorCode: String?
    public var weight: Double?
    public var lastUpdateTime: Double?
    public var respondTime: Double?
    public var hasExplore: Bool?
    public var hasSearch: Bool?
    public var detection: NovelSourceDetection?
    public var id: String { installationId }
    public var isSearchable: Bool { enabled && enabledSearch && actions.contains("search") }
}

extension NovelSource {
    private enum CodingKeys: String, CodingKey {
        case installationId, revision, name, sourceUrl, group, order, enabled, enabledExplore, enabledSearch
        case `protocol`, actions, errorCode, weight, lastUpdateTime, respondTime, hasExplore, hasSearch, detection
    }
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(installationId: try fields.decode(String.self, forKey: .installationId),
            revision: try fields.decode(Int.self, forKey: .revision),
            name: try fields.decode(String.self, forKey: .name),
            sourceUrl: try fields.decode(String.self, forKey: .sourceUrl),
            group: try fields.decode(String.self, forKey: .group),
            order: try fields.decode(Double.self, forKey: .order),
            enabled: try fields.decode(Bool.self, forKey: .enabled),
            enabledExplore: try fields.decode(Bool.self, forKey: .enabledExplore),
            enabledSearch: try fields.decode(Bool.self, forKey: .enabledSearch),
            protocol: try fields.decode(String.self, forKey: .protocol),
            actions: try fields.decode([String].self, forKey: .actions),
            errorCode: try fields.decodeIfPresent(String.self, forKey: .errorCode),
            weight: try fields.decodeIfPresent(Double.self, forKey: .weight),
            lastUpdateTime: try fields.decodeIfPresent(Double.self, forKey: .lastUpdateTime),
            respondTime: try fields.decodeIfPresent(Double.self, forKey: .respondTime),
            hasExplore: try fields.decodeIfPresent(Bool.self, forKey: .hasExplore),
            hasSearch: try fields.decodeIfPresent(Bool.self, forKey: .hasSearch),
            detection: try fields.decodeIfPresent(NovelSourceDetection.self, forKey: .detection))
    }
}


public struct NovelSourceProbeStep: Codable, Equatable, Sendable {
    public let operation: String
    public let state: String
    public let error: String?
    public init(operation: String, state: String, error: String? = nil) { self.operation = operation; self.state = state; self.error = error }
}

public struct NovelSourceDetection: Codable, Equatable, Sendable {
    public let result: String
    public let checkedAt: Int64
    public let steps: [NovelSourceProbeStep]
    public init(result: String, checkedAt: Int64, steps: [NovelSourceProbeStep]) { self.result = result; self.checkedAt = checkedAt; self.steps = steps }
}

/// Runtime locators remain separate from the local UUID. Metadata enrichment or
/// source switching never changes a saved book's identity.
public struct NovelBook: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var installationId: String
    public var bookUrl: String
    public var name: String
    public var author: String
    public var tocUrl: String
    public var coverUrl: String
    public var intro: String
    public var latestChapterTitle: String
    private var business = NovelBusinessFields()
    public var wordCount: String? { business.fields["wordCount"]?.string }
    public var variable: RuntimeValue {
        get { business.fields["variable"] ?? .null }
        set { business.fields["variable"] = newValue }
    }
    var storedExtensions: RuntimeObject {
        get {
            var fields = business.fields
            for key in ["id", "installationId", "bookUrl", "name", "author", "tocUrl", "coverUrl",
                        "intro", "latestChapterTitle"] { fields[key] = nil }
            return fields
        }
        set { business.fields = newValue }
    }
    public init(id: String = UUID().uuidString.lowercased(), installationId: String, bookUrl: String,
                name: String, author: String = "", tocUrl: String = "", coverUrl: String = "",
                intro: String = "", latestChapterTitle: String = "", variable: RuntimeValue = .null) {
        self.id = id; self.installationId = installationId; self.bookUrl = bookUrl
        self.name = name; self.author = author; self.tocUrl = tocUrl; self.coverUrl = coverUrl
        self.intro = intro; self.latestChapterTitle = latestChapterTitle; self.variable = variable
    }
    var wire: RuntimeValue {
        var fields = business.fields
        for (key, value) in RuntimeObject(["installationId": .string(installationId), "bookUrl": .string(bookUrl),
            "name": .string(name), "author": .string(author), "tocUrl": .string(tocUrl), "coverUrl": .string(coverUrl),
            "intro": .string(intro), "latestChapterTitle": .string(latestChapterTitle), "variable": variable]) { fields[key] = value }
        return .object(fields)
    }
    static func parse(_ value: RuntimeValue, source: NovelSource, id: String? = nil, fallback: NovelBook? = nil) throws -> NovelBook {
        guard case .object(let incoming) = value else { throw NovelError.invalidResponse }
        var fields = RuntimeObject()
        if let fallback, case .object(let previous) = fallback.wire { fields = previous }
        for (key, value) in incoming { fields[key] = value }
        let value = RuntimeValue.object(fields)
        guard let url = value["bookUrl"].string, !url.isEmpty else { throw NovelError.invalidResponse }
        let rawToc = value["tocUrl"].string ?? ""
        let tocUrl = rawToc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? url : rawToc
        var book = NovelBook(id: id ?? source.id + ":" + url, installationId: source.id, bookUrl: url,
            name: value["name"].string ?? "", author: value["author"].string ?? "",
            tocUrl: tocUrl, coverUrl: value["coverUrl"].string ?? "",
            intro: value["intro"].string ?? "", latestChapterTitle: value["latestChapterTitle"].string ?? "")
        book.business.fields = fields
        return book
    }
}

public struct NovelReaderOpenRequest: Sendable {
    public let book: NovelBook
    public let fallbackCoverBook: NovelBook?
    public init(book: NovelBook, fallbackCoverBook: NovelBook? = nil) {
        self.book = book
        self.fallbackCoverBook = fallbackCoverBook
    }
}

public struct NovelSearchBook: Equatable, Sendable, Identifiable {
    public var book: NovelBook
    public var candidates: [NovelBook]
    public var groupKey: String
    public var id: String { groupKey }
}
public struct NovelChapter: Codable, Equatable, Sendable {
    public var name: String
    public var chapterUrl: String
    public var index: Int
    public var isPay: Bool
    public var isVip: Bool
    public var isVolume: Bool
    private var business = NovelBusinessFields()
    public var variable: RuntimeValue {
        get { business.fields["variable"] ?? .null }
        set { business.fields["variable"] = newValue }
    }
    public init(name: String, chapterUrl: String, index: Int, isPay: Bool = false, isVip: Bool = false, isVolume: Bool = false, variable: RuntimeValue = .null) {
        self.name = name; self.chapterUrl = chapterUrl; self.index = index
        self.isPay = isPay; self.isVip = isVip; self.isVolume = isVolume; self.variable = variable
    }
    var wire: RuntimeValue {
        var fields = business.fields
        for (key, value) in RuntimeObject(["name": .string(name), "chapterUrl": .string(chapterUrl),
            "index": .number(Double(index)), "isPay": .bool(isPay), "isVip": .bool(isVip), "isVolume": .bool(isVolume), "variable": variable]) { fields[key] = value }
        return .object(fields)
    }
    static func parse(_ value: RuntimeValue, index: Int, fallback: NovelChapter? = nil) throws -> NovelChapter {
        guard case .object(let incoming) = value else { throw NovelError.invalidResponse }
        var fields = RuntimeObject()
        if let fallback, case .object(let previous) = fallback.wire { fields = previous }
        for (key, value) in incoming { fields[key] = value }
        let value = RuntimeValue.object(fields)
        let freshURL = incoming["chapterUrl"]?.string
        let url: String
        if let freshURL, !freshURL.isEmpty { url = freshURL }
        else if let fallbackURL = fallback?.chapterUrl { url = fallbackURL }
        else if let parsedURL = value["chapterUrl"].string { url = parsedURL }
        else { throw NovelError.invalidResponse }
        var chapter = NovelChapter(name: value["name"].string ?? fallback?.name ?? "", chapterUrl: url, index: index,
            isPay: value["isPay"].bool ?? fallback?.isPay ?? false, isVip: value["isVip"].bool ?? fallback?.isVip ?? false,
            isVolume: value["isVolume"].bool ?? fallback?.isVolume ?? false)
        chapter.business.fields = fields
        return chapter
    }
}

/// Business data returned by info/toc is not a source installation. Keep all
/// rule-visible fields (including nulls) through local persistence and the next
/// content/pay invocation instead of projecting them into a second lossy DTO.
private struct NovelBusinessFields: Codable, Equatable, Sendable {
    var fields = RuntimeObject()
    init() {}
    init(from decoder: Decoder) throws {
        let bytes = try decoder.singleValueContainer().decode(Data.self)
        guard case .object(let fields) = try RuntimeJSON.decode(bytes) else { throw NovelError.invalidResponse }
        self.fields = fields
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(RuntimeJSON.encode(.object(fields)))
    }
}
public struct NovelBlock: Codable, Equatable, Sendable {
    public var type: String
    public var text: String?
    public var src: String?
    public var alt: String?
    public init(text: String) { type = "text"; self.text = text }
    public init(src: String, alt: String = "") { type = "image"; self.src = src; self.alt = alt }
    private enum CodingKeys: String, CodingKey { case type, text, src, alt }
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(String.self, forKey: .type) {
        case "text": self.init(text: try fields.decode(String.self, forKey: .text))
        case "image":
            let src = try fields.decode(String.self, forKey: .src)
            guard !src.isEmpty else { throw NovelError.invalidResponse }
            self.init(src: src, alt: try fields.decodeIfPresent(String.self, forKey: .alt) ?? "")
        default: throw NovelError.invalidResponse
        }
    }
}
public struct NovelContent: Codable, Equatable, Sendable {
    public var title: String
    public var blocks: [NovelBlock]
    public var imageStyle: String
    public init(title: String, blocks: [NovelBlock], imageStyle: String = "") {
        self.title = title; self.blocks = blocks; self.imageStyle = imageStyle
    }
    public var hasValidContent: Bool {
        blocks.contains { block in
            (block.type == "image" && !(block.src ?? "").isEmpty) ||
                (block.type == "text" && !(block.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}
public struct NovelAnchor: Codable, Equatable, Sendable {
    public var chapterUrl: String
    public var chapterTitle: String
    public var chapterIndex: Int
    public var blockIndex: Int
    public var utf16Offset: Int
    public var ratio: Double
    public var sublineRatio: Double = 0
    public var inTitleZone: Bool = false
    public init(chapterUrl: String, chapterTitle: String, chapterIndex: Int, blockIndex: Int = 0,
                utf16Offset: Int = 0, ratio: Double = 0, sublineRatio: Double = 0, inTitleZone: Bool = false) {
        self.sublineRatio = sublineRatio; self.inTitleZone = inTitleZone
        self.chapterUrl = chapterUrl; self.chapterTitle = chapterTitle; self.chapterIndex = chapterIndex
        self.blockIndex = blockIndex; self.utf16Offset = utf16Offset; self.ratio = ratio
    }
}
public struct NovelPreferences: Codable, Equatable, Sendable {
    public var autoSwitchSource: Bool = true
    public var searchConcurrency: Int = 64
    public var autoSwitchConcurrency: Int = 10
    public init() {}
}

public struct NovelSearchPurifyRule: Codable, Equatable, Sendable, Identifiable {
    public var id = UUID().uuidString.lowercased()
    public var name = ""
    public var pattern = ""
    public var replacement = ""
    public var isRegex = true
    public var isEnabled = true
    public var order = 0
    public init() {}
}

public struct NovelSearchCard: Equatable, Sendable, Identifiable {
    public var displayKey: String
    public var title: String
    public var author: String
    public var poster: String
    public var badge: String
    public var subtitle: String
    public var sourceCount: Int
    public var primaryBook: NovelBook
    public var candidates: [NovelBook]
    public var id: String { displayKey }
}

public struct NovelRule: Codable, Equatable, Sendable, Identifiable {
    public var id: String = UUID().uuidString.lowercased()
    public var name = ""
    public var group = ""
    public var isEnabled = true
    public var order: Int = 0
    public var timeoutMillisecond: Int = 3000
    public var pattern = ""
    public var replacement = ""
    public var isRegex = true
    public var scope = ""
    public var excludeScope = ""
    public var scopeTitle = false
    public var scopeContent = true
    public init() {}
    private enum CodingKeys: String, CodingKey {
        case id, name, group, isEnabled, order, timeoutMillisecond, pattern, replacement, isRegex, scope, excludeScope, scopeTitle, scopeContent
    }
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if fields.contains(.id), try !fields.decodeNil(forKey: .id) {
            do {
                id = try fields.decode(String.self, forKey: .id)
            } catch DecodingError.typeMismatch {
                id = String(try fields.decode(Int64.self, forKey: .id))
            }
        }
        name = try fields.decodeIfPresent(String.self, forKey: .name) ?? ""
        group = try fields.decodeIfPresent(String.self, forKey: .group) ?? ""
        isEnabled = try fields.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        order = try fields.decodeIfPresent(Int.self, forKey: .order) ?? 0
        timeoutMillisecond = try fields.decodeIfPresent(Int.self, forKey: .timeoutMillisecond) ?? 3000
        pattern = try fields.decode(String.self, forKey: .pattern)
        replacement = try fields.decodeIfPresent(String.self, forKey: .replacement) ?? ""
        isRegex = try fields.decodeIfPresent(Bool.self, forKey: .isRegex) ?? true
        scope = try fields.decodeIfPresent(String.self, forKey: .scope) ?? ""
        excludeScope = try fields.decodeIfPresent(String.self, forKey: .excludeScope) ?? ""
        scopeTitle = try fields.decodeIfPresent(Bool.self, forKey: .scopeTitle) ?? false
        scopeContent = try fields.decodeIfPresent(Bool.self, forKey: .scopeContent) ?? true
    }
}
public enum NovelReadingMode: String, Codable, CaseIterable, Sendable {
    case cover, slide, instant, scroll
    public var title: String { switch self { case .cover: return "覆盖"; case .slide: return "平移"; case .instant: return "无动画"; case .scroll: return "上下滚动" } }
}
public enum NovelAutoReadMode: String, Codable, CaseIterable, Sendable {
    case paged, scroll
}

public enum NovelClickAreaMode: String, Codable, CaseIterable, Sendable {
    case threeZone = "three-zone", nineGrid = "nine-grid"
}

public enum NovelClickZoneAction: String, Codable, CaseIterable, Sendable {
    case none, menu, prev, next
}

public struct NovelReadingSettings: Codable, Equatable, Sendable {
    public var mode: NovelReadingMode = .slide
    public var fontSize: Double = 20
    public var fontWeight: Int = 400
    public var brightness: Int = 100
    public var bodyColor: String = ""
    public var popupColor: String = ""
    public var topMargin: Double = 8
    public var bottomMargin: Double = 8
    public var animateDurationMs: Int = 220
    public var autoReadMode: NovelAutoReadMode = .scroll
    public var clickAreaMode: NovelClickAreaMode = .threeZone
    public var threeZoneActions: [NovelClickZoneAction] = [.prev, .menu, .next]
    public var nineGridActions: [NovelClickZoneAction] = [.prev, .prev, .next, .prev, .menu, .next, .prev, .next, .next]
    public var fontName: String = ""
    /// Line-height multiplier shared with the Windows reader.
    public var lineSpacing: Double = 1.75
    public var paragraphSpacing: Double = 14
    public var margin: Double = 20
    public var contentWidth: Double = 680
    public var conversion: String = "none"
    public var theme: Int = 0
    public var foreground: String = ""
    public var background: String = ""
    public var backgroundImage: Data?
    public var automaticSpeed: Double = 4
    public init() {}
    public static let themes: [NovelReaderThemePreset] = [
        .init(name: "默认", stage: "#F7F4ED", paper: "#F7F2E8", popup: "#F7F2E8", foreground: "#292724"),
        .init(name: "米白", stage: "#EEDDBB", paper: "#EEDDBB", popup: "#EEDDBB", foreground: "#403322"),
        .init(name: "浅绿", stage: "#DCE8D5", paper: "#DCE8D5", popup: "#DCE8D5", foreground: "#25342B"),
        .init(name: "浅蓝", stage: "#DCE6EB", paper: "#DCE6EB", popup: "#DCE6EB", foreground: "#293B49"),
        .init(name: "浅粉", stage: "#F1DFDE", paper: "#F1DFDE", popup: "#F1DFDE", foreground: "#4C3339"),
        .init(name: "浅灰", stage: "#E3E3E3", paper: "#E3E3E3", popup: "#E3E3E3", foreground: "#333333"),
        .init(name: "夜间", stage: "#26282B", paper: "#101113", popup: "#101113", foreground: "#A6AAB0", isNight: true),
        .init(name: "纯白", stage: "#FFFFFF", paper: "#EFEFEF", popup: "#EFEFEF", foreground: "#262626")
    ]
}

public struct NovelReaderThemePreset: Sendable, Equatable {
    public let name: String
    public let stage: String
    public let paper: String
    public let popup: String
    public let foreground: String
    public let isNight: Bool
    public init(name: String, stage: String, paper: String, popup: String, foreground: String, isNight: Bool = false) {
        self.name = name; self.stage = stage; self.paper = paper; self.popup = popup; self.foreground = foreground; self.isNight = isNight
    }
    // Kept as source-compatible aliases for storage/import code; the reader uses stage/paper explicitly.
    public var background: String { paper }
}

extension RuntimeValue {
    subscript(_ key: String) -> RuntimeValue { if case .object(let fields) = self { return fields[key] ?? .null }; return .null }
    var string: String? { if case .string(let value) = self { return value }; return nil }
    var array: [RuntimeValue]? { if case .array(let value) = self { return value }; return nil }
    var bool: Bool? { if case .bool(let value) = self { return value }; return nil }
    var number: Double? { if case .number(let value) = self { return value }; return nil }
    static func encoding<T: Encodable>(_ value: T) throws -> RuntimeValue { try RuntimeJSON.decode(JSONEncoder().encode(value)) }
    func decoding<T: Decodable>(_ type: T.Type) throws -> T { try JSONDecoder().decode(type, from: RuntimeJSON.encode(self)) }
}
