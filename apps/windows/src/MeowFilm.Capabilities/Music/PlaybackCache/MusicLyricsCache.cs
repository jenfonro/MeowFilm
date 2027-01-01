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
            if (record is null || record.Lines.Count == 0) return null;
            if (record.UpdatedAt > Now - Ttl) return record;
            bool hasAudio = db.Query("SELECT 1 FROM windows_music_audio_files WHERE info_song_id=$song LIMIT 1",
                row => row.GetInt32(0), ("$song", songId)).Count > 0;
            return hasAudio ? record : null;
        }, token);

    internal Task SaveAsync(string songId, string sourceKey, string providerLabel, IReadOnlyList<CachedLyricLine> lines, bool manual,
        CancellationToken token = default) => cacheDatabase.WriteAsync(db =>
        {
            RequireOpen();
            if (!manual && db.Query("""
                SELECT 1 FROM cached_music_lyrics WHERE song_id=$id AND source_key LIKE 'manual:%'
                AND (updated_at_ms > $expired OR EXISTS (SELECT 1 FROM windows_music_audio_files WHERE info_song_id=$id))
                """, r => r.GetInt32(0), ("$id", songId), ("$expired", Now - Ttl)).Count != 0) return false;
            long bytes = EstimateBytes(sourceKey, providerLabel, lines);
            if (bytes > MaximumSingleLyricBytes) throw new StorageException(StorageError.Limit);
            LyricsCacheStore.SaveRecord(db, songId, new(sourceKey, providerLabel, Now, bytes, lines));
            db.Execute("""
                DELETE FROM cached_music_lyrics
                WHERE updated_at_ms<=$expired
                  AND NOT EXISTS (SELECT 1 FROM windows_music_audio_files a WHERE a.info_song_id=cached_music_lyrics.song_id)
                """, ("$expired", Now - Ttl));
            db.Execute("""
                DELETE FROM cached_music_lyrics WHERE song_id IN (
                    SELECT song_id FROM (
                        SELECT song_id, row_number() OVER recent AS n, sum(stored_bytes) OVER recent AS bytes
                        FROM cached_music_lyrics WINDOW recent AS (ORDER BY updated_at_ms DESC, song_id)
                    ) WHERE n > 1024 OR bytes > 33554432
                )
                """);
            return true;
        }, token);

    private static long EstimateBytes(string sourceKey, string providerLabel, IReadOnlyList<CachedLyricLine> lines)
    {
        long bytes = 48 + Encoding.UTF8.GetByteCount(sourceKey) + Encoding.UTF8.GetByteCount(providerLabel);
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

    internal Task TouchAsync(string songId, long confirmedAtMs, CancellationToken token = default) => cacheDatabase.WriteAsync(db =>
    {
        RequireOpen();
        LyricsCacheStore.Touch(db, songId, confirmedAtMs);
        return true;
    }, token);

    internal Task InvalidateAsync(string? platform = null, CancellationToken token = default) => cacheDatabase.WriteAsync(db =>
    {
        RequireOpen();
        if (string.IsNullOrEmpty(platform))
        {
            db.Execute("DELETE FROM cached_music_lyrics WHERE source_key NOT LIKE 'manual:%'");
        }
        else
        {
            db.Execute("""
                DELETE FROM cached_music_lyrics
                WHERE source_key NOT LIKE 'manual:%'
                  AND (source_key LIKE $official OR source_key LIKE $script)
                """, ("$official", $"%:{platform}:official:%"), ("$script", $"%:{platform}:script:%"));
        }
        return true;
    }, token);

    internal Task InvalidateScriptsAsync(CancellationToken token = default) => cacheDatabase.WriteAsync(db =>
    {
        RequireOpen();
        db.Execute("DELETE FROM cached_music_lyrics WHERE source_key NOT LIKE 'manual:%' AND source_key LIKE '%:script:%'");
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
            """
            SELECT count(*),coalesce(sum(stored_bytes),0)
            FROM cached_music_lyrics l
            WHERE l.updated_at_ms>$expired OR EXISTS (
                SELECT 1 FROM windows_music_audio_files a WHERE a.info_song_id=l.song_id)
            """,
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
