import Foundation
import MeowRuntime
import MeowStorage

struct NovelBookStorageRecord: Equatable, Sendable {
    var id: String
    var installationId: String
    var bookUrl: String
    var identity: String
    var name: String
    var author: String
    var tocUrl: String
    var coverUrl: String
    var intro: String
    var latestChapterTitle: String
    var onShelf: Bool
    var pinnedAt: Date?
    var addedAt: Date
    var readAt: Date?
    var anchor: NovelAnchor?
    var variables: SQLiteTreeValue?
}

struct NovelLibraryStorageSnapshot: Equatable, Sendable {
    var entries: [NovelBookStorageRecord] = []
    var settings = NovelReadingSettings()
    var rules: [NovelRule] = []
    var preferences = NovelPreferences()
    var searchPurifyRules: [NovelSearchPurifyRule] = []
}

/// Strongly-typed SQLite repository for iOS novel shelf, progress, reading settings and purification rules.
/// Zero `MeowRuntime` / `RuntimeValue` dependency; projection to `NovelBook` extensions lives in `NovelLibrary`.
enum NovelLibraryRepository {
    private static let bookSelectColumns =
        "b.book_id,b.installation_id,b.book_url,b.identity_key,b.name,b.author," +
        "b.toc_url,b.cover_url,b.intro,b.latest_chapter_title,b.on_shelf,b.pinned_at_ms,b.added_at_ms"

    private static let bookColumns = [
        "book_id", "installation_id", "book_url", "identity_key", "name", "author",
        "toc_url", "cover_url", "intro", "latest_chapter_title", "on_shelf", "pinned_at_ms", "added_at_ms",
    ]
    private static let settingsColumns = [
        "mode", "font_size", "font_weight", "font_family", "line_spacing",
        "paragraph_spacing", "margin", "content_width", "conversion", "theme",
        "foreground", "background", "auto_speed", "background_image_blob",
    ]
    private static let ruleColumns = [
        "rule_id", "position", "name", "rule_group", "pattern", "replacement",
        "is_regex", "is_enabled", "scope_title", "scope_content",
        "scope", "exclude_scope", "sort_order", "timeout_ms",
    ]
    private static let variableInsertSQL: String = {
        let cols = ["book_id"] + SQLiteValueTree.columns
        let placeholders = Array(repeating: "?", count: cols.count).joined(separator: ",")
        return "INSERT INTO novel_book_variables(\(cols.joined(separator: ","))) VALUES(\(placeholders))"
    }()

