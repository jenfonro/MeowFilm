using MeowFilm.Capabilities.Platforms;
using MeowFilm.Platform.Storage;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities.Feedback;

internal sealed record NeteasePlaybackAccount(string Scope, string UserId)
{
    internal static NeteasePlaybackAccount From(MusicPlatformSession account) =>
        new(account.Scope, account.UserId);
    internal bool Matches(MusicPlatformSession account) =>
        account.Platform == "wy" && Scope == account.Scope && UserId == account.UserId;
}

internal sealed record NeteasePlaybackEvent(Guid Id, long At, bool Inflight,
    double Time, double Realtime, string Reason, double Rate = 1);

// A confirmed start retains a SQLite pairing row until its live session supplies an end.
// Startup removes pairing rows whose process-local session no longer exists.
internal sealed record NeteasePlaybackPending(Guid PlaybackId, NeteasePlaybackAccount Account, long ConsentRevision,
    string RecordingId, string? Source, string? SourceId, string? Algorithm,
    bool StartConfirmed, NeteasePlaybackEvent? Start, NeteasePlaybackEvent? End, string? PlayScene = null)
{
    internal int Count => (Start is null ? 0 : 1) + (End is null ? 0 : 1);
    internal long Oldest => Math.Min(Start?.At ?? long.MaxValue, End?.At ?? long.MaxValue);
}

internal static class NeteasePlaybackOutboxStore
{
    internal const string StorageOwner = "music.playback-outbox.v1";
    // Retention is a privacy boundary, not minimum listening time,
    // a counting threshold or a retry allowance.
    internal static readonly TimeSpan Retention = TimeSpan.FromDays(7);

    internal static Task<(NeteasePlaybackPending[] Entries, StorageRevision Revision)> ReadAsync(
        IStorageDatabase database, CancellationToken token = default) =>
        database.ReadSnapshotAsync(db =>
        {
            var revision = db.Revision(StorageOwner);
            var rows = db.Query("""
                SELECT playback_id,consent_revision,recording_id,source,source_id,algorithm,
                       start_confirmed,play_scene,
                       account_scope,account_user_id,
                       start_event_id,start_at_ms,start_inflight,start_position_sec,start_realtime_sec,start_reason,start_rate,
                       end_event_id,end_at_ms,end_inflight,end_position_sec,end_realtime_sec,end_reason,end_rate
                FROM windows_music_feedback_outbox
                ORDER BY position
                """,
                row => new NeteasePlaybackPending(
                    Guid.Parse(row.GetString(0)),
                    new NeteasePlaybackAccount(row.GetString(8), row.GetString(9)),
                    row.GetInt64(1),
                    row.GetString(2),
                    row.GetNullableString(3),
                    row.GetNullableString(4),
                    row.GetNullableString(5),
                    row.GetBool(6),
                    ReadEvent(row, 10),
                    ReadEvent(row, 17),
                    row.GetNullableString(7))).ToArray();
            return (rows, revision);
        }, token);

    internal static Task UpsertAsync(IStorageDatabase database, NeteasePlaybackPending e, CancellationToken token = default) =>
        database.WriteAsync(db =>
        {
            long position = db.Query("SELECT COALESCE(MAX(position),-1)+1 FROM windows_music_feedback_outbox", row => row.GetInt64(0)).Single();
                db.Execute("""
                    INSERT INTO windows_music_feedback_outbox(
                        playback_id,position,consent_revision,recording_id,source,source_id,algorithm,
                        start_confirmed,play_scene,
                        account_scope,account_user_id,
                        start_event_id,start_at_ms,start_inflight,start_position_sec,start_realtime_sec,start_reason,start_rate,
                        end_event_id,end_at_ms,end_inflight,end_position_sec,end_realtime_sec,end_reason,end_rate)
                    VALUES(
                        $pid,$pos,$crev,$rid,$src,$srcId,$alg,
                        $sconf,$scene,
                        $ascope,$auid,
                        $seid,$sat,$sinf,$stime,$sreal,$sres,$srate,
                        $eeid,$eat,$einf,$etime,$ereal,$eres,$erate)
                    ON CONFLICT(playback_id) DO UPDATE SET
                        position=excluded.position,
                        consent_revision=excluded.consent_revision,
                        recording_id=excluded.recording_id,
                        source=excluded.source,
                        source_id=excluded.source_id,
                        algorithm=excluded.algorithm,
                        start_confirmed=excluded.start_confirmed,
                        play_scene=excluded.play_scene,
                        account_scope=excluded.account_scope,
                        account_user_id=excluded.account_user_id,
                        start_event_id=excluded.start_event_id,
                        start_at_ms=excluded.start_at_ms,
                        start_inflight=excluded.start_inflight,
                        start_position_sec=excluded.start_position_sec,
                        start_realtime_sec=excluded.start_realtime_sec,
                        start_reason=excluded.start_reason,
                        start_rate=excluded.start_rate,
                        end_event_id=excluded.end_event_id,
                        end_at_ms=excluded.end_at_ms,
                        end_inflight=excluded.end_inflight,
                        end_position_sec=excluded.end_position_sec,
                        end_realtime_sec=excluded.end_realtime_sec,
                        end_reason=excluded.end_reason,
                        end_rate=excluded.end_rate
                    """,
                    ("$pid", e.PlaybackId.ToString("D")),
                    ("$pos", position),
                    ("$crev", e.ConsentRevision),
                    ("$rid", e.RecordingId),
                    ("$src", e.Source),
                    ("$srcId", e.SourceId),
                    ("$alg", e.Algorithm),
                    ("$sconf", e.StartConfirmed),
                    ("$scene", e.PlayScene),
                    ("$ascope", e.Account.Scope),
                    ("$auid", e.Account.UserId),
                    ("$seid", e.Start?.Id.ToString("D")),
                    ("$sat", e.Start?.At),
                    ("$sinf", e.Start?.Inflight),
                    ("$stime", e.Start?.Time),
                    ("$sreal", e.Start?.Realtime),
                    ("$sres", e.Start?.Reason),
                    ("$srate", e.Start?.Rate),
                    ("$eeid", e.End?.Id.ToString("D")),
                    ("$eat", e.End?.At),
                    ("$einf", e.End?.Inflight),
                    ("$etime", e.End?.Time),
                    ("$ereal", e.End?.Realtime),
                    ("$eres", e.End?.Reason),
                    ("$erate", e.End?.Rate));
            return true;
        }, token);

    internal static Task DeleteAsync(IStorageDatabase database, Guid id, CancellationToken token = default) =>
        database.WriteAsync(db => { int changed = db.Execute("DELETE FROM windows_music_feedback_outbox WHERE playback_id=$id", ("$id", id.ToString("D"))); if (changed == 0) DebugLog.Warn(DebugCategories.MusicPlayback, "feedback.outbox", "delete_row_missing", new { playbackId = id }); return true; }, token);

    private static NeteasePlaybackEvent? ReadEvent(Microsoft.Data.Sqlite.SqliteDataReader row, int offset) =>
        row.GetNullableString(offset) is { } rawId && Guid.TryParse(rawId, out var id) &&
        row.GetNullableInt64(offset + 1) is { } at && row.GetNullableBool(offset + 2) is { } inflight &&
        row.GetNullableDouble(offset + 3) is { } time && row.GetNullableDouble(offset + 4) is { } realtime &&
        row.GetNullableString(offset + 5) is { } reason && row.GetNullableDouble(offset + 6) is { } rate
            ? new NeteasePlaybackEvent(id, at, inflight, time, realtime, reason, rate)
            : null;
}
