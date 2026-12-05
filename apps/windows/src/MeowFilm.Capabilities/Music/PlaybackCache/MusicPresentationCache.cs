using System.Text;
using System.Text.Json.Serialization;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.PlaybackCache;

internal sealed record MusicPresentationCacheStats(
    [property: JsonPropertyName("imageCount")] int ImageCount,
    [property: JsonPropertyName("imageBytes")] long ImageBytes,
    [property: JsonPropertyName("lyricCount")] int LyricCount,
    [property: JsonPropertyName("lyricBytes")] long LyricBytes,
    [property: JsonPropertyName("totalBytes")] long TotalBytes,
    [property: JsonPropertyName("capacityBytes")] long CapacityBytes,
    [property: JsonPropertyName("diskFileCount")] int DiskFileCount,
    [property: JsonPropertyName("diskBytes")] long DiskBytes,
    [property: JsonPropertyName("closed")] bool Closed);

/// <summary>
/// Normalized online lyric cache with 30-day TTL and 1 MiB per-entry cap.
/// </summary>
internal sealed class MusicPresentationCache(IStorageDatabase database) : IAsyncDisposable
{
    internal const string StorageOwner = "music.presentation-resources.v1";
    internal const long Ttl = 30L * 86400000;
    internal const int MaximumSingleLyricBytes = 1024 * 1024;
    private const string LyricOwner = StorageOwner + ".lyrics";

    private readonly SemaphoreSlim writes = new(1, 1);
    private readonly object gate = new();
    private StorageRevision lyricRevision = StorageRevision.Empty;
    private bool lyricRevisionLoaded;
    private readonly Dictionary<string, long> lyricSaveSequences = new(StringComparer.Ordinal);
    private long lyricEpoch, lyricVersion;
    private int activeWrites;
    private TaskCompletionSource writesDrained = CompletedWrites();
    private Task? disposal;
    private bool closed;

    private static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
    internal long LyricEpoch { get { lock (gate) return lyricEpoch; } }
    internal long LyricVersion { get { lock (gate) return lyricVersion; } }

    private static TaskCompletionSource CompletedWrites()
    {
        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        tcs.SetResult();
        return tcs;
    }

    private void EnterWrite()
    {
        lock (gate)
        {
            if (closed) throw new StorageException(StorageError.Closed);
            if (activeWrites++ == 0) writesDrained = new(TaskCreationOptions.RunContinuationsAsynchronously);
        }
    }

    private void LeaveWrite()
    {
        lock (gate) if (--activeWrites == 0) writesDrained.TrySetResult();
    }

