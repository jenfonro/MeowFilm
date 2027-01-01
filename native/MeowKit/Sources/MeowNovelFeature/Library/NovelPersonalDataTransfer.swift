import Foundation
import CoreFoundation
import MeowContracts
import MeowJSON
import MeowStorage
import MeowRuntime

public enum NovelPersonalDataTransfer {
    public struct ImportOutcome: Sendable {
        public let groups: [SettingsTransferGroupResult]
        public let booksChanged: Bool
        public init(groups: [SettingsTransferGroupResult], booksChanged: Bool) {
            self.groups = groups
            self.booksChanged = booksChanged
        }
    }

    public static func exportPersonalData(database: SQLiteDatabase) async throws -> [String: Any] {
        try await database.snapshot { db in
            let books = try db.query("""
                SELECT b.book_id,b.installation_id,b.book_url,b.identity_key,b.name,b.author,b.toc_url,b.cover_url,
                       b.intro,b.latest_chapter_title,b.on_shelf,b.pinned_at_ms,b.added_at_ms,
                       p.chapter_url,p.chapter_title,p.chapter_index,p.block_index,p.utf16_offset,p.ratio,p.read_at_ms,
                       e.subline_ratio,e.in_title_zone
                FROM novel_books b LEFT JOIN novel_progress p ON p.book_id=b.book_id
                LEFT JOIN ios_novel_progress_extras e ON e.book_id=b.book_id ORDER BY b.added_at_ms,b.book_id
                """) { c -> (String, [String: Any]) in
                let id = try c.text(0)
                var item: [String: Any] = ["bookId": id, "installationId": try c.text(1), "bookUrl": try c.text(2),
                    "identityKey": try c.text(3), "name": try c.text(4), "author": try c.text(5),
                    "tocUrl": try c.text(6), "coverUrl": try c.text(7), "intro": try c.text(8),
                    "latestChapterTitle": try c.text(9), "onShelf": try c.bool(10), "addedAtMs": try c.int64(12)]
                if let pinned = try c.optionalInt64(11) { item["pinnedAtMs"] = pinned }
                if let readAt = try c.optionalInt64(19) {
                    item["progress"] = ["chapterUrl": try c.text(13), "chapterTitle": try c.text(14),
                        "chapterIndex": try c.integer(15), "blockIndex": try c.integer(16), "utf16Offset": try c.integer(17),
                        "ratio": try c.double(18), "readAtMs": readAt, "sublineRatio": try c.optionalDouble(20) ?? 0,
                        "inTitleZone": try c.optionalBool(21) ?? false] as [String: Any]
                }
                let nodes = try db.query("SELECT \(SQLiteValueTree.selectColumns) FROM novel_book_variables WHERE book_id=? ORDER BY node_id", [.text(id)]) { try SQLiteValueTree.readNodeRow($0) }
                if !nodes.isEmpty { item["variables"] = Self.foundation(try SQLiteValueTree.decode(nodes)) }
                return (id, item)
            }
            return ["books": books.map(\.1)]
        }
    }

