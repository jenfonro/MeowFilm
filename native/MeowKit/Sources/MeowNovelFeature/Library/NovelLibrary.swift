import Foundation
import MeowJSON
import MeowDebug
import MeowStorage
import MeowRuntime
import ImageIO

public struct NovelLibraryEntry: Codable, Equatable, Sendable, Identifiable {
    public var book: NovelBook
    public var identity: String
    public var onShelf: Bool
    public var pinnedAt: Date?
    public var addedAt: Date
    public var readAt: Date?
    public var anchor: NovelAnchor?
    public var id: String { book.id }
}
public struct NovelLibrarySnapshot: Codable, Equatable, Sendable {
    public var entries: [NovelLibraryEntry] = []
    public var settings = NovelReadingSettings()
    public var rules: [NovelRule] = []
    public init() {}
}

/// Books, memberships and reading positions share one native transaction owner.
/// A position update touches only its progress row.
private enum NovelBackgroundImagePatch: Sendable {
    case unchanged
    case set(Data?)
}

private struct NovelReadingSettingsTransferPatch: Sendable {
    var mode: NovelReadingMode? = nil
    var fontSize: Double? = nil
    var fontWeight: Int? = nil
    var fontName: String? = nil
    var lineSpacing: Double? = nil
    var paragraphSpacing: Double? = nil
    var margin: Double? = nil
    var contentWidth: Double? = nil
    var conversion: String? = nil
    var theme: Int? = nil
    var foreground: String? = nil
    var background: String? = nil
    var backgroundImage: NovelBackgroundImagePatch = .unchanged
    var automaticSpeed: Double? = nil

    func apply(to settings: inout NovelReadingSettings) {
        if let mode { settings.mode = mode }
        if let fontSize { settings.fontSize = fontSize }
        if let fontWeight { settings.fontWeight = fontWeight }
        if let fontName { settings.fontName = fontName }
        if let lineSpacing { settings.lineSpacing = lineSpacing }
        if let paragraphSpacing { settings.paragraphSpacing = paragraphSpacing }
        if let margin { settings.margin = margin }
        if let contentWidth { settings.contentWidth = contentWidth }
        if let conversion { settings.conversion = conversion }
        if let theme { settings.theme = theme }
        if let foreground { settings.foreground = foreground }
        if let background { settings.background = background }
        if case .set(let image) = backgroundImage { settings.backgroundImage = image }
        if let automaticSpeed { settings.automaticSpeed = automaticSpeed }
    }
}

