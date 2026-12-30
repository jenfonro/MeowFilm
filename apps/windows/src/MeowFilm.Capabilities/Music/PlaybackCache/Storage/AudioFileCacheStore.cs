using MeowFilm.Platform.Storage;
using Microsoft.Data.Sqlite;

namespace MeowFilm.Capabilities.PlaybackCache;

internal sealed record AudioFileInfoRecord(
    string? Kind,
    string? Platform,
    string? SongId,
    string? SourceKey,
    string? Scope,
    long? Generation,
    string? InstallationId,
    string? ProviderName,
    string? Quality,
    string? RequestedQuality,
    string? ActualQuality,
    bool? QualityVerified,
    bool? PlaybackVerified,
    string? QualityPolicySignature,
    string? QualityCacheSignature,
    double? Duration,
    long? Size,
    bool? Full,
    string? Delivery,
    string? QualityEvidence,
    string? Codec,
    long? SampleRate,
    long? BitDepth,
    long? Channels,
    long? Bitrate);

internal sealed record AudioFileCacheRecord(
    string ResourceKey,
    string FileName,
    long FileSize,
    string Signature,
    long ConfirmedAt,
    double? Duration,
    AudioFileInfoRecord Info);

internal static class AudioFileCacheStore
{
    private const string SelectColumns = """
        resource_key,file_name,file_size,signature,confirmed_at_ms,duration,
        info_kind,info_platform,info_song_id,info_source_key,info_scope,
        info_installation_id,info_provider_name,info_quality,info_requested_quality,info_actual_quality,
        info_quality_verified,info_playback_verified,info_quality_policy_signature,
        info_full,info_delivery,info_quality_evidence,
        info_codec,info_sample_rate,info_bit_depth,info_channels,info_bitrate
        """;

    internal static AudioFileCacheRecord? ReadOne(DatabaseSession db, string resourceKey) =>
        db.TryQuerySingle($"SELECT {SelectColumns} FROM windows_music_audio_files WHERE resource_key=$key",
            ReadRow, out var row, ("$key", resourceKey))
            ? row
            : null;

    internal static IReadOnlyList<AudioFileCacheRecord> ReadByScriptSong(DatabaseSession db, string songId) =>
        db.Query($"SELECT {SelectColumns} FROM windows_music_audio_files WHERE info_song_id=$song AND info_kind='script'",
            ReadRow, ("$song", songId));

    internal static IReadOnlyList<AudioFileCacheRecord> ReadBySong(DatabaseSession db, string songId) =>
        db.Query($"SELECT {SelectColumns} FROM windows_music_audio_files WHERE info_song_id=$song",
            ReadRow, ("$song", songId));

    internal static IReadOnlyList<(long RowId, long FileSize)> ReadEvictionBatch(DatabaseSession db, int limit) =>
        db.Query("SELECT rowid,file_size FROM windows_music_audio_files ORDER BY confirmed_at_ms,rowid LIMIT $limit", r => (r.GetInt64(0), r.GetInt64(1)), ("$limit", limit));

    internal static IReadOnlyList<(string Key, string FileName, long FileSize, long ConfirmedAtMs)> ReadSummaries(DatabaseSession db) =>
        db.Query("""
            SELECT resource_key,file_name,file_size,confirmed_at_ms
            FROM windows_music_audio_files
            ORDER BY confirmed_at_ms ASC, resource_key ASC
            """,
            row => (row.GetString(0), row.GetString(1), row.GetInt64(2), row.GetInt64(3)));

    internal static IReadOnlyList<(string FileName, long FileSize)> ReadOfficialFiles(DatabaseSession db) =>
        db.Query("""
            SELECT file_name,file_size
            FROM windows_music_audio_files
            WHERE info_kind='official'
            """,
            row => (row.GetString(0), row.GetInt64(1)));

    internal static void DeleteOfficial(DatabaseSession db) =>
        db.Execute("DELETE FROM windows_music_audio_files WHERE info_kind='official'");

    internal static (int Count, long TotalBytes) ReadStats(DatabaseSession db) =>
        db.Query("SELECT count(*), coalesce(sum(file_size), 0) FROM windows_music_audio_files",
            row => (row.GetInt32(0), row.GetInt64(1)))[0];