    public static func importPersonalData(_ fields: JSONObject.Fields, database: SQLiteDatabase) async throws -> ImportOutcome {
        guard let raw = fields["books"], !(raw is NSNull) else { return .init(groups: [], booksChanged: false) }
        guard let incoming = raw as? [Any] else {
            return .init(groups: [.init(domain: "personalData", group: "novel.books", unadopted: 1, unadoptedReasons: ["INVALID_GROUP"])], booksChanged: false)
        }
        if incoming.isEmpty {
            try await database.transaction { db in
                let deleted = try db.query("SELECT book_id FROM novel_books", map: { try $0.text(0) })
                try db.execute("DELETE FROM novel_books")
                for id in deleted { try SyncOutboxWriter.recordDelete(db, domain: "novel_book", entityKey: id) }
                try Self.bumpOwnerRevision(db, owner: "novel.library")
            }
            SyncOutboxWriter.notifyReady(domain: "novel_book")
            return .init(groups: [.init(domain: "personalData", group: "novel.books", removed: 1, explicitlyCleared: true, touched: true)], booksChanged: true)
        }
        var rejected = 0
        let rows: [[String: Any]] = incoming.compactMap { value in
            let f: [String: Any]
            if let d = value as? [String: Any] { f = d }
            else if let fields = value as? JSONObject.Fields { f = Dictionary(uniqueKeysWithValues: fields.map { ($0.key, $0.value) }) }
            else { rejected += 1; return nil }
            guard let id = f["bookId"] as? String, !id.isEmpty,
                  let installation = f["installationId"] as? String, !installation.isEmpty,
                  let url = f["bookUrl"] as? String, !url.isEmpty,
                  let name = f["name"] as? String, !name.isEmpty, let shelf = Self.boolean(f["onShelf"]) else { rejected += 1; return nil }
            var result = f
            result["bookId"] = id; result["installationId"] = installation; result["bookUrl"] = url; result["name"] = name; result["onShelf"] = shelf
            return result
        }
        try await database.transaction { db in
            for b in rows {
                let id = b["bookId"] as! String, installation = b["installationId"] as! String, url = b["bookUrl"] as! String
                let identity = b["identityKey"] as? String ?? ""
                let conflicts = try db.query("SELECT book_id FROM novel_books WHERE book_id=? OR (installation_id=? AND book_url=?) OR (?<>'' AND identity_key=?)", [.text(id),.text(installation),.text(url),.text(identity),.text(identity)]) { try $0.text(0) }
                let oldProgress = try db.queryOne("""
                    SELECT p.chapter_url,p.chapter_title,p.chapter_index,p.block_index,p.utf16_offset,p.ratio,p.read_at_ms,
                           coalesce(e.subline_ratio,0),coalesce(e.in_title_zone,0),p.book_id
                    FROM novel_books b JOIN novel_progress p ON p.book_id=b.book_id
                    LEFT JOIN ios_novel_progress_extras e ON e.book_id=b.book_id
                    WHERE b.book_id=? OR (b.installation_id=? AND b.book_url=?) OR (?<>'' AND b.identity_key=?)
                    ORDER BY p.read_at_ms DESC, CASE WHEN b.book_id=? THEN 0 ELSE 1 END LIMIT 1
                    """, [.text(id),.text(installation),.text(url),.text(identity),.text(identity),.text(id)]) { c in
                    (try c.text(0), try c.text(1), try c.integer(2), try c.integer(3), try c.integer(4), try c.double(5), try c.int64(6), try c.double(7), try c.bool(8), try c.text(9))
                }
                let progress = JSONObject.dict(b["progress"])
                let pRead = progress.flatMap { Self.int64($0["readAtMs"]) }
                let useIncoming = pRead != nil && (oldProgress == nil || pRead! >= oldProgress!.6)
                let variableSourceIDs = (conflicts.contains(id) ? [id] : []) + conflicts.filter { $0 != id }
                var preservedVariables: SQLiteTreeValue?
                for sourceID in variableSourceIDs {
                    let nodes = try db.query("SELECT \(SQLiteValueTree.selectColumns) FROM novel_book_variables WHERE book_id=? ORDER BY node_id", [.text(sourceID)]) { try SQLiteValueTree.readNodeRow($0) }
                    if !nodes.isEmpty { preservedVariables = try SQLiteValueTree.decode(nodes); break }
                }
                for conflict in conflicts where conflict != id {
                    try db.execute("DELETE FROM novel_books WHERE book_id=?", [.text(conflict)])
                    try SyncOutboxWriter.recordDelete(db, domain: "novel_book", entityKey: conflict)
                }
                func str(_ k: String, _ fallback: String = "") -> String { b[k] as? String ?? fallback }
                let pinned = Self.int64(b["pinnedAtMs"])
                let added = Self.int64(b["addedAtMs"]) ?? 0
                try db.execute("INSERT INTO novel_books(book_id,installation_id,book_url,identity_key,name,author,toc_url,cover_url,intro,latest_chapter_title,on_shelf,pinned_at_ms,added_at_ms) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(book_id) DO UPDATE SET installation_id=excluded.installation_id,book_url=excluded.book_url,identity_key=excluded.identity_key,name=excluded.name,author=excluded.author,toc_url=excluded.toc_url,cover_url=excluded.cover_url,intro=excluded.intro,latest_chapter_title=excluded.latest_chapter_title,on_shelf=excluded.on_shelf,pinned_at_ms=excluded.pinned_at_ms,added_at_ms=excluded.added_at_ms", [.text(id),.text(installation),.text(url),.text(identity),.text(str("name")),.text(str("author")),.text(str("tocUrl")),.text(str("coverUrl")),.text(str("intro")),.text(str("latestChapterTitle")),.integer((b["onShelf"] as! Bool) ? 1:0),.optional(pinned),.integer(added)])
                if useIncoming, let progress, let readAt = pRead {
                    let chapter = progress["chapterUrl"] as? String ?? "", title = progress["chapterTitle"] as? String ?? ""
                    let ci = Self.integer(progress["chapterIndex"]) ?? 0, bi = Self.integer(progress["blockIndex"]) ?? 0, offset = Self.integer(progress["utf16Offset"]) ?? 0
                    let ratio = min(1,max(0,Self.double(progress["ratio"]) ?? 0))
                    try db.execute("INSERT INTO novel_progress(book_id,chapter_url,chapter_title,chapter_index,block_index,utf16_offset,ratio,read_at_ms) VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(book_id) DO UPDATE SET chapter_url=excluded.chapter_url,chapter_title=excluded.chapter_title,chapter_index=excluded.chapter_index,block_index=excluded.block_index,utf16_offset=excluded.utf16_offset,ratio=excluded.ratio,read_at_ms=excluded.read_at_ms", [.text(id),.text(chapter),.text(title),.integer(Int64(ci)),.integer(Int64(bi)),.integer(Int64(offset)),.real(ratio),.integer(readAt)])
                    let subline = min(1,max(0,Self.double(progress["sublineRatio"]) ?? 0)), titleZone = Self.boolean(progress["inTitleZone"]) ?? false
                    try db.execute("INSERT INTO ios_novel_progress_extras(book_id,subline_ratio,in_title_zone) VALUES(?,?,?) ON CONFLICT(book_id) DO UPDATE SET subline_ratio=excluded.subline_ratio,in_title_zone=excluded.in_title_zone", [.text(id),.real(subline),.integer(titleZone ? 1:0)])
                }
                if !useIncoming, let oldProgress {
                    try db.execute("INSERT INTO novel_progress(book_id,chapter_url,chapter_title,chapter_index,block_index,utf16_offset,ratio,read_at_ms) VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(book_id) DO UPDATE SET chapter_url=excluded.chapter_url,chapter_title=excluded.chapter_title,chapter_index=excluded.chapter_index,block_index=excluded.block_index,utf16_offset=excluded.utf16_offset,ratio=excluded.ratio,read_at_ms=excluded.read_at_ms", [.text(id),.text(oldProgress.0),.text(oldProgress.1),.integer(oldProgress.2),.integer(oldProgress.3),.integer(oldProgress.4),.real(oldProgress.5),.integer(oldProgress.6)])
                    try db.execute("INSERT INTO ios_novel_progress_extras(book_id,subline_ratio,in_title_zone) VALUES(?,?,?) ON CONFLICT(book_id) DO UPDATE SET subline_ratio=excluded.subline_ratio,in_title_zone=excluded.in_title_zone", [.text(id),.real(oldProgress.7),.bool(oldProgress.8)])
                }
                if let variables = b["variables"], let tree = Self.tree(variables) {
                    try db.execute("DELETE FROM novel_book_variables WHERE book_id=?", [.text(id)])
                    for values in try SQLiteValueTree.rows(tree) { try db.execute("INSERT INTO novel_book_variables(book_id,\(SQLiteValueTree.columns.joined(separator:","))) VALUES(?,\(Array(repeating:"?",count:SQLiteValueTree.columns.count).joined(separator:",")))", [.text(id)] + values) }
                } else if let preservedVariables {
                    try db.execute("DELETE FROM novel_book_variables WHERE book_id=?", [.text(id)])
                    for values in try SQLiteValueTree.rows(preservedVariables) { try db.execute("INSERT INTO novel_book_variables(book_id,\(SQLiteValueTree.columns.joined(separator:","))) VALUES(?,\(Array(repeating:"?",count:SQLiteValueTree.columns.count).joined(separator:",")))", [.text(id)] + values) }
                }
                try SyncOutboxWriter.recordUpsert(db, domain: "novel_book", entityKey: id, availableAtMs: 0)
            }
            try Self.bumpOwnerRevision(db, owner: "novel.library")
        }
        if !rows.isEmpty { SyncOutboxWriter.notifyReady(domain: "novel_book") }
        return .init(groups: [.init(domain: "personalData", group: "novel.books", applied: rows.count, unadopted: rejected, unadoptedReasons: Array(repeating: "INVALID_BOOK", count: rejected), touched: !rows.isEmpty)], booksChanged: !rows.isEmpty)
    }

