using System.Collections.Frozen;
using System.Collections.Concurrent;
using MeowFilm.Core.Debug;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Desktop.Artwork;

/// <summary>
/// Global SQLite-indexed disk store for decoded-source image bytes across all domains.
/// All disk file I/O executes strictly outside SQLite write transactions.
/// </summary>
public sealed class SQLiteArtworkDiskStore : IAsyncDisposable
{
    public const int MaximumEntryBytes = ArtworkService.MaximumCacheEntryBytes;
    private const string StorageOwner = "artwork.images";

    private readonly IStorageDatabase cacheDatabase;
    private readonly RawResourceDirectory files;
    private readonly SemaphoreSlim writes = new(1, 1);
    private readonly object gate = new();
    private readonly CancellationTokenSource lifetime = new();
    private readonly ConcurrentDictionary<string, long> pendingTouches = new(StringComparer.Ordinal);
    private readonly object touchGate = new();
    private CancellationTokenSource? touchDelay;
    private CancellationTokenSource activeScope;
    private TaskCompletionSource drained = Completed();
    private Task? disposal;
    private long limitBytes;
    private int activeWork;
    private int cachedEntryCount;
    private long cachedTotalBytes;
    private bool recovered, closed, statsLoaded;

    public SQLiteArtworkDiskStore(IStorageDatabase cacheDatabase, string productRoot, long initialLimitBytes = 0)
    {
        ArgumentNullException.ThrowIfNull(cacheDatabase);
        ArgumentException.ThrowIfNullOrWhiteSpace(productRoot);
        this.cacheDatabase = cacheDatabase;
        files = new RawResourceDirectory(productRoot, "artwork");
        limitBytes = initialLimitBytes <= 0 ? 0L : initialLimitBytes;
        activeScope = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        _ = HydrateStatsOnceAsync();
    }

    private static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    private static TaskCompletionSource Completed()
    {
        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        tcs.SetResult();
        return tcs;
    }

    private (CancellationToken Token, bool Entered) TryEnterWork(out TaskCompletionSource? currentDrain)
    {
        lock (gate)
        {
            if (closed)
            {
                currentDrain = null;
                return (CancellationToken.None, false);
            }
            if (activeWork++ == 0)
                drained = new(TaskCreationOptions.RunContinuationsAsynchronously);
            currentDrain = drained;
            return (activeScope.Token, true);
        }
    }

    private void LeaveWork()
    {
        lock (gate)
        {
            if (--activeWork == 0)
                drained.TrySetResult();
        }
    }

    public async Task SetLimitMegabytesAsync(int limitMb, CancellationToken cancellationToken = default)
    {
        long nextLimit = limitMb <= 0 ? 0L : limitMb * 1024L * 1024L;
        Volatile.Write(ref limitBytes, nextLimit);
        if (nextLimit <= 0) return;

        var (scopeToken, entered) = TryEnterWork(out _);
        if (!entered) return;
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, scopeToken);
        bool lockEntered = false;
        try
        {
            await writes.WaitAsync(linked.Token).ConfigureAwait(false);
            lockEntered = true;
            var batch = pendingTouches.ToArray();
            var (toDelete, stats) = await cacheDatabase.WriteAsync(db =>
            {
                ApplyTouches(db, batch);
                var candidates = new HashSet<string>(StringComparer.Ordinal);
                TrimExcess(db, Volatile.Read(ref limitBytes), candidates);
                var unreferenced = FilterUnreferenced(db, candidates);
                return (unreferenced, ReadStats(db));
            }, linked.Token, commit: commit =>
            {
                if (scopeToken.IsCancellationRequested || closed)
                    throw new OperationCanceledException(scopeToken);
                commit();
            }).ConfigureAwait(false);
            PublishStats(stats);
            ConsumeTouches(batch);

            foreach (var id in toDelete)
                files.Delete(id);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (OperationCanceledException)
        {
            // Superseded by ClearAsync or DisposeAsync.
        }
        catch (StorageException error) when (error.Error == StorageError.Closed)
        {
        }
        finally
        {
            if (lockEntered) writes.Release();
            LeaveWork();
        }
    }

