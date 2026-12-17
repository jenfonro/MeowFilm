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
    public func saveSettings(_ settings: NovelReadingSettings) async throws {
        try checkOpen()
        guard Self.validSettings(settings) else { throw NovelError.invalidInput("阅读排版设置无效") }
        try await database.transaction { db in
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
            [0, 0.35].contains(settings.fontWeight) &&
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
                    "bold": novelReading.fontWeight > 0,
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
        let currentSnap = try await snapshot()

        if let readObj = JSONObject.dict(block["reading"]) {
            let cur = currentSnap.settings
            var next = cur
            if let m = JSONObject.str(readObj["mode"]) {
                switch m {
                case "cover": next.mode = .cover
                case "slide": next.mode = .slide
                case "none": next.mode = .instant
                case "scroll": next.mode = .scroll
                default: break
                }
            }
            if let fs = JSONObject.double(readObj["fontSize"]), (12...48).contains(fs) {
                next.fontSize = fs
            }
            if let b = JSONObject.bool(readObj["bold"]) {
                next.fontWeight = b ? 0.35 : 0
            }
            if let ff = JSONObject.str(readObj["fontFamily"]), !ff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                next.fontName = ff
            }
            if let ls = JSONObject.double(readObj["lineSpacing"]), ls >= 0 {
                next.lineSpacing = ls
            }
            if let ps = JSONObject.double(readObj["paragraphSpacing"]), ps >= 0 {
                next.paragraphSpacing = ps
            }
            if let mg = JSONObject.double(readObj["margin"]), mg >= 0, (mg * 2).isFinite {
                next.margin = mg
            }
            if let cw = JSONObject.double(readObj["contentWidth"]), cw > 0 {
                next.contentWidth = cw
            }
            if let conv = JSONObject.str(readObj["conversion"]), ["none", "simplified", "traditional"].contains(conv) {
                next.conversion = conv
            }
            if let th = JSONObject.int(readObj["theme"]), NovelReadingSettings.themes.indices.contains(th) {
                next.theme = th
            }
            if let fg = JSONObject.str(readObj["foreground"]), Self.isValidOptionalHexColor(fg) {
                next.foreground = fg
            }
            if let bg = JSONObject.str(readObj["background"]), Self.isValidOptionalHexColor(bg) {
                next.background = bg
            }
            if let image = readObj["backgroundImage"] {
                if image is NSNull {
                    next.backgroundImage = nil
                } else if let text = JSONObject.str(image) {
                    if text.isEmpty { next.backgroundImage = nil }
                    else if let data = Data(base64Encoded: text) {
                        if data.isEmpty { next.backgroundImage = nil }
                        else if let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0, CGImageSourceCreateImageAtIndex(source, 0, nil) != nil { next.backgroundImage = data }
                        else { throw NovelError.invalidInput("阅读背景图无效") }
                    } else { throw NovelError.invalidInput("阅读背景图无效") }
                } else {
                    throw NovelError.invalidInput("阅读背景图无效")
                }
            }
            if let spd = JSONObject.double(readObj["autoSpeed"]), (1.0...10.0).contains(spd) {
                next.automaticSpeed = spd
            }
            try await saveSettings(next)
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
