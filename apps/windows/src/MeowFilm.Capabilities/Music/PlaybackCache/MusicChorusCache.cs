using MeowFilm.Platform.Storage;
namespace MeowFilm.Capabilities.PlaybackCache;

internal readonly record struct MusicChorusKey(string Scope, string Platform, string NativeId, double RecordingDuration);

internal sealed class MusicChorusCache(IStorageDatabase database)
{
    private const long Ttl = 30L * 86400000;
    private const int MaximumBytes = 1024 * 1024;
    private static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    internal Task<(double Start, double End)?> ReadAsync(MusicChorusKey key, CancellationToken token) =>
        Access(key, null, token);

    internal async Task PutAsync(MusicChorusKey key, double start, double end, CancellationToken token) =>
        _ = await Access(key, (start, end), token).ConfigureAwait(false);

    private async Task<(double Start, double End)?> Access(MusicChorusKey key, (double Start, double End)? point, CancellationToken token)
    {
        if (string.IsNullOrEmpty(key.Scope) || string.IsNullOrEmpty(key.Platform) || string.IsNullOrEmpty(key.NativeId) ||
            !double.IsFinite(key.RecordingDuration) || key.RecordingDuration <= 0)
            return null;
        (double Start, double End)? Read(DatabaseSession db)
        {
            long now = Now;
            if (!db.TryQuerySingle("""
                SELECT expires_at_ms,start_sec,end_sec
                FROM cached_music_chorus
                WHERE scope=$scope AND platform=$platform AND native_id=$nid AND recording_duration=$dur
                """,
                row => (ExpiresAt: row.GetInt64(0), Start: row.GetDouble(1), End: row.GetDouble(2)),
                out var entry,
                ("$scope", key.Scope), ("$platform", key.Platform), ("$nid", key.NativeId), ("$dur", key.RecordingDuration)))
                return null;
            if (entry.ExpiresAt <= now) return null;
            return Fits(entry.Start, entry.End, key.RecordingDuration) ? (entry.Start, entry.End) : null;
        }
        if (point is not { } value) return await database.ReadSnapshotAsync(Read, token).ConfigureAwait(false);
        if (!Fits(value.Start, value.End, key.RecordingDuration)) return null;
        return await database.WriteAsync(db =>
        {
            long now = Now;
            db.Execute("""
                INSERT INTO cached_music_chorus(scope,platform,native_id,recording_duration,start_sec,end_sec,updated_at_ms,expires_at_ms)
                VALUES($scope,$platform,$nid,$dur,$start,$end,$at,$exp)
                ON CONFLICT(scope,platform,native_id,recording_duration) DO UPDATE SET
                    start_sec=excluded.start_sec,
                    end_sec=excluded.end_sec,
                    updated_at_ms=excluded.updated_at_ms,
                    expires_at_ms=excluded.expires_at_ms
                """,
                ("$scope", key.Scope), ("$platform", key.Platform), ("$nid", key.NativeId), ("$dur", key.RecordingDuration),
                ("$start", value.Start), ("$end", value.End), ("$at", now), ("$exp", now + Ttl));
            db.Execute("DELETE FROM cached_music_chorus WHERE expires_at_ms<=$now",
                ("$now", now));
            long total = db.Scalar<long>("SELECT coalesce(sum(64+length(CAST(scope AS BLOB))+length(CAST(platform AS BLOB))+length(CAST(native_id AS BLOB))),0) FROM cached_music_chorus");
            foreach (var row in db.Query("SELECT rowid,64+length(CAST(scope AS BLOB))+length(CAST(platform AS BLOB))+length(CAST(native_id AS BLOB)) FROM cached_music_chorus ORDER BY updated_at_ms,rowid LIMIT 128",
                row => (Id: row.GetInt64(0), Bytes: row.GetInt64(1))))
            {
                if (total <= MaximumBytes) break;
                db.Execute("DELETE FROM cached_music_chorus WHERE rowid=$id", ("$id", row.Id));
                total -= row.Bytes;
            }
            return ((double Start, double End)?)value;
        }, token).ConfigureAwait(false);
    }

    internal async Task ClearAsync(string? platform, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        await database.WriteAsync(db =>
        {
            if (string.IsNullOrEmpty(platform))
                db.Execute("DELETE FROM cached_music_chorus");
            else
                db.Execute("DELETE FROM cached_music_chorus WHERE platform=$platform", ("$platform", platform));
            return true;
        }, token).ConfigureAwait(false);
    }

    internal async Task<(int EntryCount, long StoredBytes, int MaximumBytes)> GetStatsAsync(CancellationToken token = default)
    {
        var stats = await database.ReadSnapshotAsync(db => db.Query(
            "SELECT count(*),coalesce(sum(64+length(CAST(scope AS BLOB))+length(CAST(platform AS BLOB))+length(CAST(native_id AS BLOB))),0) FROM cached_music_chorus",
            row => (Count: row.GetInt32(0), Bytes: row.GetInt64(1)))[0], token).ConfigureAwait(false);
        return (stats.Count, stats.Bytes, MaximumBytes);
    }

    private static bool Fits(double start, double end, double duration) =>
        double.IsFinite(start) && double.IsFinite(end) && start >= 0 && end > start && end <= duration;
}