    public async Task<byte[]?> ReadAsync(string resourceKey, CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(resourceKey)) return null;
        CancellationToken scopeToken;
        lock (gate)
        {
            if (closed) return null;
            scopeToken = activeScope.Token;
        }
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, scopeToken);
        try
        {
            var row = await cacheDatabase.ReadSnapshotAsync(db =>
            {
                return db.TryQuerySingle(
                    "SELECT filename, bytes, updated_at_ms FROM cached_images WHERE resource_key=$key",
                    r => (Filename: r.GetString(0), Bytes: r.GetInt64(1), UpdatedAt: r.GetInt64(2)),
                    out var hit,
                    ("$key", resourceKey))
                    ? ((string Filename, int Bytes, long UpdatedAt)?)hit
                    : null;
            }, linked.Token).ConfigureAwait(false);

            if (row is not { } entry) return null;

            var data = files.Read(entry.Filename, entry.Bytes);
            if (data is null)
            {
                TrackSelfHealDelete(resourceKey, entry.Filename);
                return null;
            }

            long now = Now;
            if (now - entry.UpdatedAt > 60_000)
                TrackTouch(resourceKey, now);

            return data;
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (OperationCanceledException)
        {
            return null;
        }
        catch (StorageException error) when (error.Error == StorageError.Closed) { return null; }
        catch (StorageException error)
        {
            DebugLog.Warn(DebugCategories.Storage, "artwork.disk", "read.failed", new { resourceKey, code = error.Error.ToString() }, error: error);
            throw;
        }
    }

    public void EnqueueWrite(string resourceKey, byte[] encoded)
    {
        if (string.IsNullOrWhiteSpace(resourceKey) || encoded.Length is <= 0 or > MaximumEntryBytes)
            return;
        var (scopeToken, entered) = TryEnterWork(out _);
        if (!entered) return;
        _ = Task.Run(async () =>
        {
            try
            {
                await WriteCoreAsync(resourceKey, encoded, scopeToken).ConfigureAwait(false);
            }
            catch (OperationCanceledException) { }
            catch (StorageException error) when (error.Error == StorageError.Closed) { }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.Storage, "artwork.disk", "write.failed",
                    new { resourceKey }, error: error);
            }
            finally
            {
                LeaveWork();
            }
        });
    }

    public async Task WriteAsync(string resourceKey, byte[] encoded, CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(resourceKey) || encoded.Length is <= 0 or > MaximumEntryBytes)
            return;
        var (scopeToken, entered) = TryEnterWork(out _);
        if (!entered) return;
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, scopeToken);
        try
        {
            await WriteCoreAsync(resourceKey, encoded, linked.Token).ConfigureAwait(false);
        }
        finally
        {
            LeaveWork();
        }
    }

    private async Task WriteCoreAsync(string resourceKey, byte[] encoded, CancellationToken token)
    {
        bool lockEntered = false;
        string? newlyCreated = null;
        try
        {
            await writes.WaitAsync(token).ConfigureAwait(false);
            lockEntered = true;
            await RecoverOnceAsync(token).ConfigureAwait(false);
            token.ThrowIfCancellationRequested();

            newlyCreated = await files.WriteAsync(encoded, token).ConfigureAwait(false);
            string committedFile = newlyCreated;

            var batch = pendingTouches.ToArray();
            var (toDelete, stats) = await cacheDatabase.WriteAsync(db =>
            {
                ApplyTouches(db, batch);
                var candidates = new HashSet<string>(StringComparer.Ordinal);
                if (db.TryQuerySingle(
                    "SELECT filename FROM cached_images WHERE resource_key=$key AND filename<>$file",
                    r => r.GetString(0),
                    out var oldFile,
                    ("$key", resourceKey), ("$file", committedFile)))
                {
                    candidates.Add(oldFile);
                }

                db.Execute("""
                    INSERT INTO cached_images(resource_key, filename, bytes, updated_at_ms)
                    VALUES($key, $file, $bytes, $at)
                    ON CONFLICT(resource_key) DO UPDATE SET
                        filename = excluded.filename,
                        bytes = excluded.bytes,
                        updated_at_ms = excluded.updated_at_ms
                    """,
                    ("$key", resourceKey), ("$file", committedFile), ("$bytes", encoded.Length), ("$at", Now));

                TrimExcess(db, Volatile.Read(ref limitBytes), candidates);
                var unreferenced = FilterUnreferenced(db, candidates);
                return (unreferenced, ReadStats(db));
            }, token, commit: commit =>
            {
                if (token.IsCancellationRequested || closed)
                    throw new OperationCanceledException(token);
                commit();
            }).ConfigureAwait(false);
            PublishStats(stats);
            ConsumeTouches(batch);

            newlyCreated = null;
            foreach (var id in toDelete)
                files.Delete(id);
        }
        catch
        {
            if (newlyCreated is not null)
                files.Delete(newlyCreated);
            throw;
        }
        finally
        {
            if (lockEntered) writes.Release();
        }
    }

    public async Task RemoveAsync(string resourceKey, CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(resourceKey)) return;
        var (scopeToken, entered) = TryEnterWork(out _);
        if (!entered) return;
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, scopeToken);
        bool lockEntered = false;
        try
        {
            await writes.WaitAsync(linked.Token).ConfigureAwait(false);
            lockEntered = true;
            var (toDelete, stats) = await cacheDatabase.WriteAsync(db =>
            {
                var candidates = db.Query(
                    "SELECT filename FROM cached_images WHERE resource_key=$key",
                    r => r.GetString(0),
                    ("$key", resourceKey)).ToHashSet(StringComparer.Ordinal);
                db.Execute("DELETE FROM cached_images WHERE resource_key=$key", ("$key", resourceKey));
                var unreferenced = FilterUnreferenced(db, candidates);
                return (unreferenced, ReadStats(db));
            }, linked.Token, commit: commit =>
            {
                if (scopeToken.IsCancellationRequested || closed)
                    throw new OperationCanceledException(scopeToken);
                commit();
            }).ConfigureAwait(false);
            PublishStats(stats);

            foreach (var id in toDelete)
                files.Delete(id);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (OperationCanceledException) { }
        catch (StorageException error) when (error.Error == StorageError.Closed) { }
        finally
        {
            if (lockEntered) writes.Release();
            LeaveWork();
        }
    }

    public async Task ClearAsync(CancellationToken cancellationToken = default)
    {
        CancellationTokenSource priorScope;
        Task drain;
        lock (gate)
        {
            if (closed) return;
            priorScope = activeScope;
            activeScope = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            drain = drained.Task;
        }
        try { priorScope.Cancel(); }
        catch (ObjectDisposedException) { }

        await drain.WaitAsync(cancellationToken).ConfigureAwait(false);
        priorScope.Dispose();
        await FlushTouchesAsync(cancellationToken).ConfigureAwait(false);

        await writes.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            await cacheDatabase.WriteAsync(db =>
            {
                db.Execute("DELETE FROM cached_images");
                db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                return true;
            }, cancellationToken).ConfigureAwait(false);

            PublishStats((0, 0));
            files.RemoveUnreferenced(FrozenSet<string>.Empty, throwOnError: true);
            lock (gate) recovered = true;
        }
        finally
        {
            writes.Release();
        }
    }

    private static (int Count, long Bytes) ReadStats(DatabaseSession db) =>
        db.Query("SELECT count(*), coalesce(sum(bytes), 0) FROM cached_images",
            r => (r.GetInt32(0), r.GetInt64(1)))[0];

    private void PublishStats((int Count, long Bytes) stats)
    {
        lock (gate)
        {
            (cachedEntryCount, cachedTotalBytes) = stats;
            statsLoaded = true;
        }
    }

    private async Task HydrateStatsOnceAsync()
    {
        var (token, entered) = TryEnterWork(out _);
        if (!entered) return;
        try
        {
            await cacheDatabase.Ready.WaitAsync(token).ConfigureAwait(false);
            var stats = await cacheDatabase.ReadSnapshotAsync(ReadStats, token).ConfigureAwait(false);
            lock (gate) if (!statsLoaded) PublishStats(stats);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "artwork.disk", "stats.failed", null, error: error); }
        finally { LeaveWork(); }
    }

    public async Task<(int EntryCount, long TotalBytes, long CapacityBytes)> GetStatsAsync(CancellationToken cancellationToken = default)
    {
        var (scopeToken, entered) = TryEnterWork(out _);
        if (!entered) return GetStats();
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(scopeToken, cancellationToken);
        try
        {
            await writes.WaitAsync(linked.Token).ConfigureAwait(false);
            try
            {
                PublishStats(await cacheDatabase.ReadSnapshotAsync(ReadStats, linked.Token).ConfigureAwait(false));
                return GetStats();
            }
            finally { writes.Release(); }
        }
        finally { LeaveWork(); }
    }

    public (int EntryCount, long TotalBytes, long CapacityBytes) GetStats()
    {
        long cap = Volatile.Read(ref limitBytes);
        lock (gate)
        {
            return closed ? (0, 0, cap) : (cachedEntryCount, cachedTotalBytes, cap);
        }
    }

    private async Task RecoverOnceAsync(CancellationToken token)
    {
        lock (gate)
        {
            if (recovered || closed) return;
            recovered = true;
        }
        try
        {
            var live = await cacheDatabase.ReadAsync(
                db => db.Query("SELECT DISTINCT filename FROM cached_images", r => r.GetString(0))
                    .ToHashSet(StringComparer.Ordinal),
                token).ConfigureAwait(false);
            files.RemoveUnreferenced(live);
        }
        catch
        {
            lock (gate) recovered = false;
        }
    }

    private void TrackSelfHealDelete(string resourceKey, string filename)
    {
        var (scopeToken, entered) = TryEnterWork(out _);
        if (!entered) return;
        _ = Task.Run(async () =>
        {
            bool lockEntered = false;
            try
            {
                await writes.WaitAsync(scopeToken).ConfigureAwait(false);
                lockEntered = true;
                var stats = await cacheDatabase.WriteAsync(db =>
                {
                    db.Execute("DELETE FROM cached_images WHERE resource_key=$key AND filename=$file",
                        ("$key", resourceKey), ("$file", filename));
                    return ReadStats(db);
                }, scopeToken).ConfigureAwait(false);
                PublishStats(stats);
            }
            catch (OperationCanceledException) { }
            catch (StorageException error) when (error.Error == StorageError.Closed) { }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.Storage, "artwork.disk", "selfHeal.failed",
                    new { resourceKey, filename }, error: error);
            }
            finally
            {
                if (lockEntered) writes.Release();
                LeaveWork();
            }
        });
    }

    private void TrackTouch(string resourceKey, long now)
    {
        var (scopeToken, entered) = TryEnterWork(out _);
        if (!entered) return;
        pendingTouches.AddOrUpdate(resourceKey, now, (_, prior) => Math.Max(prior, now));
        lock (touchGate)
        {
            if (touchDelay is null)
            {
                touchDelay = new CancellationTokenSource();
                _ = FlushTouchesAfterDelayAsync(touchDelay.Token, scopeToken);
            }
        }
        LeaveWork();
    }

    private async Task FlushTouchesAfterDelayAsync(CancellationToken token, CancellationToken scopeToken)
    {
        try { await Task.Delay(1500, token).ConfigureAwait(false); }
        catch (OperationCanceledException) { return; }
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, scopeToken);
        try { await FlushTouchesAsync(linked.Token).ConfigureAwait(false); }
        catch (OperationCanceledException) { }
        catch (StorageException error) when (error.Error == StorageError.Closed) { }
        catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "artwork.disk", "touch.failed", null, error: error); }
        finally { lock (touchGate) { touchDelay?.Dispose(); touchDelay = null; } }
    }

    private async Task FlushTouchesAsync(CancellationToken cancellationToken = default)
    {
        var batch = pendingTouches.ToArray();
        if (batch.Length == 0) return;
        bool entered = false;
        try
        {
            await writes.WaitAsync(cancellationToken).ConfigureAwait(false);
            entered = true;
            await cacheDatabase.WriteAsync(db =>
            {
                ApplyTouches(db, batch);
                return true;
            }, cancellationToken).ConfigureAwait(false);
            ConsumeTouches(batch);
        }
        finally { if (entered) writes.Release(); }
    }

    private static void ApplyTouches(DatabaseSession db, KeyValuePair<string, long>[] batch)
    {
        foreach (var (key, now) in batch)
            db.Execute("UPDATE cached_images SET updated_at_ms=$now WHERE resource_key=$key AND updated_at_ms<$now",
                ("$now", now), ("$key", key));
    }

    private void ConsumeTouches(KeyValuePair<string, long>[] batch)
    {
        foreach (var pair in batch) pendingTouches.TryRemove(pair);
    }

    private static void TrimExcess(DatabaseSession db, long maxBytes, HashSet<string> candidateDeletes)
    {
        if (maxBytes <= 0) return;
        long total = db.Scalar<long>("SELECT coalesce(sum(bytes), 0) FROM cached_images");
        if (total <= maxBytes) return;

        foreach (var entry in db.Query("""
            SELECT resource_key, filename, bytes
            FROM cached_images
            ORDER BY updated_at_ms ASC, resource_key ASC
            """,
            row => (Key: row.GetString(0), File: row.GetString(1), Bytes: row.GetInt64(2))))
        {
            if (total <= maxBytes) break;
            if (db.Execute("DELETE FROM cached_images WHERE resource_key=$key", ("$key", entry.Key)) > 0)
            {
                candidateDeletes.Add(entry.File);
                total -= entry.Bytes;
            }
        }
    }

    private static List<string> FilterUnreferenced(DatabaseSession db, HashSet<string> candidates)
    {
        var unreferenced = new List<string>(candidates.Count);
        foreach (var id in candidates)
        {
            if (!db.TryQuerySingle("SELECT 1 FROM cached_images WHERE filename=$file LIMIT 1",
                r => r.GetInt32(0), out _, ("$file", id)))
            {
                unreferenced.Add(id);
            }
        }
        return unreferenced;
    }

    public ValueTask DisposeAsync()
    {
        lock (gate)
        {
            if (disposal is not null) return new(disposal);
            closed = true;
            var waitDrain = drained.Task;
            disposal = DisposeCoreAsync(waitDrain);
            return new(disposal);
        }
    }

    private async Task DisposeCoreAsync(Task waitDrain)
    {
        try { lifetime.Cancel(); }
        catch (ObjectDisposedException) { }
        await waitDrain.ConfigureAwait(false);
        lock (touchGate) { touchDelay?.Cancel(); touchDelay = null; }
        try { await FlushTouchesAsync().ConfigureAwait(false); } catch (StorageException error) when (error.Error == StorageError.Closed) { }
        await writes.WaitAsync().ConfigureAwait(false);
        try
        {
            await cacheDatabase.DrainAsync().ConfigureAwait(false);
        }
        finally
        {
            writes.Release();
            writes.Dispose();
            activeScope.Dispose();
            lifetime.Dispose();
        }
    }
}
