using System.Threading;

namespace MeowFilm.Platform.Storage;

/// <summary>
/// Same-transaction typed dirty-pointer sync outbox helpers (F7 + G6-fix2).
/// Shared across Platform, Capabilities, and App without reversing dependencies.
/// </summary>
public static class SyncOutboxHelper
{
    private static readonly AsyncLocal<int> ApplyingRemoteDepth = new();
    private static Action<string, string>? outboxCommitted;

    /// <summary>True when applying remote sync changes; suppresses local outbox feedback.</summary>
    public static bool IsApplyingRemote => ApplyingRemoteDepth.Value > 0;

    /// <summary>Enters a synchronous remote-apply suppression scope (used by NativeDatabase write lane).</summary>
    public static IDisposable BeginApplyingRemote()
    {
        ApplyingRemoteDepth.Value++;
        return new ApplyingRemoteScope();
    }

    private sealed class ApplyingRemoteScope : IDisposable
    {
        private int disposed;
        public void Dispose()
        {
            if (Interlocked.Exchange(ref disposed, 1) == 0)
                ApplyingRemoteDepth.Value = Math.Max(0, ApplyingRemoteDepth.Value - 1);
        }
    }

    /// <summary>Runs an async scope with remote-apply feedback suppression active.</summary>
    public static async Task<T> RunApplyingRemoteAsync<T>(Func<Task<T>> action)
    {
        ApplyingRemoteDepth.Value++;
        try { return await action().ConfigureAwait(false); }
        finally { ApplyingRemoteDepth.Value--; }
    }

    public static async Task RunApplyingRemoteAsync(Func<Task> action)
    {
        ApplyingRemoteDepth.Value++;
        try { await action().ConfigureAwait(false); }
        finally { ApplyingRemoteDepth.Value--; }
    }

    /// <summary>Registers the app-level callback invoked after a local outbox write commits.</summary>
    public static void SetOutboxCommittedCallback(Action<string, string>? callback) =>
        Volatile.Write(ref outboxCommitted, callback);

    /// <summary>Notifies the sync coordinator that a domain/entity outbox dirty pointer is ready.</summary>
    public static void NotifyCommitted(string domain, string entityKey)
    {
        if (IsApplyingRemote) return;
        Volatile.Read(ref outboxCommitted)?.Invoke(domain, entityKey);
    }

    /// <summary>
    /// Inserts a typed dirty-pointer row into sync_outbox_events inside the caller's active SQLite transaction.
    /// When op == "delete", also upserts sync_tombstones in the same transaction.
    /// </summary>
    public static void EnqueueInTransaction(
        DatabaseSession db,
        string domain,
        string entityKey,
        string op = "upsert",
        long availableAtMs = 0,
        long? updatedAtMs = null)
    {
        if (IsApplyingRemote) return;
        long nowMs = updatedAtMs ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        int inserted = db.Execute("""
            INSERT INTO sync_outbox_events(domain,entity_key,op,state,available_at_ms,updated_at_ms)
            SELECT $domain,$key,$op,'pending',$available,$updated
            WHERE EXISTS (SELECT 1 FROM sync_profile WHERE singleton = 1 AND enabled = 1)
            """,
            ("$domain", domain),
            ("$key", entityKey),
            ("$op", op == "delete" ? "delete" : "upsert"),
            ("$available", Math.Max(0L, availableAtMs)),
            ("$updated", nowMs));

        if (inserted > 0 && op == "delete")
        {
            db.Execute("""
                INSERT INTO sync_tombstones(domain,record_key,deleted_at_ms)
                VALUES($domain,$key,$deletedAt)
                ON CONFLICT(domain,record_key) DO UPDATE SET deleted_at_ms=excluded.deleted_at_ms
                """,
                ("$domain", domain),
                ("$key", entityKey),
                ("$deletedAt", nowMs));
        }
    }

    /// <summary>
    /// R2-04: Inserts a dirty-pointer row ONLY when sync_profile is enabled in server admin mode
    /// (used for admin-only shared metadata such as cat port/providers/mappings).
    /// </summary>
    public static void EnqueueAdminOnlyInTransaction(
        DatabaseSession db,
        string domain,
        string entityKey,
        string op = "upsert",
        long availableAtMs = 0,
        long? updatedAtMs = null)
    {
        if (IsApplyingRemote) return;
        long nowMs = updatedAtMs ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        db.Execute("""
            INSERT INTO sync_outbox_events(domain,entity_key,op,state,available_at_ms,updated_at_ms)
            SELECT $domain,$key,$op,'pending',$available,$updated
            WHERE EXISTS (
                SELECT 1 FROM sync_profile
                WHERE singleton = 1 AND enabled = 1 AND mode = 'server' AND server_role = 'admin'
            )
            """,
            ("$domain", domain),
            ("$key", entityKey),
            ("$op", op == "delete" ? "delete" : "upsert"),
            ("$available", Math.Max(0L, availableAtMs)),
            ("$updated", nowMs));
    }

