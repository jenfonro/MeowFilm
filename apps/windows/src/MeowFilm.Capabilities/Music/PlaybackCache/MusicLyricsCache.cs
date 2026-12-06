using System.Text;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.PlaybackCache;

internal sealed record MusicLyricsCacheStats(int LyricCount, long LyricBytes, bool Closed);

/// <summary>Borrowed SQLite lyric cache; the database owns admission, serialization and drain.</summary>
internal sealed class MusicLyricsCache(IStorageDatabase cacheDatabase) : IAsyncDisposable
{
    internal const long Ttl = 30L * 86400000;
    internal const int MaximumSingleLyricBytes = 1024 * 1024;
    private int closed;
    private static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    internal Task<CachedLyricsRecord?> ReadAsync(string songId, CancellationToken token = default) =>
        cacheDatabase.ReadSnapshotAsync(db =>
        {
            RequireOpen();
            var record = LyricsCacheStore.ReadRecord(db, songId);
            return record is not null && record.UpdatedAt > Now - Ttl &&
                record.StoredBytes is >= 0 and <= MaximumSingleLyricBytes &&
                record.Lines.Count > 0 && record.Lines.All(ValidLine) &&
                EstimateBytes(record.SourceKey, record.Lines) <= MaximumSingleLyricBytes ? record : null;
        }, token);

    private static bool ValidLine(CachedLyricLine line) => double.IsFinite(line.TimeSec) &&
        (line.EndSec is null || double.IsFinite(line.EndSec.Value)) &&
        (line.Words is null || line.Words.All(word => double.IsFinite(word.TimeSec) &&
            double.IsFinite(word.DurationSec) && word.DurationSec >= 0 &&
            (word.OffsetSec is null || double.IsFinite(word.OffsetSec.Value))));

    internal Task SaveAsync(string songId, string sourceKey, IReadOnlyList<CachedLyricLine> lines,
        CancellationToken token = default) => cacheDatabase.WriteAsync(db =>
        {
            RequireOpen();
            long bytes = EstimateBytes(sourceKey, lines);
            if (bytes > MaximumSingleLyricBytes) throw new StorageException(StorageError.Limit);
            LyricsCacheStore.SaveRecord(db, songId, new(sourceKey, Now, bytes, lines));
            db.Execute("DELETE FROM cached_music_lyrics WHERE updated_at_ms<=$expired", ("$expired", Now - Ttl));
            return true;
        }, token);

    private static long EstimateBytes(string sourceKey, IReadOnlyList<CachedLyricLine> lines)
    {
        long bytes = 48 + Encoding.UTF8.GetByteCount(sourceKey);
        foreach (var line in lines)
        {
            bytes += 48 + Encoding.UTF8.GetByteCount(line.Text);
            if (line.Translation is not null) bytes += 16 + Encoding.UTF8.GetByteCount(line.Translation);
            if (line.Romanization is not null) bytes += 16 + Encoding.UTF8.GetByteCount(line.Romanization);
            if (line.Words is not null)
                foreach (var word in line.Words) bytes += 32 + Encoding.UTF8.GetByteCount(word.Text);
        }
        return bytes;
    }

    internal Task RemoveAsync(string songId, CancellationToken token = default) => cacheDatabase.WriteAsync(db =>
    {
        RequireOpen();
        db.Execute("DELETE FROM cached_music_lyrics WHERE song_id=$id", ("$id", songId));
        return true;
    }, token);

    internal Task TouchPlayedAsync(string songId, CancellationToken token = default) => cacheDatabase.WriteAsync(db =>
    {
        RequireOpen();
        long now = Now;
        db.Execute("UPDATE cached_music_lyrics SET updated_at_ms=$now WHERE song_id=$id AND updated_at_ms>$expired",
            ("$now", now), ("$id", songId), ("$expired", now - Ttl));
        return true;
    }, token);

    internal Task ClearAllAsync(CancellationToken token = default) => cacheDatabase.WriteAsync(db =>
    {
        RequireOpen();
        db.Execute("DELETE FROM cached_music_lyrics");
        return true;
    }, token);

    internal Task<MusicLyricsCacheStats> GetStatsAsync(CancellationToken token = default) =>
        cacheDatabase.ReadSnapshotAsync(db => db.Query(
            "SELECT count(*),coalesce(sum(stored_bytes),0) FROM cached_music_lyrics WHERE updated_at_ms>$expired",
            row => new MusicLyricsCacheStats(row.GetInt32(0), row.GetInt64(1), Volatile.Read(ref closed) != 0),
            ("$expired", Now - Ttl))[0], token);

    private void RequireOpen()
    {
        if (Volatile.Read(ref closed) != 0) throw new StorageException(StorageError.Closed);
    }

    public async ValueTask DisposeAsync()
    {
        Interlocked.Exchange(ref closed, 1);
        await cacheDatabase.DrainAsync().ConfigureAwait(false);
    }
}
