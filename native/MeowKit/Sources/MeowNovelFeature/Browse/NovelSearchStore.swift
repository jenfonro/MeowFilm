import Foundation
import MeowStorage
import MeowRuntime
import CryptoKit

/// Each source owns its accumulated results and the cursor for its next successful page.
struct NovelSearchStore: Sendable {
    let database: SQLiteDatabase
    struct Key: Equatable, Sendable {
        let query: String
        let fingerprint: String
        var values: [SQLiteValue] { [.text(query), .text(fingerprint)] }
        init(query: String, sources: [NovelSource], rules: [NovelSearchPurifyRule]) {
            self.query = query
            var digest = SHA256()
            func feed(_ field: String) {
                digest.update(data: Data("\(field.utf8.count):\(field)".utf8))
            }
            for source in sources {
                feed(source.id); feed(String(source.revision)); feed(String(source.enabled)); feed(String(source.enabledSearch)); feed(String(source.actions.contains("search")))
            }
            for rule in rules {
                feed(rule.id); feed(rule.pattern); feed(rule.replacement); feed(String(rule.isRegex))
                feed(String(rule.isEnabled)); feed(String(rule.order))
            }
            fingerprint = digest.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    func purge() async throws {
        guard database.isAvailable else { return }
        try await database.transaction { db in
            _ = try db.execute("DELETE FROM cached_novel_search_queries WHERE expires_at_ms<=?", [.epochMillis(Date())])
        }
    }

    struct Page: Sendable {
        var books: [NovelBook] = []
        let next: Int
        let hasMore: Bool
    }

    func read(_ key: Key) async throws -> [String: Page] {
        guard database.isAvailable else { return [:] }
        return try await database.transaction { db in
            let now = SQLiteValue.epochMillis(Date())
            let predicate = "query_text=? AND sources_fingerprint=?"
            _ = try db.execute("DELETE FROM cached_novel_search_queries WHERE \(predicate) AND expires_at_ms<=?", key.values + [now])
            _ = try db.execute("UPDATE cached_novel_search_queries SET last_used_at_ms=? WHERE \(predicate)", [now] + key.values)
            var result: [String: Page] = [:]
            try db.scan("SELECT installation_id,next_page,has_more FROM cached_novel_search_sources WHERE \(predicate) AND completed=1", key.values) {
                result[try $0.text(0)] = try Page(next: $0.integer(1), hasMore: $0.bool(2))
            }
            try db.scan("""
                SELECT installation_id,book_url,name,author,cover_url,intro,toc_url,latest_chapter_title,kind_text,word_count
                FROM cached_novel_search_books WHERE \(predicate) ORDER BY position
                """, key.values) { c in
                var book = try NovelBook(installationId: c.text(0), bookUrl: c.text(1), name: c.text(2),
                    author: c.text(3), tocUrl: c.text(6), coverUrl: c.text(4), intro: c.text(5), latestChapterTitle: c.text(7))
                book.storedExtensions = ["kind": .string(try c.text(8)), "wordCount": .string(try c.text(9))]
                let nodes = try db.query("""
                    SELECT \(SQLiteValueTree.selectColumns) FROM cached_novel_search_book_variables
                    WHERE \(predicate) AND installation_id=? AND book_url=? ORDER BY node_id
                    """, key.values + [.text(book.installationId), .text(book.bookUrl)]) {
                    try SQLiteValueTree.readNodeRow($0)
                }
                if !nodes.isEmpty {
                    guard case .object(let fields) = try RuntimeValue(storageTree: SQLiteValueTree.decode(nodes)),
                          let variable = fields["variable"] else { throw SQLiteStorageError.corrupt }
                    book.variable = variable
                }
                result[book.installationId]?.books.append(book)
            }
            return result
        }
    }

    func write(_ key: Key, source: NovelSource, page: Int, hasMore: Bool, books: [NovelBook], refresh: Bool) async throws {
        guard database.isAvailable else { return }
        try await database.transaction { db in
            let now = Date()
            let stamp = SQLiteValue.epochMillis(now)
            let provider = key.values + [SQLiteValue.text(source.id)]
            let predicate = "query_text=? AND sources_fingerprint=? AND installation_id=?"
            _ = try db.execute("DELETE FROM cached_novel_search_queries WHERE expires_at_ms<=?", [stamp])
            let cursor = try db.queryOne("SELECT next_page FROM cached_novel_search_sources WHERE \(predicate)", provider) { try $0.integer(0) }
            if let cursor, cursor > page, !refresh { return }
            _ = try db.execute("""
                INSERT INTO cached_novel_search_queries VALUES(?,?,?,?,?,0)
                ON CONFLICT(query_text,sources_fingerprint) DO UPDATE SET updated_at_ms=excluded.updated_at_ms,
                    last_used_at_ms=excluded.last_used_at_ms,expires_at_ms=excluded.expires_at_ms
                """, key.values + [stamp, stamp, .epochMillis(now.addingTimeInterval(1800))])
            if refresh, cursor != nil {
                _ = try db.execute("DELETE FROM cached_novel_search_sources WHERE \(predicate)", provider)
            }
            _ = try db.execute("""
                INSERT INTO cached_novel_search_sources VALUES(?,?,?,?,?,?,1,NULL)
                ON CONFLICT(query_text,sources_fingerprint,installation_id) DO UPDATE SET
                    next_page=excluded.next_page,has_more=excluded.has_more
                """, provider + [.integer(source.revision), .integer(page + 1), .bool(hasMore)])
            let count = try db.queryOne("SELECT count(*) FROM cached_novel_search_books WHERE \(predicate)", provider) { try $0.integer(0) }!
            for (position, book) in books.enumerated().dropFirst(count) {
                let fields = [book.name, book.author, book.coverUrl, book.intro, book.tocUrl, book.latestChapterTitle,
                              book.storedExtensions["kind"]?.string ?? "", book.wordCount ?? ""]
                let values: [SQLiteValue] = [.text(book.installationId), .text(book.bookUrl), .integer(position), .integer(source.revision)]
                _ = try db.execute("INSERT INTO cached_novel_search_books VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                                   key.values + values + fields.map(SQLiteValue.text))
                if let variable = book.storedExtensions["variable"] {
                    let bookKey = key.values + [.text(book.installationId), .text(book.bookUrl)]
                    for row in try SQLiteValueTree.rows(RuntimeValue.object(["variable": variable]).storageTree) {
                        _ = try db.execute("INSERT INTO cached_novel_search_book_variables VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)",
                                           bookKey + row)
                    }
                }
            }
            _ = try db.execute("""
                UPDATE cached_novel_search_queries AS q SET estimated_bytes=(
                    SELECT coalesce(sum(length(CAST(query_text || sources_fingerprint || installation_id AS BLOB))+48),0)
                    FROM cached_novel_search_sources WHERE query_text=q.query_text AND sources_fingerprint=q.sources_fingerprint
                )+(
                    SELECT coalesce(sum(length(CAST(query_text || sources_fingerprint || installation_id || book_url ||
                        name || author || cover_url || intro || toc_url || latest_chapter_title || kind_text || word_count AS BLOB))+16),0)
                    FROM cached_novel_search_books WHERE query_text=q.query_text AND sources_fingerprint=q.sources_fingerprint
                )+(
                    SELECT coalesce(sum(length(CAST(query_text || sources_fingerprint || installation_id || book_url ||
                        kind || coalesce(prop_key,'') || coalesce(text_value,'') AS BLOB))+48),0)
                    FROM cached_novel_search_book_variables WHERE query_text=q.query_text AND sources_fingerprint=q.sources_fingerprint
                ) WHERE query_text=? AND sources_fingerprint=?
                """, key.values)
            _ = try db.execute("""
                DELETE FROM cached_novel_search_queries WHERE rowid IN (
                    SELECT rowid FROM (
                        SELECT rowid, row_number() OVER w AS n, sum(estimated_bytes) OVER w AS used
                        FROM cached_novel_search_queries WINDOW w AS (ORDER BY last_used_at_ms DESC, rowid DESC)
                    ) WHERE n > 48 OR used > 12582912)
                """)
        }
    }
}