    static func loadSnapshot(_ db: SQLiteConnection) throws -> NovelLibraryStorageSnapshot {
        var result = NovelLibraryStorageSnapshot()

        var variablesByBook: [String: [SQLiteTreeNodeRow]] = [:]
        try db.scan(
            "SELECT book_id,node_id,parent_id,prop_key,item_index,kind,bool_value,int_value,real_value,text_value " +
            "FROM novel_book_variables ORDER BY book_id,node_id"
        ) { c in
            let bookID = try c.text(0)
            variablesByBook[bookID, default: []].append(try SQLiteValueTree.readNodeRow(c, offset: 1))
        }

        result.entries = try db.query(
            "SELECT \(bookSelectColumns),p.chapter_url,p.chapter_title,p.chapter_index,p.block_index,p.utf16_offset,p.ratio,p.read_at_ms,COALESCE(e.subline_ratio,0),COALESCE(e.in_title_zone,0) " +
            "FROM novel_books b LEFT JOIN novel_progress p ON p.book_id=b.book_id " +
            "LEFT JOIN ios_novel_progress_extras e ON e.book_id=p.book_id ORDER BY b.added_at_ms,b.book_id"
        ) { c in
            let bookID = try c.text(0)
            return try decodeJoinedRecord(c, nodes: variablesByBook[bookID] ?? [])
        }

        result.settings = try readSettings(db)

        try db.scan("SELECT auto_switch_source,search_concurrency,auto_switch_concurrency FROM ios_novel_preferences") {
            result.preferences.autoSwitchSource = try $0.bool(0)
            result.preferences.searchConcurrency = try $0.integer(1)
            result.preferences.autoSwitchConcurrency = try $0.integer(2)
        }
        result.searchPurifyRules = try db.query(
            "SELECT rule_id,name,pattern,replacement,is_regex,is_enabled,sort_order " +
            "FROM ios_novel_search_purify_rules ORDER BY sort_order,rowid"
        ) { cursor in
            var rule = NovelSearchPurifyRule()
            rule.id = try cursor.text(0)
            rule.name = try cursor.text(1)
            rule.pattern = try cursor.text(2)
            rule.replacement = try cursor.text(3)
            rule.isRegex = try cursor.bool(4)
            rule.isEnabled = try cursor.bool(5)
            rule.order = try cursor.integer(6)
            return rule
        }
        result.rules = try db.query(
            "SELECT rule_id,name,rule_group,is_enabled,sort_order,timeout_ms," +
            "pattern,replacement,is_regex,scope,exclude_scope,scope_title,scope_content " +
            "FROM novel_rules ORDER BY sort_order,position,rule_id"
        ) { cursor in
            var rule = NovelRule()
            rule.id = try cursor.text(0)
            rule.name = try cursor.text(1)
            rule.group = try cursor.text(2)
            rule.isEnabled = try cursor.bool(3)
            rule.order = try cursor.integer(4)
            rule.timeoutMillisecond = try cursor.integer(5)
            rule.pattern = try cursor.text(6)
            rule.replacement = try cursor.text(7)
            rule.isRegex = try cursor.bool(8)
            rule.scope = try cursor.text(9)
            rule.excludeScope = try cursor.text(10)
            rule.scopeTitle = try cursor.bool(11)
            rule.scopeContent = try cursor.bool(12)
            return rule
        }
        return result
    }

    struct RetainResult: Sendable {
        let record: NovelBookStorageRecord
        let removedConflictIDs: [String]
        let hasProgress: Bool
    }

    struct RecordResult: Sendable {
        let entry: NovelBookStorageRecord
        let removedConflictIDs: [String]
        let isFirstHistory: Bool
    }

    static func retain(_ incoming: NovelBookStorageRecord, shelf: Bool, recordOutbox: Bool = true, _ db: SQLiteConnection) throws -> RetainResult {
        let existing = try findExisting(incoming, db)
        var next = incoming
        if let existing {
            next.id = existing.id
            next.onShelf = existing.onShelf || shelf
            next.pinnedAt = existing.pinnedAt
            next.addedAt = (!existing.onShelf && shelf) ? Date() : existing.addedAt
            next.readAt = existing.readAt
            next.anchor = existing.anchor
        } else {
            if UUID(uuidString: incoming.id) == nil { next.id = UUID().uuidString.lowercased() }
            next.onShelf = shelf
            next.pinnedAt = nil
            next.addedAt = Date()
            next.readAt = nil
            next.anchor = nil
        }
        let conflictResolution = try resolveConflicts(&next, preserveProgress: true, db)
        try saveBook(next, db)
        var hasProgress = existing?.readAt != nil
        if let inheritedProgress = conflictResolution.inheritedProgress, !hasProgress {
            try saveProgress(next.id, anchor: inheritedProgress.anchor, readAt: inheritedProgress.readAt, db)
            next.anchor = inheritedProgress.anchor
            next.readAt = inheritedProgress.readAt
            hasProgress = true
        }
        if recordOutbox {
            try SyncOutboxWriter.recordUpsert(db, domain: "novel_book", entityKey: next.id)
        }
        return RetainResult(record: next, removedConflictIDs: conflictResolution.removedIDs, hasProgress: hasProgress)
    }

