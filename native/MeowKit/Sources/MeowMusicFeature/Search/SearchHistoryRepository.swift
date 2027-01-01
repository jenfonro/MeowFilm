// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CoreFoundation
import MeowStorage
import MeowContracts
import MeowJSON

#if os(iOS) || os(macOS)
public struct SearchHistoryTransferEntry: Sendable {
    public let query: String
    public let usedAtMs: Int64
    public init(query: String, usedAtMs: Int64) { self.query = query; self.usedAtMs = usedAtMs }
}

public struct SearchHistoryTransferBatch: Sendable {
    public let entries: [SearchHistoryTransferEntry]
    public let unadopted: Int
    public let unadoptedReasons: [String]
    public let explicitlyCleared: Bool
    public init(entries: [SearchHistoryTransferEntry], unadopted: Int, unadoptedReasons: [String], explicitlyCleared: Bool) {
        self.entries = entries; self.unadopted = unadopted; self.unadoptedReasons = unadoptedReasons; self.explicitlyCleared = explicitlyCleared
    }
}

public enum SearchHistoryRepository {
    public static func load(_ db: SQLiteConnection) throws -> [SearchHistoryEntry] {
        try db.query(
            "SELECT query_text FROM ios_search_history ORDER BY used_at_ms DESC, query_text"
        ) { cursor in
            SearchHistoryEntry(text: try cursor.text(0))
        }
    }

    public static func record(_ keyword: String, _ db: SQLiteConnection) throws -> [SearchHistoryEntry] {
        try db.execute(
            "INSERT INTO ios_search_history(query_text, used_at_ms) VALUES(?, ?) " +
            "ON CONFLICT(query_text) DO UPDATE SET used_at_ms=excluded.used_at_ms",
            [.text(keyword), .epochMillis(Date())]
        )
        return try load(db)
    }

    public static func remove(_ keyword: String, _ db: SQLiteConnection) throws -> [SearchHistoryEntry] {
        try db.execute("DELETE FROM ios_search_history WHERE query_text = ?", [.text(keyword)])
        return try load(db)
    }

    public static func exportTransferFields(_ db: SQLiteConnection) throws -> [SearchHistoryTransferEntry] {
        try db.query("SELECT query_text, used_at_ms FROM ios_search_history ORDER BY used_at_ms DESC, query_text") { cursor in
            SearchHistoryTransferEntry(query: try cursor.text(0), usedAtMs: try cursor.int64(1))
        }
    }

    public static func parseTransferFields(_ rows: [Any]) -> SearchHistoryTransferBatch {
        guard !rows.isEmpty else { return SearchHistoryTransferBatch(entries: [], unadopted: 0, unadoptedReasons: [], explicitlyCleared: true) }
        var entries: [SearchHistoryTransferEntry] = []
        var reasons: [String] = []
        for value in rows {
            let query: String?
            let usedAt: Int64?
            if let fields = value as? JSONObject.Fields {
                query = fields.string("query")
                usedAt = exactInt64(fields["usedAtMs"])
            } else if let row = value as? [String: Any] {
                query = row["query"] as? String
                usedAt = exactInt64(row["usedAtMs"])
            } else {
                query = nil
                usedAt = nil
            }
            guard let query, let usedAt, usedAt >= 0 else {
                reasons.append("malformed search history entry")
                continue
            }
            let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedQuery.isEmpty else {
                reasons.append("empty search query")
                continue
            }
            entries.append(SearchHistoryTransferEntry(query: normalizedQuery, usedAtMs: usedAt))
        }
        return SearchHistoryTransferBatch(entries: entries, unadopted: reasons.count, unadoptedReasons: reasons, explicitlyCleared: false)
    }

    public static func importTransferFields(_ rows: [Any], _ db: SQLiteConnection) throws -> SettingsTransferGroupResult {
        let batch = parseTransferFields(rows)
        return try SQLiteDatabase.transaction(db) { try importTransferBatch(batch, $0) }
    }

    public static func importTransferBatch(_ batch: SearchHistoryTransferBatch, _ db: SQLiteConnection) throws -> SettingsTransferGroupResult {
        if batch.explicitlyCleared {
            let removed = try db.execute("DELETE FROM ios_search_history")
            return SettingsTransferGroupResult(domain: "personalData", group: "searchHistory", removed: removed,
                                               explicitlyCleared: true, touched: true)
        }
        var applied = 0
        var unchanged = 0
        for entry in batch.entries {
            let prior = try db.queryOne("SELECT used_at_ms FROM ios_search_history WHERE query_text = ?", [.text(entry.query)]) { try $0.int64(0) }
            if let prior, prior >= entry.usedAtMs {
                unchanged += 1
            } else {
                try db.execute("INSERT INTO ios_search_history(query_text, used_at_ms) VALUES(?, ?) ON CONFLICT(query_text) DO UPDATE SET used_at_ms=max(used_at_ms, excluded.used_at_ms)", [.text(entry.query), .integer(entry.usedAtMs)])
                applied += 1
            }
        }
        return SettingsTransferGroupResult(domain: "personalData", group: "searchHistory", applied: applied,
                                            unchanged: unchanged, unadopted: batch.unadopted,
                                            unadoptedReasons: batch.unadoptedReasons, touched: applied > 0)
    }

    private static func exactInt64(_ value: Any?) -> Int64? {
        if let number = value as? JSONNumber {
            if let integer = Int64(number.literal) { return integer }
            guard let exact = number.exactDouble, exact.rounded(.towardZero) == exact else { return nil }
            return Int64(exactly: exact)
        }
        if let value = value as? Int64 { return value }
        if let value = value as? Int { return Int64(exactly: value) }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return Int64(exactly: number.doubleValue)
        }
        return nil
    }

    public static func clear(_ db: SQLiteConnection) throws {
        try db.execute("DELETE FROM ios_search_history")
    }
}
#endif
