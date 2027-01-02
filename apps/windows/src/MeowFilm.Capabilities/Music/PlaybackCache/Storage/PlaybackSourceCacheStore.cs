using MeowFilm.Platform.Storage;
using Microsoft.Data.Sqlite;

namespace MeowFilm.Capabilities.PlaybackCache;

internal sealed record PlaybackSourceEntry(
    string Signature,
    long At,
    long Until,
    long StoredBytes,
    bool? Ok,
    string? Kind,
    string? Platform,
    string? SourceKey,
    string? Scope,
    long? Generation,
    string? Quality,
    string? ActualQuality,
    bool? QualityVerified,
    bool? PlaybackVerified,
    string? QualityPolicySignature,
    string? QualityCacheSignature,
    string? Url,
    long? ExpiresAt,
    double? Duration,
    long? Size,
    bool? Full,
    string? Delivery,
    string? RequestedQuality,
    PlaybackRecordingSnapshot? Recording)
{
    internal IReadOnlyDictionary<string, string> Headers { get; init; } = new Dictionary<string, string>();
}

internal sealed record PlaybackRecordingSnapshot(
    string? SourceKey,
    string? Platform,
    string? InfoSource,
    string? SongMid,
    string? Mid,
    string? NativeId,
    string? Hash,
    string? Name,
    string? Singer,
    string? AlbumName,
    double? Duration,
    string? Img,
    bool? QualityKnown,
    string[] ArtistNames,
    StorageValue? WireExtras);

internal static class PlaybackSourceCacheStore
{
    internal static PlaybackSourceEntry? ReadLatestConfirmedPointer(DatabaseSession db, string songId, long minUpdated, long now)
    {
        if (!db.TryQuerySingle("""
            SELECT account_scope,signature FROM windows_music_playback_sources
            WHERE entry_kind='pointers' AND song_id=$song AND updated_at_ms>$minUpdated AND expires_until_ms>$now
            ORDER BY updated_at_ms DESC LIMIT 1
            """, r => (r.GetString(0), r.GetString(1)), out var latest, ("$song", songId), ("$minUpdated", minUpdated), ("$now", now))) return null;
        return ReadEntry(db, latest.Item1, songId, "pointers", latest.Item2);
    }

    internal static Dictionary<string, (string RequestedQuality, string SourceKey)> ReadHistorySourceKeys(
        DatabaseSession db, string songId, string policySignature, long minUpdated)
    {
        var result = new Dictionary<string, (string RequestedQuality, string SourceKey)>(StringComparer.Ordinal);
        var seenScopes = new HashSet<string>(StringComparer.Ordinal);
        var rows = db.Query("""
            SELECT account_scope, updated_at_ms, info_quality_policy_signature, info_requested_quality,
                   info_platform, info_source_key, rec_source_key, rec_platform
            FROM windows_music_playback_sources
            WHERE song_id=$song AND entry_kind='pointers'
            ORDER BY updated_at_ms DESC
            """,
            r => (
                Scope: r.GetString(0),
                UpdatedAt: r.GetInt64(1),
                PolicySignature: r.GetNullableString(2),
                RequestedQuality: r.GetNullableString(3),
                Platform: r.GetNullableString(4),
                SourceKey: r.GetNullableString(5),
                RecSourceKey: r.GetNullableString(6),
                RecPlatform: r.GetNullableString(7)),
            ("$song", songId));

        foreach (var row in rows)
        {
            if (!seenScopes.Add(row.Scope)) continue;
            if (row.UpdatedAt <= minUpdated) continue;
            if (row.PolicySignature != policySignature) continue;
            if (string.IsNullOrEmpty(row.RequestedQuality)) continue;
            if (row.RecSourceKey is null && row.RecPlatform is null) continue;
            if (string.IsNullOrEmpty(row.Platform) || string.IsNullOrEmpty(row.SourceKey)) continue;
            result[row.Scope] = (row.RequestedQuality, row.SourceKey);
        }
        return result;
    }