    static func setShelf(_ id: String, present: Bool, _ db: SQLiteConnection) throws -> (pruned: Bool, addedAt: Date?) {
        if present {
            guard let addedAt = try db.queryOne(
                "UPDATE novel_books SET on_shelf=1, added_at_ms=CASE WHEN on_shelf=0 THEN ? ELSE added_at_ms END WHERE book_id=? RETURNING added_at_ms",
                [.epochMillis(Date()), .text(id)],
                map: { try $0.dateFromMillis(0) }
            ) else { throw NovelError.invalidResponse }
            try SyncOutboxWriter.recordUpsert(db, domain: "novel_book", entityKey: id)
            return (pruned: false, addedAt: addedAt)
        } else {
            let changed = try db.execute(
                "UPDATE novel_books SET on_shelf=0, pinned_at_ms=NULL WHERE book_id=?",
                [.text(id)]
            )
            guard changed == 1 else { throw NovelError.invalidResponse }
            let pruned = try pruneOrphanBook(id, db)
            if pruned {
                try SyncOutboxWriter.recordDelete(db, domain: "novel_book", entityKey: id)
            } else {
                try SyncOutboxWriter.recordUpsert(db, domain: "novel_book", entityKey: id)
            }
            return (pruned: pruned, addedAt: nil)
        }
    }

    static func clearHistory(_ db: SQLiteConnection) throws {
        let removedIDs = try db.query("SELECT book_id FROM novel_books WHERE on_shelf=0") { try $0.text(0) }
        let keptWithProgress = try db.query("SELECT b.book_id FROM novel_books b JOIN novel_progress p ON p.book_id=b.book_id WHERE b.on_shelf=1") { try $0.text(0) }
        try db.execute("DELETE FROM novel_progress")
        try db.execute("DELETE FROM novel_books WHERE on_shelf=0")
        for id in removedIDs {
            try SyncOutboxWriter.recordDelete(db, domain: "novel_book", entityKey: id)
        }
        for id in keptWithProgress {
            try SyncOutboxWriter.recordUpsert(db, domain: "novel_book", entityKey: id)
        }
    }

    static func record(_ incoming: NovelBookStorageRecord, anchor: NovelAnchor, _ db: SQLiteConnection) throws -> RecordResult {
        let retained = try retain(incoming, shelf: false, recordOutbox: false, db)
        let isFirstHistory = !retained.hasProgress
        let readAt = Date()
        try saveProgress(retained.record.id, anchor: anchor, readAt: readAt, db)
        try SyncOutboxWriter.recordNovelProgress(db, bookID: retained.record.id, isFirstHistory: isFirstHistory)
        var entry = retained.record
        entry.readAt = readAt
        entry.anchor = NovelAnchor(
            chapterUrl: anchor.chapterUrl,
            chapterTitle: anchor.chapterTitle,
            chapterIndex: anchor.chapterIndex,
            blockIndex: anchor.inTitleZone ? 0 : anchor.blockIndex,
            utf16Offset: anchor.inTitleZone ? 0 : anchor.utf16Offset,
            ratio: anchor.inTitleZone ? 0 : anchor.ratio,
            sublineRatio: anchor.sublineRatio,
            inTitleZone: anchor.inTitleZone
        )
        return RecordResult(entry: entry, removedConflictIDs: retained.removedConflictIDs, isFirstHistory: isFirstHistory)
    }

    private static func saveProgress(_ resolvedID: String, anchor: NovelAnchor, readAt: Date, _ db: SQLiteConnection) throws {
        try db.upsert(
            "novel_progress",
            columns: ["book_id", "chapter_url", "chapter_title", "chapter_index", "block_index", "utf16_offset", "ratio", "read_at_ms"],
            values: [
                .text(resolvedID), .text(anchor.chapterUrl), .text(anchor.chapterTitle),
                .integer(anchor.chapterIndex), .integer(anchor.inTitleZone ? 0 : anchor.blockIndex),
                .integer(anchor.inTitleZone ? 0 : anchor.utf16Offset), .real(anchor.inTitleZone ? 0 : anchor.ratio),
                .epochMillis(readAt),
            ],
            key: ["book_id"]
        )
        try db.upsert("ios_novel_progress_extras",
                      columns: ["book_id", "subline_ratio", "in_title_zone"],
                      values: [.text(resolvedID), .real(anchor.sublineRatio), .bool(anchor.inTitleZone)],
                      key: ["book_id"])
    }