    private static func bumpOwnerRevision(_ db: SQLiteConnection, owner: String) throws {
        try db.execute(
            "INSERT INTO owner_revisions(owner, revision) VALUES(?, 1) ON CONFLICT(owner) DO UPDATE SET revision = revision + 1",
            [.text(owner)]
        )
    }

    private static func int64(_ raw: Any?) -> Int64? { if let n = raw as? JSONNumber { return Int64(n.literal) ?? n.exactDouble.flatMap(Int64.init(exactly:)) }; if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.int64Value }; return nil }
    private static func double(_ raw: Any?) -> Double? { if let n = raw as? JSONNumber { return n.exactDouble }; return (raw as? NSNumber)?.doubleValue }
    private static func integer(_ raw: Any?) -> Int? { int64(raw).flatMap(Int.init(exactly:)) }
    private static func boolean(_ raw: Any?) -> Bool? { if let n = raw as? Bool { return n }; if let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }; return nil }
    private static func foundation(_ value: SQLiteTreeValue) -> Any { switch value { case .null:return NSNull(); case .boolean(let b):return b; case .number(let n):return n; case .exactNumber(let n):return NSDecimalNumber(string: n); case .text(let s):return s; case .array(let a):return a.map(foundation); case .object(let o):return Dictionary(uniqueKeysWithValues:o.map{($0.name,foundation($0.value))}) } }
    private static func tree(_ value: Any) -> SQLiteTreeValue? { if value is NSNull { return .null }; if let n = value as? JSONNumber { return .exactNumber(n.literal) }; if let n = value as? NSNumber { return CFGetTypeID(n) == CFBooleanGetTypeID() ? .boolean(n.boolValue) : .number(n.doubleValue) }; if let s = value as? String { return .text(s) }; if let a = value as? [Any] { return .array(a.compactMap(tree)) }; if let f = value as? JSONObject.Fields { return .object(f.map{SQLiteTreeField($0.key, tree($0.value) ?? .null)}) }; if let d = value as? [String:Any] { return .object(d.map{SQLiteTreeField($0.key,tree($0.value) ?? .null)}) }; return nil }
}
