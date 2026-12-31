import Foundation
import MeowStorage

/// Atomic typed dirty-pointer writer for `sync_outbox_events` and `sync_tombstones`.
/// All business mutations write dirty pointers in the SAME SQLite transaction as their
/// primary tables and skip writing when `isApplyingRemote == true` (propagated across
/// `SQLiteDatabase.writeQueue` hops via `SQLiteSyncOutboxSuppression`) to prevent echo loops.
public enum SyncOutboxWriter {
    public static var isApplyingRemote: Bool {
        SQLiteSyncOutboxSuppression.isActive
    }

    public static func withApplyingRemote<T>(_ operation: () async throws -> T) async rethrows -> T {
        try await SQLiteSyncOutboxSuppression.withSuppressed(operation)
    }

    public static func setMutationHandler(_ handler: (@Sendable (String) -> Void)?) {
        SQLiteSyncOutboxSuppression.setMutationHandler(handler)
    }

    public static func notifyReady(domain: String) {
        SQLiteSyncOutboxSuppression.notifyReady(domain: domain)
    }

    public static func nowMillis() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    }

    public static func recordUpsert(
        _ db: SQLiteConnection,
        domain: String,
        entityKey: String,
        availableAtMs: Int64 = 0,
        nowMs: Int64? = nil
    ) throws {
        guard !isApplyingRemote else { return }
        let ts = nowMs ?? nowMillis()
        try db.execute(
            """
            INSERT INTO sync_outbox_events(domain, entity_key, op, state, available_at_ms, updated_at_ms)
            SELECT ?, ?, 'upsert', 'pending', ?, ?
            WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)
            """,
            [.text(domain), .text(entityKey), .integer(max(0, availableAtMs)), .integer(ts)]
        )
    }

    public static func recordDelete(
        _ db: SQLiteConnection,
        domain: String,
        entityKey: String,
        nowMs: Int64? = nil
    ) throws {
        guard !isApplyingRemote else { return }
        let ts = nowMs ?? nowMillis()
        try db.execute(
            """
            INSERT INTO sync_outbox_events(domain, entity_key, op, state, available_at_ms, updated_at_ms)
            SELECT ?, ?, 'delete', 'pending', 0, ?
            WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)
            """,
            [.text(domain), .text(entityKey), .integer(ts)]
        )
        try db.execute(
            """
            INSERT INTO sync_tombstones(domain, record_key, deleted_at_ms)
            SELECT ?, ?, ?
            WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)
            ON CONFLICT(domain, record_key) DO UPDATE SET deleted_at_ms = excluded.deleted_at_ms
            """,
            [.text(domain), .text(entityKey), .integer(ts)]
        )
    }

    /// G6-fix2 exact novel reading progress outbox write inside the same SQLite transaction as `novel_progress`.
    /// - `isFirstHistory == true`: writes `available_at_ms = 0` for immediate push.
    /// - Subsequent progress: queries latest `state = 'pending'` row for `('novel_book', bookID)`.
    ///   If none exists (including when previous window is already `inflight`), opens a new window `nowMs + 30_000`.
    ///   If a `pending` row exists, locks fixed window `MIN(prev_available_at_ms, nowMs + 30_000)`.
    public static func recordNovelProgress(
        _ db: SQLiteConnection,
        bookID: String,
        isFirstHistory: Bool,
        nowMs: Int64? = nil
    ) throws {
        guard !isApplyingRemote else { return }
        let ts = nowMs ?? nowMillis()
        if isFirstHistory {
            try recordUpsert(db, domain: "novel_book", entityKey: bookID, availableAtMs: 0, nowMs: ts)
            return
        }
        let nextWindow = ts + 30_000
        let prevPendingAvailable = try db.queryOne(
            """
            SELECT available_at_ms FROM sync_outbox_events
            WHERE domain = 'novel_book' AND entity_key = ? AND state = 'pending'
            ORDER BY seq DESC LIMIT 1
            """,
            [.text(bookID)],
            map: { try $0.int64(0) }
        )
        let availableAt = prevPendingAvailable.map { min($0, nextWindow) } ?? nextWindow
        try recordUpsert(db, domain: "novel_book", entityKey: bookID, availableAtMs: availableAt, nowMs: ts)
    }

    /// G6-fix2 explicit release: only pending rows with `available_at_ms > 0` are zeroed in place.
    @discardableResult
    public static func releasePending(
        _ db: SQLiteConnection,
        domain: String,
        entityKey: String
    ) throws -> Int {
        try db.execute(
            """
            UPDATE sync_outbox_events
            SET available_at_ms = 0
            WHERE domain = ? AND entity_key = ? AND state = 'pending' AND available_at_ms > 0
            """,
            [.text(domain), .text(entityKey)]
        )
    }
}
