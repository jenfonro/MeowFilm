using System.Text;
using MeowFilm.Capabilities.Library;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.PlaybackCache;

/// <summary>
/// Private resolution candidates and confirmed playback history, never library or download data.
/// Unusable cached values are misses; storage failures propagate to the caller.
/// </summary>
internal sealed class MusicSourceCache(IStorageDatabase database)
{
    internal const long HistoryTtl = 30L * 86400000;
    private const int PointerMaximumBytes = 8 * 1024 * 1024, UrlMaximumBytes = 16 * 1024 * 1024;

    private static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    internal Task<PlaybackSourceEntry?> ReadLatestConfirmedPointerAsync(string songId, CancellationToken token = default) =>
        database.ReadSnapshotAsync(db => PlaybackSourceCacheStore.ReadLatestConfirmedPointer(db, songId, Now - HistoryTtl, Now), token);

    internal async Task<PlaybackSourceEntry?> ReadAsync(string scope, string song, string signature, CancellationToken token)
    {
        if (string.IsNullOrEmpty(scope) || string.IsNullOrEmpty(song) || string.IsNullOrEmpty(signature)) return null;
        return await database.ReadSnapshotAsync(db =>
        {
            long now = Now;
            var entry = PlaybackSourceCacheStore.ReadEntry(db, scope, song, "urls", signature);
            if (entry is null || entry.At <= now - HistoryTtl || entry.Until <= now)
                return null;
            if (entry.Signature != signature ||
                !Uri.TryCreate(entry.Url, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https") ||
                entry.ExpiresAt is { } expiry && expiry <= now + 10000)
                return null;
            return entry.Until > now ? entry : null;
        }, token).ConfigureAwait(false);
    }

    internal async Task<PlaybackSourceEntry?> ReadHistoryAsync(string scope, string song, string policy, string request,
        CancellationToken token)
    {
        if (string.IsNullOrEmpty(scope) || string.IsNullOrEmpty(song) || string.IsNullOrEmpty(policy) ||
            string.IsNullOrEmpty(request))
            return null;
        return await database.ReadSnapshotAsync(db =>
        {
            long now = Now;
            var entry = PlaybackSourceCacheStore.ReadEntry(db, scope, song, "pointers", null);
            if (entry is null || entry.At <= now - HistoryTtl)
                return null;
            if (entry.QualityPolicySignature != policy ||
                entry.RequestedQuality != request ||
                entry.Recording is null ||
                string.IsNullOrEmpty(entry.Platform) ||
                string.IsNullOrEmpty(entry.SourceKey))
                return null;
            return entry;
        }, token).ConfigureAwait(false);
    }

    internal async Task PutAsync(string scope, string song, string signature, PlaybackSourceEntry info, CancellationToken token)
    {
        await database.WriteAsync(db =>
        {
            long at = Now;
            long? expires = info.ExpiresAt;
            long ttl = at > long.MaxValue - HistoryTtl ? long.MaxValue : at + HistoryTtl;
            long until = expires is null ? ttl : Math.Min(expires.Value - 10000, ttl);
            if (until <= at) return false;
            var candidate = info with { Signature = signature, At = at, Until = until, Recording = null };
            int bytes = EstimateEntryBytes(candidate);
            if (bytes > UrlMaximumBytes) return false;
            PlaybackSourceCacheStore.SaveEntry(db, scope, song, "urls", candidate with { StoredBytes = bytes });
            Trim(db, at);
            return true;
        }, token).ConfigureAwait(false);
    }

    internal async Task ConfirmAsync(string scope, string song, string signature, PlaybackSourceEntry info,
        MusicSongSourceRecord recording, CancellationToken token)
    {
        var durable = NativeMusicSong.DurableSource(recording);
        var snapshot = ToRecordingSnapshot(durable);
        await database.WriteAsync(db =>
        {
            long at = Now;
            long until = at > long.MaxValue - HistoryTtl ? long.MaxValue : at + HistoryTtl;
            var pointer = new PlaybackSourceEntry(
                signature, at, until, 0,
                Ok: null, Kind: null, Platform: info.Platform, SourceKey: info.SourceKey, Scope: scope,
                Generation: info.Generation, Quality: info.Quality, ActualQuality: info.ActualQuality,
                QualityVerified: info.QualityVerified, PlaybackVerified: null,
                QualityPolicySignature: info.QualityPolicySignature, QualityCacheSignature: null,
                Url: null, ExpiresAt: null, Duration: info.Duration, Size: null, Full: null,
                Delivery: info.Delivery, RequestedQuality: info.RequestedQuality,
                Recording: snapshot);
            int bytes = EstimateEntryBytes(pointer);
            if (bytes > PointerMaximumBytes) return false;
            PlaybackSourceCacheStore.SaveEntry(db, scope, song, "pointers", pointer with { StoredBytes = bytes });
            var url = PlaybackSourceCacheStore.ReadEntry(db, scope, song, "urls", signature);
            if (url is not null && url.Signature == signature && info.QualityVerified == true)
            {
                var updated = url with { ActualQuality = info.ActualQuality, QualityVerified = true };
                PlaybackSourceCacheStore.SaveEntry(db, scope, song, "urls", updated with { StoredBytes = EstimateEntryBytes(updated) });
            }
            Trim(db, at);
            return true;
        }, token).ConfigureAwait(false);
    }

    internal async Task InvalidateAsync(string scope, string song, string signature, CancellationToken token)
    {
        await database.WriteAsync(db =>
        {
            PlaybackSourceCacheStore.DeleteEntry(db, scope, song, "urls", signature);
            Trim(db, Now);
            return true;
        }, token).ConfigureAwait(false);
    }

    internal async Task ClearAsync(string? platform, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        await database.WriteAsync(db =>
        {
            if (string.IsNullOrEmpty(platform))
                db.Execute("DELETE FROM windows_music_playback_sources");
            else
                db.Execute("DELETE FROM windows_music_playback_sources WHERE info_platform=$platform", ("$platform", platform));
            return true;
        }, token).ConfigureAwait(false);
    }

    internal async Task ClearSharedPrefixAsync(string? platform, CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        string pattern = string.IsNullOrEmpty(platform) ? "shared:%" : $"shared:{platform}:%";
        await database.WriteAsync(db =>
        {
            db.Execute("DELETE FROM windows_music_playback_sources WHERE account_scope LIKE $pattern", ("$pattern", pattern));
            return true;
        }, token).ConfigureAwait(false);
    }

    internal async Task<(int EntryCount, long StoredBytes, int MaximumBytes)> GetStatsAsync(CancellationToken token = default)
    {
        var row = await database.ReadAsync(
            db => db.Query("SELECT count(*), coalesce(sum(stored_bytes), 0) FROM windows_music_playback_sources",
                r => (r.GetInt32(0), r.GetInt64(1)))[0],
            token).ConfigureAwait(false);
        return (row.Item1, row.Item2, PointerMaximumBytes + UrlMaximumBytes);
    }

    internal static PlaybackRecordingSnapshot ToRecordingSnapshot(MusicSongSourceRecord source) =>
        new(
            source.SourceKey, source.Platform, source.InfoSource,
            source.SongMid, source.Mid, source.NativeId, source.Hash,
            source.Name, source.Singer, source.AlbumName,
            source.Duration, source.Img, source.QualityKnown,
            source.ArtistNames, source.WireExtras);

    private static int EstimateEntryBytes(PlaybackSourceEntry entry)
    {
        static int Str(string? s) => s is null ? 0 : Encoding.UTF8.GetByteCount(s);
        int bytes = 256 + entry.Headers.Sum(pair => Str(pair.Key) + Str(pair.Value)) + Str(entry.Signature) + Str(entry.Kind) + Str(entry.Platform) + Str(entry.SourceKey) +
            Str(entry.Scope) + Str(entry.Quality) + Str(entry.ActualQuality) +
            Str(entry.QualityPolicySignature) + Str(entry.QualityCacheSignature) + Str(entry.Url) +
            Str(entry.Delivery) + Str(entry.RequestedQuality);
        if (entry.Recording is { } rec)
        {
            bytes += 128 + Str(rec.SourceKey) + Str(rec.Platform) + Str(rec.InfoSource) +
                Str(rec.SongMid) + Str(rec.Mid) + Str(rec.NativeId) + Str(rec.Hash) +
                Str(rec.Name) + Str(rec.Singer) + Str(rec.AlbumName) + Str(rec.Img);
            foreach (string artist in rec.ArtistNames) bytes += 8 + Str(artist);
            if (rec.WireExtras is not null) bytes += rec.WireExtras.EstimateBytes();
        }
        return bytes;
    }

    private static void Trim(DatabaseSession db, long now)
    {
        db.Execute("DELETE FROM windows_music_playback_sources WHERE updated_at_ms<=$expired", ("$expired", now - HistoryTtl));
        db.Execute("DELETE FROM windows_music_playback_sources WHERE expires_until_ms<=$now", ("$now", now));
        long total = db.Scalar<long>("SELECT coalesce(sum(stored_bytes),0) FROM windows_music_playback_sources");
        if (total > PointerMaximumBytes + UrlMaximumBytes)
        {
            foreach (var (rowId, bytes) in db.Query(
                "SELECT rowid,stored_bytes FROM windows_music_playback_sources ORDER BY updated_at_ms,account_scope,song_id",
                row => (row.GetInt64(0), row.GetInt64(1))))
            {
                if (total <= PointerMaximumBytes + UrlMaximumBytes) break;
                if (db.Execute("DELETE FROM windows_music_playback_sources WHERE rowid=$id", ("$id", rowId)) > 0)
                    total -= bytes;
            }
        }
    }
}
