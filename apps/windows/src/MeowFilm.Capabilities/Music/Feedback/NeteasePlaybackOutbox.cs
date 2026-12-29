using System.Text.Json;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Capabilities.Library;
using MeowFilm.Platform.Storage;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities.Feedback;

/// <summary>SQLite owns pending events. Each operation reads only the rows it is draining.</summary>
internal sealed class NeteasePlaybackOutbox(IStorageDatabase database, MusicPreferencesService preferences,
    IMusicPlatformSessionSource accounts, MusicPlatformClient client) : IAsyncDisposable
{
    private readonly NeteasePlaybackTransport transport = new(accounts, client);
    private readonly SemaphoreSlim lane = new(1, 1);
    private readonly SemaphoreSlim authorization = new(1, 1);
    private CancellationTokenSource network = new();
    private volatile bool stopping;
    private bool initialized;
    private Task? startupDrain;
    internal bool IsInitialized => initialized;
    internal string? LastError { get; private set; }

    internal async Task InitializeAsync(CancellationToken token = default)
    {
        await lane.WaitAsync(token).ConfigureAwait(false);
        try
        {
            await database.WriteAsync(db =>
            {
                db.Execute("DELETE FROM windows_music_feedback_outbox WHERE start_inflight=1 OR end_inflight=1 OR (start_event_id IS NULL AND end_event_id IS NULL) OR COALESCE(start_at_ms,end_at_ms,0)<$before",
                    ("$before", DateTimeOffset.UtcNow.Subtract(NeteasePlaybackOutboxStore.Retention).ToUnixTimeMilliseconds()));
                return true;
            }, token).ConfigureAwait(false);
            initialized = true;
            startupDrain = Task.Run(async () =>
            {
                try { await DrainAsync(network.Token).ConfigureAwait(false); }
                catch (OperationCanceledException) when (network.IsCancellationRequested) { }
                catch (Exception error) { LastError = error.Message; }
            }, CancellationToken.None);
        }
        finally { lane.Release(); }
    }
    internal async Task AdmitAsync(MusicPlatformSession account, MusicFeedbackStart input, CancellationToken token)
    {
        await authorization.WaitAsync(token).ConfigureAwait(false);
        try
        {
            Guard(account, token);
            var settings = await preferences.GetFeedbackSettingsAsync(token).ConfigureAwait(false);
            MusicFeedbackService.Require(settings.Enabled.Contains("wy"), "SESSION_CHANGED");
            var value = NeteasePlaybackTransport.Start(account, input, settings.Revision);
            await NeteasePlaybackOutboxStore.UpsertAsync(database, value, CancellationToken.None).ConfigureAwait(false);
        }
        finally { authorization.Release(); }
    }
    internal async Task RecordEndLocallyAsync(MusicPlatformSession account, Guid id, MusicFeedbackEnd end, CancellationToken token)
    {
        await authorization.WaitAsync(token).ConfigureAwait(false);
        try
        {
            token.ThrowIfCancellationRequested();
            MusicFeedbackService.Require(initialized && account.Platform == "wy" && accounts.IsCurrent(account), "SESSION_CHANGED");
            await database.WriteAsync(db =>
            {
                int changed = db.Execute("""
                    UPDATE windows_music_feedback_outbox SET end_event_id=$eid,end_at_ms=$at,end_inflight=0,
                        end_position_sec=$media,end_realtime_sec=$real,end_reason=$reason,end_rate=$rate
                    WHERE playback_id=$id AND account_scope=$scope AND account_user_id=$uid
                    """, ("$eid", Guid.NewGuid().ToString("D")), ("$at", end.EndedAt.ToUnixTimeMilliseconds()),
                    ("$media", end.MediaListened), ("$real", end.Listened), ("$reason", end.Reason), ("$rate", end.Rate),
                    ("$id", id.ToString("D")), ("$scope", account.Scope), ("$uid", account.UserId));
                if (changed == 0) DebugLog.Warn(DebugCategories.MusicPlayback, "feedback.outbox", "end_row_missing", new { playbackId = id });
                return true;
            }, CancellationToken.None).ConfigureAwait(false);
        }
        finally { authorization.Release(); }
    }
    private void Guard(MusicPlatformSession account, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        MusicFeedbackService.Require(!stopping && accounts.IsCurrent(account), "SESSION_CHANGED");
    }
    private async Task DrainCoreAsync(CancellationToken token)
    {
        if (stopping || !initialized) return;
        using var request = CancellationTokenSource.CreateLinkedTokenSource(token, network.Token);
        var settings = await preferences.GetFeedbackSettingsAsync(request.Token).ConfigureAwait(false);
        var account = settings.Enabled.Contains("wy") ? await accounts.AcquireAsync("wy", request.Token).ConfigureAwait(false) : null;
        var rows = await NeteasePlaybackOutboxStore.ReadAsync(database, request.Token).ConfigureAwait(false);
        foreach (var row in rows.Entries)
        {
            if (account is null || !row.Account.Matches(account) || row.ConsentRevision > settings.Revision)
            {
                await NeteasePlaybackOutboxStore.DeleteAsync(database, row.PlaybackId, CancellationToken.None).ConfigureAwait(false);
                continue;
            }
            var value = row;
            foreach (var next in new[] { row.Start, row.End }.OfType<NeteasePlaybackEvent>())
            {
                if (stopping) return;
                Guard(account, request.Token);
                if (!await preferences.IsFeedbackEnabledAsync("wy", request.Token).ConfigureAwait(false)) return;
                if (next.Inflight) { await NeteasePlaybackOutboxStore.DeleteAsync(database, row.PlaybackId, CancellationToken.None).ConfigureAwait(false); break; }
                using var upload = await transport.PrepareAsync(account, value, next, request.Token).ConfigureAwait(false);
                bool start = value.Start?.Id == next.Id;
                // Update only this event: end may be recorded while start is on the wire.
                Task SetInflightAsync(bool inflight) => database.WriteAsync(db => db.Execute(start
                    ? "UPDATE windows_music_feedback_outbox SET start_inflight=$flag WHERE start_event_id=$id"
                    : "UPDATE windows_music_feedback_outbox SET end_inflight=$flag WHERE end_event_id=$id",
                    ("$flag", inflight ? 1 : 0), ("$id", next.Id.ToString("D"))), CancellationToken.None);
                await SetInflightAsync(true).ConfigureAwait(false);
                try { await upload.SendAsync(request.Token).ConfigureAwait(false); LastError = null; }
                catch (Exception error) when (error is MusicFeedbackException { WriteStatus: "notSent" } or OperationCanceledException)
                {
                    await SetInflightAsync(false).ConfigureAwait(false);
                    LastError = error.Message;
                    return;
                }
                catch
                {
                    LastError = "FEEDBACK_UPLOAD_UNCONFIRMED";
                    await NeteasePlaybackOutboxStore.DeleteAsync(database, row.PlaybackId, CancellationToken.None).ConfigureAwait(false);
                    throw;
                }
                value = start ? value with { Start = null, StartConfirmed = true } : value with { End = null };
                if (!start) await NeteasePlaybackOutboxStore.DeleteAsync(database, row.PlaybackId, CancellationToken.None).ConfigureAwait(false);
                else await database.WriteAsync(db => db.Execute("""
                    UPDATE windows_music_feedback_outbox SET start_confirmed=1,
                        start_event_id=NULL,start_at_ms=NULL,start_inflight=NULL,start_position_sec=NULL,
                        start_realtime_sec=NULL,start_reason=NULL,start_rate=NULL WHERE start_event_id=$id
                    """, ("$id", next.Id.ToString("D"))), CancellationToken.None).ConfigureAwait(false);
            }
        }
    }
    internal async Task AuthorizationChangedAsync()
    {
        await authorization.WaitAsync().ConfigureAwait(false);
        try
        {
            var old = network; old.Cancel();
            await lane.WaitAsync().ConfigureAwait(false);
            try
            {
                old.Dispose(); network = new();
                await database.WriteAsync(db => { db.Execute("DELETE FROM windows_music_feedback_outbox"); return true; }, CancellationToken.None).ConfigureAwait(false);
            }
            finally { lane.Release(); }
        }
        finally { authorization.Release(); }
    }
    internal async Task DrainAsync(CancellationToken token = default)
    {
        await lane.WaitAsync(token).ConfigureAwait(false);
        try { await DrainCoreAsync(token).ConfigureAwait(false); }
        finally { lane.Release(); }
    }
    internal Task PrepareShutdownAsync()
    {
        stopping = true;
        network.Cancel();
        return Task.CompletedTask;
    }
    public async ValueTask DisposeAsync() { await PrepareShutdownAsync().ConfigureAwait(false); if (startupDrain is { } pending) await pending.ConfigureAwait(false); network.Dispose(); lane.Dispose(); authorization.Dispose(); }
}

