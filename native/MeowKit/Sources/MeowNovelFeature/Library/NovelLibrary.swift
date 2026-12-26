import Foundation
import MeowJSON
import MeowDebug
import MeowStorage
import MeowRuntime
import ImageIO
#if canImport(UIKit)
import UIKit
#endif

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
    public var preferences = NovelPreferences()
    public var searchPurifyRules: [NovelSearchPurifyRule] = []
    public init() {}

    mutating func updateProgress(_ entry: NovelLibraryEntry) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index].book = entry.book
            entries[index].identity = entry.identity
            entries[index].readAt = entry.readAt
            entries[index].anchor = entry.anchor
        } else {
            entries.append(entry)
        }
    }
}

/// Books, memberships and reading positions share one native transaction owner.
/// A position update for the same source touches only its two progress rows.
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
        guard !anchor.chapterUrl.isEmpty, anchor.chapterIndex >= 0, (0...1).contains(anchor.sublineRatio),
              anchor.inTitleZone || (anchor.blockIndex >= 0 && anchor.utf16Offset >= 0 && (0...1).contains(anchor.ratio))
        else { throw NovelError.noChapter }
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
    public func saveSettings(_ settings: NovelReadingSettings) async throws {
        try await updateSettings { $0 = settings }
    }
    public func savePreferences(_ value: NovelPreferences) async throws {
        try checkOpen()
        try await database.transaction { db in
            try NovelLibraryRepository.savePreferences(value, db)
        }
    }
    public func saveSearchPurifyRules(_ rules: [NovelSearchPurifyRule]) async throws {
        try checkOpen()
        try await database.transaction { db in
            try NovelLibraryRepository.saveSearchPurifyRules(rules, db)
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
        result.preferences = raw.preferences
        result.searchPurifyRules = raw.searchPurifyRules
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
        return settings.fontSize.isFinite && (8.0...48.0).contains(settings.fontSize) &&
            (100...900).contains(settings.fontWeight) &&
            (30...100).contains(settings.brightness) && (0...500).contains(settings.animateDurationMs) &&
            settings.threeZoneActions.count == 3 && settings.nineGridActions.count == 9 &&
            color(settings.bodyColor) && color(settings.popupColor) &&
            (1.2...4.0).contains(settings.lineSpacing) &&
            [settings.paragraphSpacing, settings.margin, settings.topMargin, settings.bottomMargin].allSatisfy({ $0.isFinite && $0 >= 0 }) &&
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
    public func exportIOSNovelExtras() async throws -> [String: Any] {
        let value = try await snapshot()
        let settings = value.settings
        let rules: [[String: Any]] = value.searchPurifyRules.map {
            ["id": $0.id, "name": $0.name, "pattern": $0.pattern, "replacement": $0.replacement,
             "isRegex": $0.isRegex, "isEnabled": $0.isEnabled, "order": $0.order]
        }
        return [
            "fontWeight": settings.fontWeight, "brightness": settings.brightness,
            "bodyColor": settings.bodyColor, "popupColor": settings.popupColor,
            "topMargin": settings.topMargin, "bottomMargin": settings.bottomMargin,
            "animateDurationMs": settings.animateDurationMs, "autoReadMode": settings.autoReadMode.rawValue,
            "clickAreaMode": settings.clickAreaMode.rawValue,
            "threeZoneActions": settings.threeZoneActions.map(\.rawValue),
            "nineGridActions": settings.nineGridActions.map(\.rawValue),
            "autoSwitchSource": value.preferences.autoSwitchSource, "searchPurifyRules": rules,
        ]
    }

    public func importIOSNovelExtras(_ fields: JSONObject.Fields) async throws {
        try await importTransferFields(JSONObject.Fields(), iosNovelExtras: fields)
    }

    private static func applyExtras(_ fields: JSONObject.Fields, to next: inout NovelReadingSettings) throws {
        if let weight = fields.int("fontWeight"), (100...900).contains(weight) {
            next.fontWeight = weight
        } else if let weight = fields.double("fontWeight"), weight.isFinite {
            let rounded = Int(weight.rounded())
            if (100...900).contains(rounded) { next.fontWeight = rounded }
        }
        if let brightness = fields.int("brightness") { next.brightness = brightness }
        if let color = fields.string("bodyColor") { next.bodyColor = color }
        if let color = fields.string("popupColor") { next.popupColor = color }
        if let margin = fields.double("topMargin") { next.topMargin = margin }
        if let margin = fields.double("bottomMargin") { next.bottomMargin = margin }
        if let duration = fields.int("animateDurationMs") { next.animateDurationMs = duration }
        if let mode = fields.string("autoReadMode").flatMap(NovelAutoReadMode.init(rawValue:)) { next.autoReadMode = mode }
        if let mode = fields.string("clickAreaMode").flatMap(NovelClickAreaMode.init(rawValue:)) { next.clickAreaMode = mode }
        func actions(_ raw: Any) throws -> [NovelClickZoneAction] {
            try JSONDecoder().decode([NovelClickZoneAction].self, from: JSONObject.encode(raw))
        }
        if let zones = fields["threeZoneActions"] { next.threeZoneActions = try actions(zones) }
        if let zones = fields["nineGridActions"] { next.nineGridActions = try actions(zones) }
    }

    public func importTransferFields(_ block: JSONObject.Fields, iosNovelExtras: JSONObject.Fields? = nil) async throws {
        let currentSnap = try await snapshot()

        var next = currentSnap.settings
        let reading = JSONObject.dict(block["reading"])
        if let readObj = reading {
            if let m = JSONObject.str(readObj["mode"]) {
                switch m {
                case "cover": next.mode = .cover
                case "slide": next.mode = .slide
                case "none": next.mode = .instant
                case "scroll": next.mode = .scroll
                default: break
                }
            }
            if let fs = JSONObject.double(readObj["fontSize"]), (8...48).contains(fs) {
                next.fontSize = fs
            }
            if let b = JSONObject.bool(readObj["bold"]) {
                next.fontWeight = b ? 700 : 400
            }
            if let ff = JSONObject.str(readObj["fontFamily"]) {
                let family = ff.trimmingCharacters(in: .whitespacesAndNewlines)
#if canImport(UIKit)
                next.fontName = family.isEmpty || UIFont(name: family, size: 12) == nil ? "" : family
#else
                next.fontName = ""
#endif
            }
            if let ls = JSONObject.double(readObj["lineSpacing"]) {
                guard ls.isFinite, (1.2...4.0).contains(ls) else { throw NovelError.invalidInput("段落行高无效") }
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
                let preset = NovelReadingSettings.themes[next.theme]
                next.foreground = [preset.foreground, "#262626"].contains { $0.caseInsensitiveCompare(fg) == .orderedSame } ? "" : fg
            }
            if let bg = JSONObject.str(readObj["background"]), Self.isValidOptionalHexColor(bg) {
                let preset = NovelReadingSettings.themes[next.theme]
                next.background = [preset.paper, "#F7F2E8"].contains { $0.caseInsensitiveCompare(bg) == .orderedSame } ? "" : bg
            }
            if let image = readObj["backgroundImage"] {
                if image is NSNull { next.backgroundImage = nil }
                else if let text = JSONObject.str(image) {
                    if text.isEmpty { next.backgroundImage = nil }
                    else if let data = Data(base64Encoded: text), !data.isEmpty,
                            let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
                            CGImageSourceCreateImageAtIndex(source, 0, nil) != nil { next.backgroundImage = data }
                    else { throw NovelError.invalidInput("阅读背景图无效") }
                } else { throw NovelError.invalidInput("阅读背景图无效") }
            }
            if let spd = JSONObject.double(readObj["autoSpeed"]), (1.0...10.0).contains(spd) {
                next.automaticSpeed = spd
            }
        }
        if let iosNovelExtras { try Self.applyExtras(iosNovelExtras, to: &next) }
        if reading != nil || iosNovelExtras != nil { try await saveSettings(next) }
        if let autoSwitch = iosNovelExtras?.bool("autoSwitchSource") {
            var value = currentSnap.preferences
            value.autoSwitchSource = autoSwitch
            try await savePreferences(value)
        }
        if let rules = iosNovelExtras?["searchPurifyRules"] {
            try await saveSearchPurifyRules(JSONDecoder().decode([NovelSearchPurifyRule].self, from: JSONObject.encode(rules)))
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