    internal static PlaybackSourceEntry? ReadEntry(DatabaseSession db, string scope, string songId, string entryKind, string? signature = null)
    {
        if (!db.TryQuerySingle("""
            SELECT signature,updated_at_ms,expires_until_ms,stored_bytes,
                   info_ok,info_kind,info_platform,info_source_key,info_scope,
                   info_quality,info_actual_quality,info_quality_verified,info_playback_verified,
                   info_quality_policy_signature,info_quality_cache_signature,info_url,info_expires_at_ms,
                   info_duration,info_size,info_full,info_delivery,info_requested_quality,
                   rec_source_key,rec_platform,rec_info_source,rec_songmid,rec_mid,rec_native_id,rec_hash,
                   rec_name,rec_singer,rec_album_name,rec_duration,rec_img,rec_quality_known
            FROM windows_music_playback_sources
            WHERE account_scope=$scope AND song_id=$song AND entry_kind=$kind
              AND ($sig IS NULL OR signature=$sig)
            ORDER BY updated_at_ms DESC LIMIT 1
            """,
            ReadMainRow,
            out var baseEntry,
            ("$scope", scope), ("$song", songId), ("$kind", entryKind), ("$sig", signature)))
            return null;

        PlaybackRecordingSnapshot? recording = baseEntry.Recording;
        if (recording is not null)
        {
            var artists = db.Query("""
                SELECT name FROM windows_music_playback_source_rec_artists
                WHERE account_scope=$scope AND song_id=$song AND entry_kind=$kind AND signature=$sig
                ORDER BY position
                """, r => r.GetString(0), ("$scope", scope), ("$song", songId), ("$kind", entryKind), ("$sig", baseEntry.Signature)).ToArray();
            var extras = TypedValueNodes.ReadObject(db, "windows_music_playback_source_rec_extras",
                [("account_scope", scope), ("song_id", songId), ("entry_kind", entryKind), ("signature", baseEntry.Signature)]);
            recording = recording with { ArtistNames = artists, WireExtras = extras };
        }

        var headers = db.Query("""
            SELECT header_name,header_value FROM windows_music_playback_source_headers
            WHERE account_scope=$scope AND song_id=$song AND entry_kind=$kind AND signature=$sig
            """, r => (Name: r.GetString(0), Value: r.GetString(1)), ("$scope", scope), ("$song", songId),
            ("$kind", entryKind), ("$sig", baseEntry.Signature)).ToDictionary(pair => pair.Name, pair => pair.Value, StringComparer.OrdinalIgnoreCase);
        return baseEntry with { Recording = recording, Headers = headers };
    }

    internal static void DeleteEntry(DatabaseSession db, string scope, string songId, string entryKind, string signature)
    {
        db.Execute("""
            DELETE FROM windows_music_playback_sources
            WHERE account_scope=$scope AND song_id=$song AND entry_kind=$kind AND signature=$sig
            """, ("$scope", scope), ("$song", songId), ("$kind", entryKind), ("$sig", signature));
    }