internal sealed class NeteasePlaybackTransport(IMusicPlatformSessionSource accounts, MusicPlatformClient client)
{
    private readonly MusicPlatformClient client = client;
    internal async Task QualifyAccountAsync(MusicPlatformSession account, CancellationToken token)
    {
        Guard(account, token);
        try { _ = await client.RequestAsync("wy", "feedback.qualify", new { }, account, token, () => Guard(account, token)).ConfigureAwait(false); }
        catch (MusicPlatformException error) { throw new MusicFeedbackException(error.Code); }
    }
    internal async Task<Upload> PrepareAsync(MusicPlatformSession account, NeteasePlaybackPending value,
        NeteasePlaybackEvent next, CancellationToken token)
    {
        MusicFeedbackService.Require(value.Account.Matches(account), "SESSION_CHANGED");
        await QualifyAccountAsync(account, token).ConfigureAwait(false);
        bool start = value.Start?.Id == next.Id;
        MusicFeedbackService.Require(start || value.End?.Id == next.Id, "INSTANCE_MISMATCH");
        var facts = JsonSerializer.SerializeToElement(new
        {
            @event = start ? "start" : "end", occurredAt = next.At / 1000d, listened = next.Realtime,
            mediaListened = next.Time, reason = next.Reason, rate = next.Rate,
            target = new { nativeId = value.RecordingId, source = value.Source ?? "", sourceId = value.SourceId ?? "",
                algorithm = value.Algorithm ?? "", origin = new { kind = value.PlayScene ?? "" } }
        });
        return new(this, account, facts);
    }
    internal static NeteasePlaybackPending Start(MusicPlatformSession account, MusicFeedbackStart input, long revision)
    {
        string? source = input.Source is "" or "unknown" ? null : input.Source;
        string? sourceId = source is not null && input.SourceId.Length > 0 ? input.SourceId : null;
        string? scene = null;
        if (input.Recommendation is { Platform: "wy" } origin)
        {
            if (origin.Kind == "heartbeat") scene = "heartbeat";
            source = origin.FeedbackSource.Length > 0 ? origin.FeedbackSource :
                origin.Kind == "fm" && origin.Provider != "rule" ? "userfm" : null;
            sourceId = source is not null && origin.Metadata is { ValueKind: JsonValueKind.Object } metadata &&
                metadata.TryGetProperty("feedbackSourceId", out var id) && id.ValueKind == JsonValueKind.String &&
                id.GetString() is { Length: > 0 } upstreamId ? upstreamId : null;
        }
        return new(input.PlaybackId, NeteasePlaybackAccount.From(account), revision, input.Recording.Id,
            source, sourceId, input.Algorithm.Length > 0 ? input.Algorithm : null, false,
            new(Guid.NewGuid(), input.AdmittedAt.ToUnixTimeMilliseconds(), false, 0, 0, ""), null,
            scene);
    }

    private void Guard(MusicPlatformSession account, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        MusicFeedbackService.Require(account.Platform == "wy" && accounts.IsCurrent(account), "SESSION_CHANGED");
    }
    internal sealed class Upload(NeteasePlaybackTransport owner, MusicPlatformSession account, JsonElement facts) : IDisposable
    {
        private JsonElement payload = facts;
        internal async Task SendAsync(CancellationToken token)
        {
            owner.Guard(account, token);
            try
            {
                var receipt = await owner.client.RequestAsync("wy", "feedback.upload", new { events = new[] { payload } }, account, token,
                    () => owner.Guard(account, token)).ConfigureAwait(false);
                string status = receipt.GetProperty("status").GetString()!;
                if (status != "confirmed") throw new MusicFeedbackException(receipt.GetProperty("errorCode").GetString() ?? "UPSTREAM_UNCONFIRMED", status);
            }
            catch (MusicPlatformException error) { throw new MusicFeedbackException(error.Code); }
        }
        public void Dispose() { payload = default; }
    }
}