public actor NovelLibrary {
    private let database: SQLiteDatabase
    private var cachedRules: [NovelRule]?
    private var closed = false

    public init(database: SQLiteDatabase) { self.database = database }

    private func checkOpen() throws {
        guard !closed else { throw NovelError.closed }
    }
    public func snapshot() async throws -> NovelLibrarySnapshot {
        try checkOpen()
        let raw = try await database.snapshot { try NovelLibraryRepository.loadSnapshot($0) }
        let result = try Self.projectSnapshot(raw)
        cachedRules = result.rules
        return result
    }
    @discardableResult public func retain(_ book: NovelBook, identity: String, shelf: Bool = false) async throws -> NovelBook {
        try checkOpen()
        guard !book.installationId.isEmpty, !book.bookUrl.isEmpty else {
            throw NovelError.invalidInput("书籍数据无效")
        }
        let record = Self.makeStorageRecord(book, identity: identity, onShelf: shelf)
        let savedID = try await database.transaction { db in
            try NovelLibraryRepository.retain(record, shelf: shelf, db)
        }
        var updated = book
        updated.id = savedID
        return updated
    }
    public func setShelf(_ id: String, present: Bool) async throws {
        try checkOpen()
        try await database.transaction { db in
            try NovelLibraryRepository.setShelf(id, present: present, db)
        }
        DebugRuntime.log(.novel, sub: "shelf", event: "set", level: .debug, data: .object([
            "bookId": .string(id),
            "present": .bool(present)
        ]))
    }
    public func clearHistory() async throws {
        try checkOpen()
        try await database.transaction { db in
            try NovelLibraryRepository.clearHistory(db)
        }
        DebugRuntime.log(.novel, sub: "history", event: "clear", level: .debug)
    }
    @discardableResult
    public func record(_ book: NovelBook, identity: String, anchor: NovelAnchor) async throws -> String {
        try checkOpen()
        guard !anchor.chapterUrl.isEmpty, anchor.chapterIndex >= 0, anchor.blockIndex >= 0,
              anchor.utf16Offset >= 0, anchor.ratio.isFinite, (0...1).contains(anchor.ratio) else { throw NovelError.noChapter }
        guard !book.installationId.isEmpty, !book.bookUrl.isEmpty else {
            throw NovelError.invalidInput("书籍数据无效")
        }
        return try await database.transaction { db in
            try NovelLibraryRepository.record(Self.makeStorageRecord(book, identity: identity, onShelf: false), anchor: anchor, db)
        }
    }
    public func updateSettings(_ update: @escaping @Sendable (inout NovelReadingSettings) throws -> Void) async throws {
        try checkOpen()
        try await database.transaction { db in
            var settings = try NovelLibraryRepository.readSettings(db)
            try update(&settings)
            guard Self.validSettings(settings) else { throw NovelError.invalidInput("阅读排版设置无效") }
            try NovelLibraryRepository.saveSettings(settings, db)
        }
    }

    public func saveRules(_ rules: [NovelRule]) async throws {
        try checkOpen()
        if rules.contains(where: { $0.id.isEmpty }) { throw NovelError.invalidInput("替换规则标识不能为空") }
        if Set(rules.map(\.id)).count != rules.count { throw NovelError.invalidInput("替换规则标识重复") }
        if rules.contains(where: { $0.pattern.isEmpty }) { throw NovelError.invalidInput("替换规则不能为空") }
        if rules.contains(where: { $0.timeoutMillisecond <= 0 }) { throw NovelError.invalidInput("超时毫秒数无效") }
        let previous = cachedRules
        try await database.transaction { db in
            try NovelLibraryRepository.saveRules(rules, previous: previous, db)
        }
        cachedRules = rules
    }
    public static func find(in entries: [NovelLibraryEntry], book: NovelBook, identity: String) -> NovelLibraryEntry? {
        if let byID = entries.first(where: { $0.id == book.id }) { return byID }
        let bySource = entries.filter { $0.book.installationId == book.installationId && $0.book.bookUrl == book.bookUrl }
        if let preferred = preferredEntry(bySource) { return preferred }
        guard !identity.isEmpty else { return nil }
        let byIdentity = entries.filter { $0.identity == identity }
        return preferredEntry(byIdentity)
    }
    private static func preferredEntry(_ matches: [NovelLibraryEntry]) -> NovelLibraryEntry? {
        guard matches.count > 1 else { return matches.first }
        return matches.sorted { lhs, rhs in
            if lhs.onShelf != rhs.onShelf { return lhs.onShelf }
            let lhsRead = lhs.readAt ?? .distantPast
            let rhsRead = rhs.readAt ?? .distantPast
            if lhsRead != rhsRead { return lhsRead > rhsRead }
            if lhs.addedAt != rhs.addedAt { return lhs.addedAt > rhs.addedAt }
            return lhs.id < rhs.id
        }.first
    }

    // MARK: - Domain <-> Repository Projection

    private static func projectSnapshot(_ raw: NovelLibraryStorageSnapshot) throws -> NovelLibrarySnapshot {
        var result = NovelLibrarySnapshot()
        result.entries = try raw.entries.map(projectEntry)
        result.settings = raw.settings
        result.rules = raw.rules
        return result
    }

    private static func projectEntry(_ record: NovelBookStorageRecord) throws -> NovelLibraryEntry {
        var book = NovelBook(
            id: record.id,
            installationId: record.installationId,
            bookUrl: record.bookUrl,
            name: record.name,
            author: record.author,
            tocUrl: record.tocUrl,
            coverUrl: record.coverUrl,
            intro: record.intro,
            latestChapterTitle: record.latestChapterTitle
        )
        if let tree = record.variables {
            guard case .object(let fields) = try RuntimeValue(storageTree: tree) else {
                throw NovelError.corruptStorage
            }
            book.storedExtensions = fields
        }
        return NovelLibraryEntry(
            book: book,
            identity: record.identity,
            onShelf: record.onShelf,
            pinnedAt: record.pinnedAt,
            addedAt: record.addedAt,
            readAt: record.readAt,
            anchor: record.anchor
        )
    }

    private static func makeStorageRecord(_ book: NovelBook, identity: String, onShelf: Bool) -> NovelBookStorageRecord {
        let variables: SQLiteTreeValue? = book.storedExtensions.isEmpty
            ? nil
            : RuntimeValue.object(book.storedExtensions).storageTree
        return NovelBookStorageRecord(
            id: book.id,
            installationId: book.installationId,
            bookUrl: book.bookUrl,
            identity: identity,
            name: book.name,
            author: book.author,
            tocUrl: book.tocUrl,
            coverUrl: book.coverUrl,
            intro: book.intro,
            latestChapterTitle: book.latestChapterTitle,
            onShelf: onShelf,
            pinnedAt: nil,
            addedAt: Date(),
            readAt: nil,
            anchor: nil,
            variables: variables
        )
    }

    private static func validSettings(_ settings: NovelReadingSettings) -> Bool {
        func color(_ text: String) -> Bool {
            text.isEmpty || text.count == 7 && text.first == "#" && UInt64(text.dropFirst(), radix: 16) != nil
        }
        return settings.fontSize.isFinite && settings.fontSize > 0 &&
            (100...900).contains(settings.fontWeight) &&
            [settings.lineSpacing, settings.paragraphSpacing, settings.margin].allSatisfy({ $0.isFinite && $0 >= 0 }) &&
            settings.contentWidth.isFinite && settings.contentWidth > 0 &&
            settings.automaticSpeed.isFinite && (1...10).contains(settings.automaticSpeed) &&
            NovelReadingSettings.themes.indices.contains(settings.theme) &&
            ["none", "simplified", "traditional"].contains(settings.conversion) &&
            color(settings.foreground) && color(settings.background)
    }
    public func close() async {
        closed = true
        do {
            try await database.flush()
        } catch {
            DebugRuntime.logError(.novel, sub: "library", event: "close.flush_failed", error: error, level: .warn)
        }
    }
}