    internal static void SaveEntry(DatabaseSession db, string scope, string songId, string entryKind, PlaybackSourceEntry entry)
    {
        var rec = entry.Recording;
        db.Execute("""
            INSERT INTO windows_music_playback_sources(
                account_scope,song_id,entry_kind,signature,updated_at_ms,expires_until_ms,stored_bytes,
                info_ok,info_kind,info_platform,info_source_key,info_scope,
                info_quality,info_actual_quality,info_quality_verified,info_playback_verified,
                info_quality_policy_signature,info_quality_cache_signature,info_url,info_expires_at_ms,
                info_duration,info_size,info_full,info_delivery,info_requested_quality,
                rec_source_key,rec_platform,rec_info_source,rec_songmid,rec_mid,rec_native_id,rec_hash,
                rec_name,rec_singer,rec_album_name,rec_duration,rec_img,rec_quality_known)
            VALUES(
                $scope,$song,$kind,$sig,$at,$until,$bytes,
                $iok,$ikind,$iplat,$isrc,$iscope,
                $iqual,$iact,$iqv,$ipv,
                $iqps,$iqcs,$iurl,$iexp,
                $idur,$isize,$ifull,$idel,$ireq,
                $rskey,$rplat,$risrc,$rsm,$rmid,$rnid,$rhash,
                $rname,$rsinger,$ralbname,$rdur,$rimg,$rqk)
            ON CONFLICT(account_scope,song_id,entry_kind,signature) DO UPDATE SET
                signature=excluded.signature,
                updated_at_ms=excluded.updated_at_ms,
                expires_until_ms=excluded.expires_until_ms,
                stored_bytes=excluded.stored_bytes,
                info_ok=excluded.info_ok,
                info_kind=excluded.info_kind,
                info_platform=excluded.info_platform,
                info_source_key=excluded.info_source_key,
                info_scope=excluded.info_scope,
                info_quality=excluded.info_quality,
                info_actual_quality=excluded.info_actual_quality,
                info_quality_verified=excluded.info_quality_verified,
                info_playback_verified=excluded.info_playback_verified,
                info_quality_policy_signature=excluded.info_quality_policy_signature,
                info_quality_cache_signature=excluded.info_quality_cache_signature,
                info_url=excluded.info_url,
                info_expires_at_ms=excluded.info_expires_at_ms,
                info_duration=excluded.info_duration,
                info_size=excluded.info_size,
                info_full=excluded.info_full,
                info_delivery=excluded.info_delivery,
                info_requested_quality=excluded.info_requested_quality,
                rec_source_key=excluded.rec_source_key,
                rec_platform=excluded.rec_platform,
                rec_info_source=excluded.rec_info_source,
                rec_songmid=excluded.rec_songmid,
                rec_mid=excluded.rec_mid,
                rec_native_id=excluded.rec_native_id,
                rec_hash=excluded.rec_hash,
                rec_name=excluded.rec_name,
                rec_singer=excluded.rec_singer,
                rec_album_name=excluded.rec_album_name,
                rec_duration=excluded.rec_duration,
                rec_img=excluded.rec_img,
                rec_quality_known=excluded.rec_quality_known
            """,
            ("$scope", scope), ("$song", songId), ("$kind", entryKind),
            ("$sig", entry.Signature), ("$at", entry.At), ("$until", entry.Until), ("$bytes", entry.StoredBytes),
            ("$iok", entry.Ok), ("$ikind", entry.Kind), ("$iplat", entry.Platform), ("$isrc", entry.SourceKey),
            ("$iscope", entry.Scope),
            ("$iqual", entry.Quality), ("$iact", entry.ActualQuality),
            ("$iqv", entry.QualityVerified), ("$ipv", entry.PlaybackVerified),
            ("$iqps", entry.QualityPolicySignature), ("$iqcs", entry.QualityCacheSignature),
            ("$iurl", entry.Url), ("$iexp", entry.ExpiresAt),
            ("$idur", entry.Duration), ("$isize", entry.Size), ("$ifull", entry.Full),
            ("$idel", entry.Delivery), ("$ireq", entry.RequestedQuality),
            ("$rskey", rec?.SourceKey), ("$rplat", rec?.Platform), ("$risrc", rec?.InfoSource),
            ("$rsm", rec?.SongMid), ("$rmid", rec?.Mid), ("$rnid", rec?.NativeId), ("$rhash", rec?.Hash),
            ("$rname", rec?.Name), ("$rsinger", rec?.Singer), ("$ralbname", rec?.AlbumName),
            ("$rdur", rec?.Duration), ("$rimg", rec?.Img), ("$rqk", rec?.QualityKnown));

        db.Execute("""
            DELETE FROM windows_music_playback_source_headers
            WHERE account_scope=$scope AND song_id=$song AND entry_kind=$kind AND signature=$sig
            """, ("$scope", scope), ("$song", songId), ("$kind", entryKind), ("$sig", entry.Signature));
        foreach (var (name, value) in entry.Headers)
            db.Execute("""
                INSERT INTO windows_music_playback_source_headers(account_scope,song_id,entry_kind,signature,header_name,header_value)
                VALUES($scope,$song,$kind,$sig,$name,$value)
                """, ("$scope", scope), ("$song", songId), ("$kind", entryKind), ("$sig", entry.Signature), ("$name", name), ("$value", value));
        db.Execute("""
            DELETE FROM windows_music_playback_source_rec_artists
            WHERE account_scope=$scope AND song_id=$song AND entry_kind=$kind AND signature=$sig
            """, ("$scope", scope), ("$song", songId), ("$kind", entryKind), ("$sig", entry.Signature));
        if (rec?.ArtistNames is { Length: > 0 } artists)
        {
            for (int i = 0; i < artists.Length; i++)
                db.Execute("""
                    INSERT INTO windows_music_playback_source_rec_artists(account_scope,song_id,entry_kind,signature,position,name)
                    VALUES($scope,$song,$kind,$sig,$pos,$name)
                    """, ("$scope", scope), ("$song", songId), ("$kind", entryKind), ("$sig", entry.Signature), ("$pos", i), ("$name", artists[i]));
        }

        TypedValueNodes.Replace(db, "windows_music_playback_source_rec_extras",
            [("account_scope", scope), ("song_id", songId), ("entry_kind", entryKind), ("signature", entry.Signature)],
            rec?.WireExtras);
    }

    private static PlaybackSourceEntry ReadMainRow(SqliteDataReader row)
    {
        string? recSourceKey = row.GetNullableString(22);
        string? recPlatform = row.GetNullableString(23);
        PlaybackRecordingSnapshot? recording = recSourceKey is not null || recPlatform is not null
            ? new PlaybackRecordingSnapshot(
                recSourceKey, recPlatform, row.GetNullableString(24),
                row.GetNullableString(25), row.GetNullableString(26), row.GetNullableString(27), row.GetNullableString(28),
                row.GetNullableString(29), row.GetNullableString(30), row.GetNullableString(31),
                row.GetNullableDouble(32), row.GetNullableString(33), row.GetNullableBool(34),
                Array.Empty<string>(), null)
            : null;

        return new PlaybackSourceEntry(
            row.GetString(0), row.GetInt64(1), row.GetInt64(2), row.GetInt64(3),
            row.GetNullableBool(4), row.GetNullableString(5), row.GetNullableString(6),
            row.GetNullableString(7), row.GetNullableString(8), null,
            row.GetNullableString(9), row.GetNullableString(10),
            row.GetNullableBool(11), row.GetNullableBool(12),
            row.GetNullableString(13), row.GetNullableString(14),
            row.GetNullableString(15), row.GetNullableInt64(16),
            row.GetNullableDouble(17), row.GetNullableInt64(18),
            row.GetNullableBool(19), row.GetNullableString(20), row.GetNullableString(21),
            recording);
    }
}