    private static func resolveConflicts(_ next: inout NovelBookStorageRecord, preserveProgress: Bool, _ db: SQLiteConnection) throws -> (inheritedProgress: (anchor: NovelAnchor, readAt: Date)?, removedIDs: [String]) {
        let conflicts = try db.query(
            "SELECT \(bookSelectColumns),p.chapter_url,p.chapter_title,p.chapter_index,p.block_index,p.utf16_offset,p.ratio,p.read_at_ms,COALESCE(e.subline_ratio,0),COALESCE(e.in_title_zone,0) " +
            "FROM novel_books b LEFT JOIN novel_progress p ON p.book_id=b.book_id " +
            "LEFT JOIN ios_novel_progress_extras e ON e.book_id=p.book_id " +
            "WHERE b.book_id<>? AND ((b.installation_id=? AND b.book_url=?) OR (?<>'' AND b.identity_key=?)) " +
            "ORDER BY COALESCE(p.read_at_ms, 0) DESC, b.added_at_ms ASC, b.book_id ASC",
            [.text(next.id), .text(next.installationId), .text(next.bookUrl), .text(next.identity), .text(next.identity)]
        ) { c in
            try decodeJoinedRecord(c, nodes: [])
        }
        guard !conflicts.isEmpty else { return (nil, []) }
        var inherited: (anchor: NovelAnchor, readAt: Date)?
        var removedIDs: [String] = []
        removedIDs.reserveCapacity(conflicts.count)
        for conflict in conflicts {
            if next.variables == nil {
                let nodes = try db.query(
                    "SELECT node_id,parent_id,prop_key,item_index,kind,bool_value,int_value,real_value,text_value " +
                    "FROM novel_book_variables WHERE book_id=? ORDER BY node_id",
                    [.text(conflict.id)]
                ) { try SQLiteValueTree.readNodeRow($0, offset: 0) }
                if !nodes.isEmpty { next.variables = try SQLiteValueTree.decode(nodes) }
            }
            if conflict.onShelf {
                if !next.onShelf {
                    next.onShelf = true
                    next.addedAt = conflict.addedAt
                } else {
                    next.addedAt = min(next.addedAt, conflict.addedAt)
                }
            }
            if next.onShelf {
                if let currentPin = next.pinnedAt, let conflictPin = conflict.pinnedAt {
                    next.pinnedAt = max(currentPin, conflictPin)
                } else {
                    next.pinnedAt = next.pinnedAt ?? conflict.pinnedAt
                }
            } else {
                next.pinnedAt = nil
            }
            if preserveProgress, inherited == nil, let anchor = conflict.anchor, let readAt = conflict.readAt {
                inherited = (anchor, readAt)
            }
            try db.execute("DELETE FROM novel_books WHERE book_id=?", [.text(conflict.id)])
            try SyncOutboxWriter.recordDelete(db, domain: "novel_book", entityKey: conflict.id)
            removedIDs.append(conflict.id)
        }
        return (inherited, removedIDs)
    }

    private static func findExisting(_ incoming: NovelBookStorageRecord, _ db: SQLiteConnection) throws -> NovelBookStorageRecord? {
        try db.queryOne(
            "SELECT \(bookSelectColumns),p.chapter_url,p.chapter_title,p.chapter_index,p.block_index,p.utf16_offset,p.ratio,p.read_at_ms,COALESCE(e.subline_ratio,0),COALESCE(e.in_title_zone,0) " +
            "FROM novel_books b LEFT JOIN novel_progress p ON p.book_id=b.book_id " +
            "LEFT JOIN ios_novel_progress_extras e ON e.book_id=p.book_id " +
            "WHERE b.book_id=? OR (b.installation_id=? AND b.book_url=?) " +
            "OR (?<>'' AND b.identity_key=?) ORDER BY CASE WHEN b.book_id=? THEN 0 WHEN b.installation_id=? AND b.book_url=? THEN 1 ELSE 2 END, " +
            "b.on_shelf DESC, COALESCE(p.read_at_ms, 0) DESC, b.added_at_ms DESC, b.book_id ASC LIMIT 1",
            [
                .text(incoming.id), .text(incoming.installationId), .text(incoming.bookUrl),
                .text(incoming.identity), .text(incoming.identity),
                .text(incoming.id), .text(incoming.installationId), .text(incoming.bookUrl)
            ],
            map: { try decodeJoinedRecord($0, nodes: []) }
        )
    }

