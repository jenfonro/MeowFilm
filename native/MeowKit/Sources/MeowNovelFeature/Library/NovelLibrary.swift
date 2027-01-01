import Foundation
import MeowContracts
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

    mutating func updateProgress(_ entry: NovelLibraryEntry, removedConflictIDs: [String] = []) {
        if !removedConflictIDs.isEmpty {
            let removed = Set(removedConflictIDs)
            entries.removeAll { removed.contains($0.id) }
        }
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index].book = entry.book
            entries[index].identity = entry.identity
            entries[index].onShelf = entry.onShelf
            entries[index].pinnedAt = entry.pinnedAt
            entries[index].addedAt = entry.addedAt
            entries[index].readAt = entry.readAt
            entries[index].anchor = entry.anchor
        } else {
            entries.append(entry)
        }
    }

    mutating func applyRetained(_ entry: NovelLibraryEntry, removedConflictIDs: [String]) {
        if !removedConflictIDs.isEmpty {
            let removed = Set(removedConflictIDs)
            entries.removeAll { removed.contains($0.id) }
        }
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
        } else {
            entries.append(entry)
        }
    }

    mutating func applyShelf(_ id: String, present: Bool, pruned: Bool, addedAt: Date?) {
        if pruned {
            entries.removeAll { $0.id == id }
        } else if let index = entries.firstIndex(where: { $0.id == id }) {
            entries[index].onShelf = present
            if present {
                if let addedAt { entries[index].addedAt = addedAt }
            } else {
                entries[index].pinnedAt = nil
            }
        }
    }

    mutating func applyClearHistory() {
        entries.removeAll { !$0.onShelf }
        for index in entries.indices {
            entries[index].readAt = nil
            entries[index].anchor = nil
        }
    }
}