    internal async Task<CachedLyricsRecord?> ReadLyricsAsync(string songId, CancellationToken token)
    {
        try
        {
            return await database.ReadSnapshotAsync(db =>
            {
                lock (gate) if (closed) throw new StorageException(StorageError.Closed);
                var lyrics = db.Revision(LyricOwner);
                long epoch;
                lock (gate)
                {
                    if (closed) throw new StorageException(StorageError.Closed);
                    if (!lyricRevisionLoaded || lyrics != lyricRevision)
                    {
                        bool changed = lyricRevisionLoaded && lyrics != lyricRevision;
                        lyricRevision = lyrics; lyricRevisionLoaded = true;
                        if (changed) { lyricEpoch++; lyricVersion++; }
                    }
                    epoch = lyricEpoch;
                }
                long now = Now;
                var record = LyricsCacheStore.ReadRecord(db, songId);
                if (record is null || record.UpdatedAt <= now - Ttl) return null;
                lock (gate) return closed || epoch != lyricEpoch ? null : record;
            }, token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) { throw; }
        catch (StorageException) { return null; }
    }

    private void Guard(DatabaseSession db, long epoch)
    {
        lock (gate)
        {
            if (closed) throw new StorageException(StorageError.Closed);
            if (epoch != lyricEpoch)
                throw new StorageException(StorageError.Conflict);
        }
        var current = db.Revision(LyricOwner);
        lock (gate)
        {
            if (closed) throw new StorageException(StorageError.Closed);
            if (epoch != lyricEpoch)
                throw new StorageException(StorageError.Conflict);
            if (!lyricRevisionLoaded) { lyricRevision = current; lyricRevisionLoaded = true; }
            else if (current != lyricRevision) throw new StorageException(StorageError.Conflict);
        }
    }

    internal async Task SaveLyricsAsync(string songId, string sourceKey, IReadOnlyList<CachedLyricLine> lines,
        long epoch, long sequence, CancellationToken token)
    {
        long now = Now;
        int bytes = EstimateLyricsBytes(sourceKey, lines);
        if (bytes > MaximumSingleLyricBytes) throw new StorageException(StorageError.Limit);
        var record = new CachedLyricsRecord(sourceKey, now, bytes, lines);
        EnterWrite();
        bool entered = false;
        try
        {
            await writes.WaitAsync(token).ConfigureAwait(false);
            entered = true;
            lock (gate)
            {
                if (closed) throw new StorageException(StorageError.Closed);
                if (lyricEpoch != epoch) throw new StorageException(StorageError.Conflict);
                if (lyricSaveSequences.TryGetValue(songId, out var latest) && sequence <= latest) return;
            }
            await database.WriteAsync(db =>
            {
                Guard(db, epoch);
                LyricsCacheStore.SaveRecord(db, songId, record);
                Trim(db);
                return true;
            }, token, commit: commit =>
            {
                lock (gate)
                {
                    if (closed || lyricEpoch != epoch) throw new StorageException(StorageError.Conflict);
                    commit();
                }
            }).ConfigureAwait(false);
            lock (gate)
            {
                lyricVersion++;
                if (lyricEpoch == epoch &&
                    (!lyricSaveSequences.TryGetValue(songId, out var latest) || sequence > latest))
                {
                    if (lyricSaveSequences.Count >= 1024 && !lyricSaveSequences.ContainsKey(songId))
                    {
                        foreach (var stale in lyricSaveSequences.OrderBy(pair => pair.Value).Take(512).Select(pair => pair.Key).ToArray())
                            lyricSaveSequences.Remove(stale);
                    }
                    lyricSaveSequences[songId] = sequence;
                }
            }
        }
        finally
        {
            if (entered) writes.Release();
            LeaveWrite();
        }
    }

    internal static int EstimateLyricsBytes(string sourceKey, IReadOnlyList<CachedLyricLine> lines)
    {
        int bytes = 48 + Encoding.UTF8.GetByteCount(sourceKey);
        foreach (var line in lines)
        {
            bytes += 48 + Encoding.UTF8.GetByteCount(line.Text);
            if (line.Translation is not null) bytes += 16 + Encoding.UTF8.GetByteCount(line.Translation);
            if (line.Romanization is not null) bytes += 16 + Encoding.UTF8.GetByteCount(line.Romanization);
            if (line.Words is { Count: > 0 } words)
            {
                foreach (var word in words)
                    bytes += 32 + Encoding.UTF8.GetByteCount(word.Text);
            }
        }
        return bytes;
    }

    private static void Trim(DatabaseSession db)
    {
        long now = Now;
        db.Execute("DELETE FROM cached_music_lyrics WHERE updated_at_ms<=$expired",
            ("$expired", now - Ttl));
    }

    internal async Task ClearAllAsync(CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        lock (gate)
        {
            if (closed) throw new StorageException(StorageError.Closed);
            if (activeWrites++ == 0) writesDrained = new(TaskCreationOptions.RunContinuationsAsynchronously);
            lyricEpoch++; lyricVersion++; lyricSaveSequences.Clear();
        }
        bool entered = false;
        try
        {
            await writes.WaitAsync(token).ConfigureAwait(false);
            entered = true;
            var lyric = await database.WriteAsync(db =>
            {
                db.Execute("DELETE FROM cached_music_lyrics");
                return db.CommitRevision(LyricOwner, db.Revision(LyricOwner));
            }, token).ConfigureAwait(false);
            lock (gate)
            {
                lyricRevision = lyric; lyricRevisionLoaded = true;
            }
        }
        finally
        {
            if (entered) writes.Release();
            LeaveWrite();
        }
    }

    internal async Task TouchPlayedAsync(string songId, CancellationToken token)
    {
        EnterWrite();
        bool entered = false;
        try
        {
            await writes.WaitAsync(token).ConfigureAwait(false);
            entered = true;
            await database.WriteAsync(db =>
            {
                lock (gate) if (closed) throw new StorageException(StorageError.Closed);
                long now = Now;
                long expired = now - Ttl;
                db.Execute("UPDATE cached_music_lyrics SET updated_at_ms=$now WHERE song_id=$id AND updated_at_ms>$expired AND updated_at_ms<$now",
                    ("$now", now), ("$id", songId), ("$expired", expired));
                return true;
            }, token).ConfigureAwait(false);
        }
        finally
        {
            if (entered) writes.Release();
            LeaveWrite();
        }
    }

    internal async Task<MusicPresentationCacheStats> GetStatsAsync(CancellationToken token = default)
    {
        lock (gate)
        {
            if (closed)
                return new MusicPresentationCacheStats(0, 0, 0, 0, 0, 0, 0, 0, true);
        }
        (int LyricCount, long LyricBytes) dbStats;
        try
        {
            dbStats = await database.ReadSnapshotAsync(db =>
            {
                return db.Query("SELECT count(*), coalesce(sum(stored_bytes), 0) FROM cached_music_lyrics",
                    r => (Count: r.GetInt32(0), Bytes: r.GetInt64(1)))[0];
            }, token).ConfigureAwait(false);
        }
        catch (StorageException error) when (error.Error == StorageError.Closed)
        {
            return new MusicPresentationCacheStats(0, 0, 0, 0, 0, 0, 0, 0, true);
        }
        return new MusicPresentationCacheStats(
            ImageCount: 0,
            ImageBytes: 0,
            LyricCount: dbStats.LyricCount,
            LyricBytes: dbStats.LyricBytes,
            TotalBytes: dbStats.LyricBytes,
            CapacityBytes: 0,
            DiskFileCount: 0,
            DiskBytes: 0,
            Closed: false);
    }

    public ValueTask DisposeAsync()
    {
        lock (gate)
        {
            closed = true; lyricEpoch++; lyricSaveSequences.Clear();
            var waitWrites = writesDrained.Task;
            disposal ??= DisposeCoreAsync(waitWrites);
            return new(disposal);
        }
    }

    private async Task DisposeCoreAsync(Task waitWrites)
    {
        await waitWrites.ConfigureAwait(false);
        await writes.WaitAsync().ConfigureAwait(false);
        try { await database.DrainAsync().ConfigureAwait(false); }
        finally { writes.Release(); writes.Dispose(); }
    }
}