extension NovelLibrary {
    public func exportTransferFields() async throws -> [String: Any] {
        let value = try await snapshot()
        let novelReading = value.settings
        let readingMode = novelReading.mode == .instant ? "none" : novelReading.mode.rawValue
        let bgImageBase64: Any = novelReading.backgroundImage?.base64EncodedString() as Any? ?? NSNull()
        let novelRulesJSON: [[String: Any]] = value.rules.map { r in
            [
                "id": r.id,
                "name": r.name,
                "group": r.group,
                "pattern": r.pattern,
                "replacement": r.replacement,
                "isRegex": r.isRegex,
                "isEnabled": r.isEnabled,
                "scopeTitle": r.scopeTitle,
                "scopeContent": r.scopeContent,
                "scope": r.scope,
                "excludeScope": r.excludeScope,
                "order": r.order,
                "timeoutMillisecond": r.timeoutMillisecond,
            ]
        }
        return ["reading": [
                    "mode": readingMode,
                    "fontSize": novelReading.fontSize,
                    "bold": novelReading.fontWeight >= 600,
                    "fontFamily": novelReading.fontName,
                    "lineSpacing": novelReading.lineSpacing,
                    "paragraphSpacing": novelReading.paragraphSpacing,
                    "margin": novelReading.margin,
                    "contentWidth": novelReading.contentWidth,
                    "conversion": novelReading.conversion,
                    "theme": novelReading.theme,
                    "foreground": novelReading.foreground,
                    "background": novelReading.background,
                    "backgroundImage": bgImageBase64,
                    "autoSpeed": novelReading.automaticSpeed,
                ], "rules": novelRulesJSON]
    }
    public func importTransferFields(_ block: JSONObject.Fields) async throws {
        if let readObj = JSONObject.dict(block["reading"]) {
            var patch = NovelReadingSettingsTransferPatch()
            if let raw = JSONObject.str(readObj["mode"]) {
                switch raw {
                case "cover": patch.mode = .cover
                case "slide": patch.mode = .slide
                case "none": patch.mode = .instant
                case "scroll": patch.mode = .scroll
                default: break
                }
            }
            if let value = JSONObject.double(readObj["fontSize"]), (12...48).contains(value) { patch.fontSize = value }
            if let value = JSONObject.bool(readObj["bold"]) { patch.fontWeight = value ? 700 : 400 }
            if let value = JSONObject.str(readObj["fontFamily"]), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { patch.fontName = value }
            if let value = JSONObject.double(readObj["lineSpacing"]), value >= 0 { patch.lineSpacing = value }
            if let value = JSONObject.double(readObj["paragraphSpacing"]), value >= 0 { patch.paragraphSpacing = value }
            if let value = JSONObject.double(readObj["margin"]), value >= 0, (value * 2).isFinite { patch.margin = value }
            if let value = JSONObject.double(readObj["contentWidth"]), value > 0 { patch.contentWidth = value }
            if let value = JSONObject.str(readObj["conversion"]), ["none", "simplified", "traditional"].contains(value) { patch.conversion = value }
            if let value = JSONObject.int(readObj["theme"]), NovelReadingSettings.themes.indices.contains(value) { patch.theme = value }
            if let value = JSONObject.str(readObj["foreground"]), Self.isValidOptionalHexColor(value) { patch.foreground = value }
            if let value = JSONObject.str(readObj["background"]), Self.isValidOptionalHexColor(value) { patch.background = value }
            if let image = readObj["backgroundImage"] {
                if image is NSNull { patch.backgroundImage = .set(nil) }
                else if let text = JSONObject.str(image) {
                    if text.isEmpty { patch.backgroundImage = .set(nil) }
                    else if let data = Data(base64Encoded: text), !data.isEmpty,
                            let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
                            CGImageSourceCreateImageAtIndex(source, 0, nil) != nil { patch.backgroundImage = .set(data) }
                    else { throw NovelError.invalidInput("阅读背景图无效") }
                } else { throw NovelError.invalidInput("阅读背景图无效") }
            }
            if let value = JSONObject.double(readObj["autoSpeed"]), (1.0...10.0).contains(value) { patch.automaticSpeed = value }
            try await updateSettings { settings in patch.apply(to: &settings) }
        }

        if let rulesArr = block["rules"] as? [Any] {
            var seenIDs = Set<String>()
            var parsedRules: [NovelRule] = []
            for (idx, raw) in rulesArr.enumerated() {
                guard let obj = JSONObject.dict(raw),
                      let pattern = JSONObject.str(obj["pattern"]), !pattern.isEmpty else { continue }
                var rule = NovelRule()
                if let rid = JSONObject.str(obj["id"]), !rid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   seenIDs.insert(rid).inserted {
                    rule.id = rid
                } else {
                    let fresh = UUID().uuidString.lowercased()
                    seenIDs.insert(fresh)
                    rule.id = fresh
                }
                rule.name = JSONObject.str(obj["name"]) ?? ""
                rule.group = JSONObject.str(obj["group"]) ?? ""
                rule.pattern = pattern
                rule.replacement = JSONObject.str(obj["replacement"]) ?? ""
                rule.isRegex = JSONObject.bool(obj["isRegex"]) ?? true
                rule.isEnabled = JSONObject.bool(obj["isEnabled"]) ?? true
                rule.scopeTitle = JSONObject.bool(obj["scopeTitle"]) ?? false
                rule.scopeContent = JSONObject.bool(obj["scopeContent"]) ?? true
                rule.scope = JSONObject.str(obj["scope"]) ?? ""
                rule.excludeScope = JSONObject.str(obj["excludeScope"]) ?? ""
                rule.order = JSONObject.int(obj["order"]) ?? idx
                rule.timeoutMillisecond = JSONObject.int(obj["timeoutMillisecond"]).flatMap { $0 > 0 ? $0 : nil } ?? 3000
                parsedRules.append(rule)
            }
            try await saveRules(parsedRules)
        }

    }
    private static func isValidOptionalHexColor(_ text: String) -> Bool {
        text.isEmpty || (text.count == 7 && text.first == "#" && UInt64(text.dropFirst(), radix: 16) != nil)
    }


}