    /// <summary>
    /// G6-fix2 throttled outbox write for novel_book progress updates (30s fixed window):
    /// - First reading history: available_at_ms = 0 (push immediately);
    /// - Subsequent progress updates: query latest pending row; if none (or previous window is inflight), write nowMs + 30_000;
    ///   if pending row exists, write MIN(prev_available_at_ms, nowMs + 30_000).
    /// </summary>
    public static bool EnqueueNovelProgressInTransaction(
        DatabaseSession db,
        string bookId,
        bool isFirstHistory,
        long? nowMsOverride = null)
    {
        if (IsApplyingRemote) return false;
        long nowMs = nowMsOverride ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        long availableAtMs;
        if (isFirstHistory)
        {
            availableAtMs = 0;
        }
        else
        {
            long windowEnd = nowMs + 30_000L;
            if (db.TryQuerySingle("""
                SELECT available_at_ms FROM sync_outbox_events
                WHERE domain='novel_book' AND entity_key=$key AND state='pending'
                ORDER BY seq DESC LIMIT 1
                """, r => r.GetInt64(0), out long prevAvailable, ("$key", bookId)))
            {
                availableAtMs = Math.Min(prevAvailable, windowEnd);
            }
            else
            {
                availableAtMs = windowEnd;
            }
        }
        EnqueueInTransaction(db, "novel_book", bookId, "upsert", availableAtMs, nowMs);
        return availableAtMs == 0;
    }

    /// <summary>
    /// G6-fix2 explicit release: zeros available_at_ms ONLY for pending rows with available_at_ms > 0.
    /// </summary>
    public static Task<bool> ReleasePendingThrottleAsync(
        IStorageDatabase database,
        string domain,
        string entityKey,
        CancellationToken token = default) =>
        database.WriteAsync(db =>
            db.Execute("""
                UPDATE sync_outbox_events
                SET available_at_ms = 0
                WHERE domain = $domain AND entity_key = $key AND state = 'pending' AND available_at_ms > 0
                """,
                ("$domain", domain),
                ("$key", entityKey)) > 0, token);

    /// <summary>
    /// G6-fix2 atomic claim inside a single short BEGIN IMMEDIATE transaction:
    /// Re-checks latest row (state == 'pending' && available_at_ms <= nowMs), projects authoritative data via callback,
    /// and marks seq <= latest.seq as state = 'inflight'.
    /// </summary>
    public static Task<SyncClaimedOutboxKey<T>?> ClaimAndProjectAsync<T>(
        IStorageDatabase database,
        string domain,
        string entityKey,
        long nowMs,
        Func<DatabaseSession, string, T?> project,
        CancellationToken token = default) =>
        database.WriteAsync<SyncClaimedOutboxKey<T>?>(db =>
        {
            if (!db.TryQuerySingle("""
                SELECT seq, op, state, available_at_ms, updated_at_ms
                FROM sync_outbox_events
                WHERE domain = $domain AND entity_key = $key
                ORDER BY seq DESC LIMIT 1
                """,
                r => (Seq: r.GetInt64(0), Op: r.GetString(1), State: r.GetString(2), AvailableAtMs: r.GetInt64(3), UpdatedAtMs: r.GetInt64(4)),
                out var latest,
                ("$domain", domain),
                ("$key", entityKey)))
            {
                return null;
            }
            if (latest.State != "pending" || latest.AvailableAtMs > nowMs)
            {
                return null;
            }
            T? projected = latest.Op == "delete" ? default : project(db, latest.Op);
            string effectiveOp = latest.Op == "delete" || projected is null ? "delete" : "upsert";
            db.Execute("""
                UPDATE sync_outbox_events
                SET state = 'inflight'
                WHERE domain = $domain AND entity_key = $key AND seq <= $maxSeq
                """,
                ("$domain", domain),
                ("$key", entityKey),
                ("$maxSeq", latest.Seq));
            return new SyncClaimedOutboxKey<T>(domain, entityKey, effectiveOp, latest.Seq, latest.UpdatedAtMs, projected);
        }, token);

    /// <summary>Reverts inflight outbox rows back to pending if push delivery fails.</summary>
    public static Task RevertInflightAsync(
        IStorageDatabase database,
        IReadOnlyList<(string Domain, string EntityKey, long MaxSeqIncluded)> items,
        CancellationToken token = default)
    {
        if (items.Count == 0) return Task.CompletedTask;
        return database.WriteAsync(db =>
        {
            foreach (var (domain, entityKey, maxSeq) in items)
            {
                if (maxSeq <= 0) continue;
                db.Execute("""
                    UPDATE sync_outbox_events
                    SET state = 'pending'
                    WHERE domain = $domain AND entity_key = $key AND seq <= $maxSeq AND state = 'inflight'
                    """,
                    ("$domain", domain),
                    ("$key", entityKey),
                    ("$maxSeq", maxSeq));
            }
            return true;
        }, token);
    }