    internal static void Save(DatabaseSession db, string resourceKey, AudioFileCacheRecord value)
    {
        var info = value.Info;
        db.Execute("""
            INSERT INTO windows_music_audio_files(
                resource_key,file_name,file_size,signature,confirmed_at_ms,duration,
                info_kind,info_platform,info_song_id,info_source_key,info_scope,
                info_installation_id,info_provider_name,info_quality,info_requested_quality,info_actual_quality,
                info_quality_verified,info_playback_verified,info_quality_policy_signature,
                info_full,info_delivery,info_quality_evidence,
                info_codec,info_sample_rate,info_bit_depth,info_channels,info_bitrate)
            VALUES(
                $key,$file,$size,$sig,$conf,$dur,
                $ikind,$iplat,$isong,$isrc,$iscope,
                $iinst,$iprov,$iqual,$ireq,$iact,
                $iqv,$ipv,$iqps,
                $ifull,$idel,$iqe,
                $icodec,$isr,$ibd,$ich,$ibr)
            ON CONFLICT(resource_key) DO UPDATE SET
                file_name=excluded.file_name,
                file_size=excluded.file_size,
                signature=excluded.signature,
                confirmed_at_ms=excluded.confirmed_at_ms,
                duration=excluded.duration,
                info_kind=excluded.info_kind,
                info_platform=excluded.info_platform,
                info_song_id=excluded.info_song_id,
                info_source_key=excluded.info_source_key,
                info_scope=excluded.info_scope,
                info_installation_id=excluded.info_installation_id,
                info_provider_name=excluded.info_provider_name,
                info_quality=excluded.info_quality,
                info_requested_quality=excluded.info_requested_quality,
                info_actual_quality=excluded.info_actual_quality,
                info_quality_verified=excluded.info_quality_verified,
                info_playback_verified=excluded.info_playback_verified,
                info_quality_policy_signature=excluded.info_quality_policy_signature,
                info_full=excluded.info_full,
                info_delivery=excluded.info_delivery,
                info_quality_evidence=excluded.info_quality_evidence,
                info_codec=excluded.info_codec,
                info_sample_rate=excluded.info_sample_rate,
                info_bit_depth=excluded.info_bit_depth,
                info_channels=excluded.info_channels,
                info_bitrate=excluded.info_bitrate
            """,
            ("$key", resourceKey),
            ("$file", value.FileName),
            ("$size", value.FileSize),
            ("$sig", value.Signature),
            ("$conf", value.ConfirmedAt),
            ("$dur", value.Duration),
            ("$ikind", info.Kind),
            ("$iplat", info.Platform),
            ("$isong", info.SongId),
            ("$isrc", info.SourceKey),
            ("$iscope", info.Scope),
            ("$iinst", info.InstallationId),
            ("$iprov", info.ProviderName),
            ("$iqual", info.Quality),
            ("$ireq", info.RequestedQuality),
            ("$iact", info.ActualQuality),
            ("$iqv", info.QualityVerified),
            ("$ipv", info.PlaybackVerified),
            ("$iqps", info.QualityPolicySignature),
            ("$ifull", info.Full),
            ("$idel", info.Delivery),
            ("$iqe", info.QualityEvidence),
            ("$icodec", info.Codec),
            ("$isr", info.SampleRate),
            ("$ibd", info.BitDepth),
            ("$ich", info.Channels),
            ("$ibr", info.Bitrate));
    }

    private static AudioFileCacheRecord ReadRow(SqliteDataReader row)
    {
        long fileSize = row.GetInt64(2);
        string signature = row.GetString(3);
        double? duration = row.GetNullableDouble(5);
        return new AudioFileCacheRecord(
            row.GetString(0),
            row.GetString(1),
            fileSize,
            signature,
            row.GetInt64(4),
            duration,
            new AudioFileInfoRecord(
                row.GetNullableString(6),
                row.GetNullableString(7),
                row.GetNullableString(8),
                row.GetNullableString(9),
                row.GetNullableString(10),
                null,
                row.GetNullableString(11),
                row.GetNullableString(12),
                row.GetNullableString(13),
                row.GetNullableString(14),
                row.GetNullableString(15),
                row.GetNullableBool(16),
                row.GetNullableBool(17),
                row.GetNullableString(18),
                signature,
                duration,
                fileSize,
                row.GetNullableBool(19),
                row.GetNullableString(20),
                row.GetNullableString(21),
                row.GetNullableString(22),
                row.GetNullableInt64(23),
                row.GetNullableInt64(24),
                row.GetNullableInt64(25),
                row.GetNullableInt64(26)));
    }
}