/// Books, memberships and reading positions share one native transaction owner.
/// Progress and source variables are committed together.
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
        try await retainEntry(book, identity: identity, shelf: shelf).entry.book
    }
    func retainEntry(_ book: NovelBook, identity: String, shelf: Bool = false) async throws -> (entry: NovelLibraryEntry, removedConflictIDs: [String]) {
        try checkOpen()
        guard !book.installationId.isEmpty, !book.bookUrl.isEmpty else {
            throw NovelError.invalidInput("书籍数据无效")
        }
        let record = Self.makeStorageRecord(book, identity: identity, onShelf: shelf)
        let saved = try await database.transaction { db in
            try NovelLibraryRepository.retain(record, shelf: shelf, db)
        }
        let projected = try Self.projectEntry(saved.record)
        SyncOutboxWriter.notifyReady(domain: "novel_book")
        return (projected, saved.removedConflictIDs)
    }
    public func setShelf(_ id: String, present: Bool) async throws {
        _ = try await setShelfEntry(id, present: present)
    }
    func setShelfEntry(_ id: String, present: Bool) async throws -> (pruned: Bool, addedAt: Date?) {
        try checkOpen()
        let outcome = try await database.transaction { db in
            try NovelLibraryRepository.setShelf(id, present: present, db)
        }
        SyncOutboxWriter.notifyReady(domain: "novel_book")
        DebugRuntime.log(.novel, sub: "shelf", event: "set", level: .debug, data: .object([
            "bookId": .string(id),
            "present": .bool(present)
        ]))
        return outcome
    }
    public func clearHistory() async throws {
        try checkOpen()
        try await database.transaction { db in
            try NovelLibraryRepository.clearHistory(db)
        }
        SyncOutboxWriter.notifyReady(domain: "novel_book")
        DebugRuntime.log(.novel, sub: "history", event: "clear", level: .debug)
    }
    @discardableResult
    func record(_ book: NovelBook, identity: String, anchor: NovelAnchor) async throws -> (entry: NovelLibraryEntry, removedConflictIDs: [String]) {
        try checkOpen()
        guard !anchor.chapterUrl.isEmpty, anchor.chapterIndex >= 0, (0...1).contains(anchor.sublineRatio),
              anchor.inTitleZone || (anchor.blockIndex >= 0 && anchor.utf16Offset >= 0 && (0...1).contains(anchor.ratio))
        else { throw NovelError.noChapter }
        guard !book.installationId.isEmpty, !book.bookUrl.isEmpty else {
            throw NovelError.invalidInput("书籍数据无效")
        }
        let result = try await database.transaction { db in
            try NovelLibraryRepository.record(Self.makeStorageRecord(book, identity: identity, onShelf: false), anchor: anchor, db)
        }
        let projected = try Self.projectEntry(result.entry)
        if result.isFirstHistory {
            SyncOutboxWriter.notifyReady(domain: "novel_book")
        } else {
            SyncOutboxWriter.notifyReady(domain: "novel_book.throttled")
        }
        return (projected, result.removedConflictIDs)
    }

    public func releasePendingProgressOutbox(bookID: String) async {
        guard !closed, !bookID.isEmpty else { return }
        let released = (try? await database.transaction { db in
            try SyncOutboxWriter.releasePending(db, domain: "novel_book", entityKey: bookID)
        }) ?? 0
        if released > 0 {
            SyncOutboxWriter.notifyReady(domain: "novel_book")
        }
    }

    public func updateSettings(_ update: @escaping @Sendable (inout NovelReadingSettings) throws -> Void) async throws {
        _ = try await updateSettingsReturning(update)
    }
    func updateSettingsReturning(_ update: @escaping @Sendable (inout NovelReadingSettings) throws -> Void) async throws -> NovelReadingSettings {
        try checkOpen()
        let saved = try await database.transaction { db -> NovelReadingSettings in
            var settings = try NovelLibraryRepository.readSettings(db)
            try update(&settings)
            guard Self.validSettings(settings) else { throw NovelError.invalidInput("阅读排版设置无效") }
            try NovelLibraryRepository.saveSettings(settings, db)
            return settings
        }
        SyncOutboxWriter.notifyReady(domain: "novel_settings")
        return saved
    }
    public func saveSettings(_ settings: NovelReadingSettings) async throws {
        try checkOpen()
        guard Self.validSettings(settings) else { throw NovelError.invalidInput("阅读排版设置无效") }
        try await database.transaction { db in
            try NovelLibraryRepository.saveSettings(settings, db)
        }
        SyncOutboxWriter.notifyReady(domain: "novel_settings")
    }
    public func savePreferences(_ value: NovelPreferences) async throws {
        try checkOpen()
        guard value.searchConcurrency >= 1, value.autoSwitchConcurrency >= 1 else { throw NovelError.invalidInput("并发数必须为正整数") }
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
        if rules.contains(where: { !(1...3000).contains($0.timeoutMillisecond) }) { throw NovelError.invalidInput("超时毫秒数无效") }
        let previous = cachedRules
        try await database.transaction { db in
            try NovelLibraryRepository.saveRules(rules, previous: previous, db)
        }
        cachedRules = rules
        SyncOutboxWriter.notifyReady(domain: "novel_settings")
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
        let extensions = book.withoutTransientTocHTML().storedExtensions
        let variables: SQLiteTreeValue? = extensions.isEmpty ? nil : RuntimeValue.object(extensions).storageTree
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
            "autoSwitchSource": value.preferences.autoSwitchSource,
            "searchConcurrency": value.preferences.searchConcurrency,
            "autoSwitchConcurrency": value.preferences.autoSwitchConcurrency, "searchPurifyRules": rules,
        ]
    }

    public func importIOSNovelExtras(_ extras: JSONObject.Fields) async throws -> SettingsTransferReceipt {
        try await importTransferFields(JSONObject.Fields(), iosNovelExtras: extras)
    }

    private struct ReadingTransfer {
        var settings: NovelReadingSettings
        var applied = 0
        var unchanged = 0
        var rejected: [String] = []

        mutating func field<Value>(_ fields: JSONObject.Fields, _ key: String, _ path: WritableKeyPath<NovelReadingSettings, Value>,
                                   decode: (Any) -> Value?) {
            guard let raw = fields[key] else { return }
            guard let value = decode(raw) else { rejected.append(key); return }
            var next = settings
            next[keyPath: path] = value
            guard NovelLibrary.validSettings(next) else { rejected.append(key); return }
            if next == settings { unchanged += 1 }
            else { settings = next; applied += 1 }
        }

        mutating func common(_ fields: JSONObject.Fields) {
            field(fields, "mode", \.mode) { raw in
                switch JSONObject.str(raw) {
                case "cover": return .cover
                case "slide": return .slide
                case "none": return .instant
                case "scroll": return .scroll
                default: return nil
                }
            }
            field(fields, "fontSize", \.fontSize, decode: JSONObject.double)
            field(fields, "bold", \.fontWeight) { JSONObject.bool($0).map { $0 ? 700 : 400 } }
            field(fields, "fontFamily", \.fontName) {
                guard let name = JSONObject.str($0)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
#if canImport(UIKit)
                return name.isEmpty || UIFont(name: name, size: 12) != nil ? name : nil
#else
                return name
#endif
            }
            field(fields, "lineSpacing", \.lineSpacing, decode: JSONObject.double)
            field(fields, "paragraphSpacing", \.paragraphSpacing, decode: JSONObject.double)
            field(fields, "margin", \.margin) { JSONObject.double($0).flatMap { ($0 * 2).isFinite ? $0 : nil } }
            field(fields, "contentWidth", \.contentWidth, decode: JSONObject.double)
            field(fields, "conversion", \.conversion, decode: JSONObject.str)
            field(fields, "theme", \.theme, decode: JSONObject.int)
            let preset = NovelReadingSettings.themes[settings.theme]
            field(fields, "foreground", \.foreground) { raw in
                JSONObject.str(raw).map { color in
                    [preset.foreground, "#262626"].contains { $0.caseInsensitiveCompare(color) == .orderedSame } ? "" : color
                }
            }
            field(fields, "background", \.background) { raw in
                JSONObject.str(raw).map { color in
                    [preset.paper, "#F7F2E8"].contains { $0.caseInsensitiveCompare(color) == .orderedSame } ? "" : color
                }
            }
            field(fields, "backgroundImage", \.backgroundImage) { raw -> Data?? in
                if raw is NSNull { return .some(nil) }
                guard let text = JSONObject.str(raw) else { return nil }
                if text.isEmpty { return .some(nil) }
                guard let data = Data(base64Encoded: text),
                      let source = CGImageSourceCreateWithData(data as CFData, nil),
                      CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else { return nil }
                return .some(data)
            }
            field(fields, "autoSpeed", \.automaticSpeed, decode: JSONObject.double)
        }

        mutating func extras(_ fields: JSONObject.Fields) {
            field(fields, "fontWeight", \.fontWeight) {
                JSONObject.double($0).flatMap { Int(exactly: $0.rounded()) }
            }
            field(fields, "brightness", \.brightness, decode: JSONObject.int)
            field(fields, "bodyColor", \.bodyColor, decode: JSONObject.str)
            field(fields, "popupColor", \.popupColor, decode: JSONObject.str)
            field(fields, "topMargin", \.topMargin, decode: JSONObject.double)
            field(fields, "bottomMargin", \.bottomMargin, decode: JSONObject.double)
            field(fields, "animateDurationMs", \.animateDurationMs, decode: JSONObject.int)
            field(fields, "autoReadMode", \.autoReadMode) { JSONObject.str($0).flatMap(NovelAutoReadMode.init(rawValue:)) }
            field(fields, "clickAreaMode", \.clickAreaMode) { JSONObject.str($0).flatMap(NovelClickAreaMode.init(rawValue:)) }
            func actions(_ raw: Any) -> [NovelClickZoneAction]? {
                try? JSONDecoder().decode([NovelClickZoneAction].self, from: JSONObject.encode(raw))
            }
            field(fields, "threeZoneActions", \.threeZoneActions, decode: actions)
            field(fields, "nineGridActions", \.nineGridActions, decode: actions)
        }

        func receipt(group: String, touched: Bool) -> SettingsTransferGroupResult {
            .init(domain: "novel", group: group, applied: touched ? applied : 0,
                  unchanged: unchanged + (touched ? 0 : applied), unadopted: rejected.count,
                  unadoptedReasons: rejected, touched: touched)
        }
    }

    public func importTransferFields(_ block: JSONObject.Fields, iosNovelExtras: JSONObject.Fields? = nil) async throws -> SettingsTransferReceipt {
        let current = try await snapshot()
        var groups: [SettingsTransferGroupResult] = []
        var reading = ReadingTransfer(settings: current.settings)
        if let raw = block["reading"] {
            if let fields = JSONObject.dict(raw) { reading.common(fields) }
            else { reading.rejected.append("reading") }
        }
        var extras = ReadingTransfer(settings: reading.settings)
        if let iosNovelExtras { extras.extras(iosNovelExtras) }
        let settingsChanged = extras.settings != current.settings
        if settingsChanged { try await saveSettings(extras.settings) }
        if block["reading"] != nil {
            groups.append(reading.receipt(group: "reading", touched: settingsChanged && reading.applied > 0))
        }
        if let iosNovelExtras {
            var preferences = current.preferences
            if let raw = iosNovelExtras["autoSwitchSource"] {
                if let value = JSONObject.bool(raw) {
                    if value == preferences.autoSwitchSource { extras.unchanged += 1 }
                    else { preferences.autoSwitchSource = value; extras.applied += 1 }
                } else { extras.rejected.append("autoSwitchSource") }
            }
            if let raw = iosNovelExtras["searchConcurrency"] {
                if let value = JSONObject.int(raw), value > 0 {
                    if value == preferences.searchConcurrency { extras.unchanged += 1 }
                    else { preferences.searchConcurrency = value; extras.applied += 1 }
                } else { extras.rejected.append("searchConcurrency") }
            }
            if let raw = iosNovelExtras["autoSwitchConcurrency"] {
                if let value = JSONObject.int(raw), value > 0 {
                    if value == preferences.autoSwitchConcurrency { extras.unchanged += 1 }
                    else { preferences.autoSwitchConcurrency = value; extras.applied += 1 }
                } else { extras.rejected.append("autoSwitchConcurrency") }
            }
            let preferencesChanged = preferences != current.preferences
            if preferencesChanged { try await savePreferences(preferences) }
            groups.append(extras.receipt(group: "iosExtras", touched: preferencesChanged || settingsChanged && extras.settings != reading.settings))
            if let raw = iosNovelExtras["searchPurifyRules"] {
                let (next, receipt) = Self.planRules(raw, group: "searchPurifyRules", existing: current.searchPurifyRules,
                    id: \.id, order: \.order) { fields, old in
                    var rule = old ?? NovelSearchPurifyRule()
                    rule.id = try Self.transferField(fields, "id", rule.id, JSONObject.str)
                    rule.name = try Self.transferField(fields, "name", rule.name, JSONObject.str)
                    rule.pattern = try Self.transferField(fields, "pattern", rule.pattern, JSONObject.str)
                    rule.replacement = try Self.transferField(fields, "replacement", rule.replacement, JSONObject.str)
                    rule.isRegex = try Self.transferField(fields, "isRegex", rule.isRegex, JSONObject.bool)
                    rule.isEnabled = try Self.transferField(fields, "isEnabled", rule.isEnabled, JSONObject.bool)
                    rule.order = try Self.transferField(fields, "order", rule.order, JSONObject.int)
                    guard !rule.pattern.isEmpty else { throw NovelError.invalidInput("搜索净化规则不能为空") }
                    return rule
                }
                if receipt.touched { try await saveSearchPurifyRules(next) }
                groups.append(receipt)
            }
        }
        if let raw = block["rules"] {
            let (next, receipt) = Self.planRules(raw, group: "rules", existing: current.rules, id: \.id, order: \.order) { fields, old in
                var rule = old ?? NovelRule()
                rule.id = try Self.transferField(fields, "id", rule.id, JSONObject.str)
                rule.name = try Self.transferField(fields, "name", rule.name, JSONObject.str)
                rule.group = try Self.transferField(fields, "group", rule.group, JSONObject.str)
                rule.pattern = try Self.transferField(fields, "pattern", rule.pattern, JSONObject.str)
                rule.replacement = try Self.transferField(fields, "replacement", rule.replacement, JSONObject.str)
                rule.isRegex = try Self.transferField(fields, "isRegex", rule.isRegex, JSONObject.bool)
                rule.isEnabled = try Self.transferField(fields, "isEnabled", rule.isEnabled, JSONObject.bool)
                rule.scopeTitle = try Self.transferField(fields, "scopeTitle", rule.scopeTitle, JSONObject.bool)
                rule.scopeContent = try Self.transferField(fields, "scopeContent", rule.scopeContent, JSONObject.bool)
                rule.scope = try Self.transferField(fields, "scope", rule.scope, JSONObject.str)
                rule.excludeScope = try Self.transferField(fields, "excludeScope", rule.excludeScope, JSONObject.str)
                rule.order = try Self.transferField(fields, "order", rule.order, JSONObject.int)
                rule.timeoutMillisecond = try Self.transferField(fields, "timeoutMillisecond", rule.timeoutMillisecond, JSONObject.int)
                guard !rule.pattern.isEmpty, (1...3000).contains(rule.timeoutMillisecond) else { throw NovelError.invalidInput("替换规则无效") }
                return rule
            }
            if receipt.touched { try await saveRules(next) }
            groups.append(receipt)
        }
        return .init(groups: groups)
    }

    private static func transferField<T>(_ fields: JSONObject.Fields, _ key: String, _ previous: T, _ decode: (Any) -> T?) throws -> T {
        guard let value = fields[key] else { return previous }
        guard let next = decode(value) else { throw NovelError.invalidInput("规则字段无效") }
        return next
    }

    private static func planRules<Rule: Equatable & Sendable>(
        _ raw: Any, group: String, existing: [Rule], id: KeyPath<Rule, String>, order: KeyPath<Rule, Int>,
        parse: (JSONObject.Fields, Rule?) throws -> Rule
    ) -> ([Rule], SettingsTransferGroupResult) {
        guard let items = raw as? [Any] else {
            return (existing, .init(domain: "novel", group: group, unadopted: 1, unadoptedReasons: [group]))
        }
        let prior = Dictionary(uniqueKeysWithValues: existing.map { ($0[keyPath: id], $0) })
        var seen = Set<String>(), reasons: [String] = [], valid: [Rule] = []
        for (index, item) in items.enumerated() {
            if let fields = JSONObject.dict(item),
               let rule = try? parse(fields, fields.string("id").flatMap { prior[$0] }),
               !rule[keyPath: id].isEmpty, seen.insert(rule[keyPath: id]).inserted {
                valid.append(rule)
            } else { reasons.append("\(group)[\(index)]") }
        }
        let plan = SettingsTransferListPlanner.plan(inputWasEmpty: items.isEmpty, validItems: valid,
            unadoptedCount: reasons.count, transferableExisting: prior, keyOf: { $0[keyPath: id] }, contentEquals: ==)
        var next: [Rule]
        switch plan.mode {
        case .rejectAllInvalid: next = existing
        case .upsertPreserveExisting:
            let replacements = Dictionary(uniqueKeysWithValues: plan.updated.map { ($0[keyPath: id], $0) })
            next = existing.map { replacements[$0[keyPath: id]] ?? $0 } + plan.added
        case .clearTransferable, .replaceTransferable: next = valid
        }
        next = next.enumerated().sorted {
            let lhs = $0.element[keyPath: order], rhs = $1.element[keyPath: order]
            return lhs == rhs ? $0.offset < $1.offset : lhs < rhs
        }.map(\.element)
        let changed = next != existing
        let applied = plan.added.count + plan.updated.count
        return (next, .init(domain: "novel", group: group,
            applied: changed && applied == 0 && plan.removed.isEmpty ? 1 : applied,
            removed: plan.removed.count, unchanged: plan.unchanged.count, unadopted: plan.unadopted,
            unadoptedReasons: reasons, explicitlyCleared: plan.explicitlyCleared, touched: changed))
    }

}

extension NovelBook {
    func withoutTransientTocHTML() -> NovelBook {
        var book = self
        book.storedExtensions["tocHtml"] = nil
        return book
    }
}