    /// <summary>Checks inside an active transaction whether a key has any unacked local outbox rows (seq > afterSeq).</summary>
    public static bool HasNewerOutboxInTransaction(
        DatabaseSession db,
        string domain,
        string entityKey,
        long afterSeq = 0) =>
        db.Scalar<long?>(
            "SELECT 1 FROM sync_outbox_events WHERE domain=$domain AND entity_key=$key AND seq>$seq LIMIT 1",
            ("$domain", domain), ("$key", entityKey), ("$seq", afterSeq)) is not null;

    /// <summary>Checks whether a key has any newer unacked local outbox rows (seq > afterSeq).</summary>
    public static Task<bool> HasNewerOutboxAsync(
        IStorageDatabase database,
        string domain,
        string entityKey,
        long afterSeq = 0,
        CancellationToken token = default) =>
        database.ReadAsync(db => HasNewerOutboxInTransaction(db, domain, entityKey, afterSeq), token);

    /// <summary>Queries the earliest future pending outbox wake timestamp (> nowMs), or null if none.</summary>
    public static Task<long?> GetNextPendingAvailableAtMsAsync(
        IStorageDatabase database,
        long nowMs,
        CancellationToken token = default) =>
        database.ReadAsync(db =>
            db.Scalar<long?>(
                "SELECT MIN(available_at_ms) FROM sync_outbox_events WHERE state='pending' AND available_at_ms > $now",
                ("$now", nowMs)), token);

    /// <summary>Checks whether any pending outbox row is already ready to push (available_at_ms <= nowMs).</summary>
    public static Task<bool> HasReadyPendingOutboxAsync(
        IStorageDatabase database,
        long nowMs,
        CancellationToken token = default) =>
        database.ReadAsync(db =>
            db.Scalar<long?>(
                "SELECT 1 FROM sync_outbox_events WHERE state='pending' AND available_at_ms <= $now LIMIT 1",
                ("$now", nowMs)) is not null, token);

    /// <summary>
    /// #22: Atomically claims all ready pending outbox keys for an admin shared domain inside one BEGIN IMMEDIATE transaction,
    /// ALWAYS projecting the full authoritative shared config snapshot (even when triggered by op='delete' on the last item)
    /// and reading the current expectedSha256 cursor from sync_domain_cursors in the same transaction.
    /// </summary>
    public static Task<SyncClaimedAdminShared<T>?> ClaimAdminSharedDomainAsync<T>(
        IStorageDatabase database,
        string domain,
        long nowMs,
        Func<DatabaseSession, T> projectFullSnapshot,
        CancellationToken token = default) =>
        database.WriteAsync<SyncClaimedAdminShared<T>?>(db =>
        {
            var latestRows = db.Query("""
                SELECT entity_key, MAX(seq) AS max_seq
                FROM sync_outbox_events
                WHERE domain = $domain
                GROUP BY entity_key
                """,
                r => (EntityKey: r.GetString(0), MaxSeq: r.GetInt64(1)),
                ("$domain", domain));

            var claimedKeys = new List<(string Domain, string EntityKey, long MaxSeqIncluded)>();
            foreach (var (entityKey, maxSeq) in latestRows)
            {
                if (!db.TryQuerySingle("""
                    SELECT state, available_at_ms
                    FROM sync_outbox_events
                    WHERE domain = $domain AND entity_key = $key AND seq = $seq
                    """,
                    r => (State: r.GetString(0), AvailableAtMs: r.GetInt64(1)),
                    out var latest,
                    ("$domain", domain), ("$key", entityKey), ("$seq", maxSeq)))
                    continue;
                if (latest.State != "pending" || latest.AvailableAtMs > nowMs)
                    continue;

                db.Execute("""
                    UPDATE sync_outbox_events
                    SET state = 'inflight'
                    WHERE domain = $domain AND entity_key = $key AND seq <= $maxSeq
                    """,
                    ("$domain", domain), ("$key", entityKey), ("$maxSeq", maxSeq));
                claimedKeys.Add((domain, entityKey, maxSeq));
            }

            if (claimedKeys.Count == 0)
                return null;

            T snapshot = projectFullSnapshot(db);
            string? expectedSha = db.Scalar<string>(
                "SELECT remote_cursor FROM sync_domain_cursors WHERE domain = $d",
                ("$d", "shared." + domain));
            return new SyncClaimedAdminShared<T>(domain, snapshot, expectedSha, claimedKeys);
        }, token);
}

public sealed record SyncClaimedOutboxKey<T>(
    string Domain,
    string EntityKey,
    string Op,
    long MaxSeqIncluded,
    long UpdatedAtMs,
    T? Payload);

public sealed record SyncClaimedAdminShared<T>(
    string Domain,
    T Snapshot,
    string? ExpectedSha256,
    IReadOnlyList<(string Domain, string EntityKey, long MaxSeqIncluded)> ClaimedKeys);