    @discardableResult
    private static func pruneOrphanBook(_ id: String, _ db: SQLiteConnection) throws -> Bool {
        let keep = try db.queryOne(
            "SELECT CASE WHEN b.on_shelf = 1 OR EXISTS(SELECT 1 FROM novel_progress p WHERE p.book_id=b.book_id) THEN 1 ELSE 0 END " +
            "FROM novel_books b WHERE b.book_id=?",
            [.text(id)],
            map: { try $0.bool(0) }
        )
        if keep == false {
            try db.execute("DELETE FROM novel_books WHERE book_id=?", [.text(id)])
            return true
        }
        return false
    }

    static func saveSettings(_ settings: NovelReadingSettings, _ db: SQLiteConnection) throws {
        let values: [SQLiteValue] = [
            .integer(1),
            .text(settings.mode.rawValue),
            .real(settings.fontSize),
            .integer(settings.fontWeight),
            .text(settings.fontName),
            .real(settings.lineSpacing),
            .real(settings.paragraphSpacing),
            .real(settings.margin),
            .real(settings.contentWidth),
            .text(settings.conversion),
            .integer(settings.theme),
            .text(settings.foreground),
            .text(settings.background),
            .real(settings.automaticSpeed),
            settings.backgroundImage.map(SQLiteValue.blob) ?? .null,
        ]
        try db.upsert(
            "novel_reading_settings",
            columns: ["singleton"] + settingsColumns,
            values: values,
            key: ["singleton"]
        )
        try db.upsert("ios_novel_reading_extras",
                      columns: ["singleton_id", "brightness", "body_color", "popup_color", "top_margin", "bottom_margin",
                                "animate_duration_ms", "auto_read_mode", "click_area_mode"],
                      values: [.integer(1), .integer(settings.brightness), .text(settings.bodyColor), .text(settings.popupColor),
                               .real(settings.topMargin), .real(settings.bottomMargin), .integer(settings.animateDurationMs),
                               .text(settings.autoReadMode.rawValue), .text(settings.clickAreaMode.rawValue)],
                      key: ["singleton_id"])
        for mode in NovelClickAreaMode.allCases {
            let actions = mode == .threeZone ? settings.threeZoneActions : settings.nineGridActions
            for (index, action) in actions.enumerated() {
                try db.upsert("ios_novel_click_area_actions", columns: ["mode", "zone_index", "action"],
                              values: [.text(mode.rawValue), .integer(index), .text(action.rawValue)],
                              key: ["mode", "zone_index"])
            }
        }
        try SyncOutboxWriter.recordUpsert(db, domain: "novel_settings", entityKey: "singleton")
    }

    static func savePreferences(_ value: NovelPreferences, _ db: SQLiteConnection) throws {
        try db.upsert("ios_novel_preferences", columns: ["singleton_id", "auto_switch_source", "search_concurrency", "auto_switch_concurrency"],
                      values: [.integer(1), .bool(value.autoSwitchSource), .integer(value.searchConcurrency), .integer(value.autoSwitchConcurrency)], key: ["singleton_id"])
    }

    static func saveSearchPurifyRules(_ rules: [NovelSearchPurifyRule], _ db: SQLiteConnection) throws {
        if rules.isEmpty {
            try db.execute("DELETE FROM ios_novel_search_purify_rules")
            return
        }
        let placeholders = Array(repeating: "?", count: rules.count).joined(separator: ",")
        try db.execute(
            "DELETE FROM ios_novel_search_purify_rules WHERE rule_id NOT IN (\(placeholders))",
            rules.map { .text($0.id) }
        )
        for rule in rules {
            try db.upsert(
                "ios_novel_search_purify_rules",
                columns: ["rule_id", "name", "pattern", "replacement", "is_regex", "is_enabled", "sort_order"],
                values: [.text(rule.id), .text(rule.name), .text(rule.pattern), .text(rule.replacement),
                         .bool(rule.isRegex), .bool(rule.isEnabled), .integer(rule.order)],
                key: ["rule_id"]
            )
        }
    }

    static func saveRules(_ rules: [NovelRule], previous: [NovelRule]?, _ db: SQLiteConnection) throws {
        let nextIDs = Set(rules.map(\.id))
        if let previous {
            var prevByID: [String: (index: Int, rule: NovelRule)] = [:]
            for (index, item) in previous.enumerated() { prevByID[item.id] = (index, item) }
            for oldID in prevByID.keys where !nextIDs.contains(oldID) {
                try db.execute("DELETE FROM novel_rules WHERE rule_id=?", [.text(oldID)])
            }
            for (index, rule) in rules.enumerated() {
                if let old = prevByID[rule.id], old.index == index, old.rule == rule { continue }
                try upsertRule(rule, index: index, db)
            }
            try SyncOutboxWriter.recordUpsert(db, domain: "novel_settings", entityKey: "singleton")
        } else {
            if rules.isEmpty {
                try db.execute("DELETE FROM novel_rules")
            } else {
                let placeholders = Array(repeating: "?", count: rules.count).joined(separator: ",")
                try db.execute(
                    "DELETE FROM novel_rules WHERE rule_id NOT IN (\(placeholders))",
                    rules.map { .text($0.id) }
                )
                for (index, rule) in rules.enumerated() {
                    try upsertRule(rule, index: index, db)
                }
            }
            try SyncOutboxWriter.recordUpsert(db, domain: "novel_settings", entityKey: "singleton")
        }
    }

    private static func upsertRule(_ rule: NovelRule, index: Int, _ db: SQLiteConnection) throws {
        try db.upsert(
            "novel_rules",
            columns: ruleColumns,
            values: [
                .text(rule.id),
                .integer(index),
                .text(rule.name),
                .text(rule.group),
                .text(rule.pattern),
                .text(rule.replacement),
                .bool(rule.isRegex),
                .bool(rule.isEnabled),
                .bool(rule.scopeTitle),
                .bool(rule.scopeContent),
                .text(rule.scope),
                .text(rule.excludeScope),
                .integer(rule.order),
                .integer(rule.timeoutMillisecond),
            ],
            key: ["rule_id"]
        )
    }

    static func readSettings(_ db: SQLiteConnection) throws -> NovelReadingSettings {
        var settings = try db.queryOne(
            "SELECT s.mode,s.font_size,s.font_weight,s.font_family,s.line_spacing,s.paragraph_spacing," +
            "s.margin,s.content_width,s.conversion,s.theme,s.foreground,s.background,s.auto_speed,s.background_image_blob " +
            "FROM novel_reading_settings s " +
            "WHERE s.singleton=1"
        ) { cursor in
            var row = NovelReadingSettings()
            guard let mode = NovelReadingMode(rawValue: try cursor.text(0)) else { throw NovelError.corruptStorage }
            row.mode = mode
            row.fontSize = try cursor.double(1)
            row.fontWeight = try cursor.integer(2)
            row.fontName = try cursor.text(3)
            row.lineSpacing = try cursor.double(4)
            row.paragraphSpacing = try cursor.double(5)
            row.margin = try cursor.double(6)
            row.contentWidth = try cursor.double(7)
            row.conversion = try cursor.text(8)
            guard ["none", "simplified", "traditional"].contains(row.conversion) else { throw NovelError.corruptStorage }
            row.theme = try cursor.integer(9)
            guard NovelReadingSettings.themes.indices.contains(row.theme) else { throw NovelError.corruptStorage }
            row.foreground = try cursor.text(10)
            row.background = try cursor.text(11)
            row.automaticSpeed = try cursor.double(12)
            row.backgroundImage = try cursor.optionalBlob(13)
            return row
        } ?? NovelReadingSettings()
        try db.scan("SELECT brightness,body_color,popup_color,top_margin,bottom_margin,animate_duration_ms," +
                    "auto_read_mode,click_area_mode FROM ios_novel_reading_extras") { c in
            guard let auto = NovelAutoReadMode(rawValue: try c.text(6)),
                  let area = NovelClickAreaMode(rawValue: try c.text(7)) else { throw NovelError.corruptStorage }
            settings.brightness = try c.integer(0)
            settings.bodyColor = try c.text(1)
            settings.popupColor = try c.text(2)
            settings.topMargin = try c.double(3)
            settings.bottomMargin = try c.double(4)
            settings.animateDurationMs = try c.integer(5)
            settings.autoReadMode = auto
            settings.clickAreaMode = area
        }
        try db.scan("SELECT mode,zone_index,action FROM ios_novel_click_area_actions") { c in
            guard let mode = NovelClickAreaMode(rawValue: try c.text(0)),
                  let action = NovelClickZoneAction(rawValue: try c.text(2)) else { throw NovelError.corruptStorage }
            let index = try c.integer(1)
            switch mode {
            case .threeZone: settings.threeZoneActions[index] = action
            case .nineGrid: settings.nineGridActions[index] = action
            }
        }
        return settings
    }

    private static func decodeBookOnly(_ c: SQLiteCursor) throws -> NovelBookStorageRecord {
        NovelBookStorageRecord(
            id: try c.text(0),
            installationId: try c.text(1),
            bookUrl: try c.text(2),
            identity: try c.text(3),
            name: try c.text(4),
            author: try c.text(5),
            tocUrl: try c.text(6),
            coverUrl: try c.text(7),
            intro: try c.text(8),
            latestChapterTitle: try c.text(9),
            onShelf: try c.bool(10),
            pinnedAt: try c.optionalDateFromMillis(11),
            addedAt: try c.dateFromMillis(12),
            readAt: nil,
            anchor: nil,
            variables: nil
        )
    }

    private static func decodeJoinedRecord(_ c: SQLiteCursor, nodes: [SQLiteTreeNodeRow]) throws -> NovelBookStorageRecord {
        var record = try decodeBookOnly(c)
        if !nodes.isEmpty {
            record.variables = try SQLiteValueTree.decode(nodes)
        }
        let readAt = try c.optionalDateFromMillis(19)
        record.readAt = readAt
        if readAt != nil {
            record.anchor = NovelAnchor(
                chapterUrl: try c.text(13),
                chapterTitle: try c.text(14),
                chapterIndex: try c.integer(15),
                blockIndex: try c.integer(16),
                utf16Offset: try c.integer(17),
                ratio: try c.double(18),
                sublineRatio: try c.double(20),
                inTitleZone: try c.bool(21)
            )
        }
        return record
    }

    private static func saveBook(_ record: NovelBookStorageRecord, _ db: SQLiteConnection) throws {
        let values: [SQLiteValue] = [
            .text(record.id), .text(record.installationId), .text(record.bookUrl), .text(record.identity),
            .text(record.name), .text(record.author), .text(record.tocUrl), .text(record.coverUrl), .text(record.intro),
            .text(record.latestChapterTitle), .bool(record.onShelf),
            .optionalEpochMillis(record.pinnedAt), .epochMillis(record.addedAt),
        ]
        try db.upsert(
            "novel_books",
            columns: bookColumns,
            values: values,
            key: ["book_id"]
        )
        let previousNodes = try db.query(
            "SELECT \(SQLiteValueTree.selectColumns) FROM novel_book_variables WHERE book_id=? ORDER BY node_id",
            [.text(record.id)]
        ) { try SQLiteValueTree.readNodeRow($0) }
        let previous = previousNodes.isEmpty ? nil : try SQLiteValueTree.decode(previousNodes)
        guard previous != record.variables else { return }
        try db.execute("DELETE FROM novel_book_variables WHERE book_id=?", [.text(record.id)])
        if let variables = record.variables {
            let nodes = try SQLiteValueTree.rows(variables)
            for node in nodes {
                try db.execute(variableInsertSQL, [.text(record.id)] + node)
            }
        }
    }
}
