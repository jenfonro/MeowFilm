using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Feedback;

/// <summary>Consumes actual playback samples and owns one attempt per platform and occurrence.</summary>
public sealed class MusicFeedbackService : IAsyncDisposable
{
    private readonly MusicPreferencesService preferences;
    private readonly IMusicPlatformSessionSource accounts;
    private readonly MusicPlatformClient client;
    private readonly NeteasePlaybackOutbox outbox;
    private readonly object gate = new();
    private readonly HashSet<Task> pending = [];
    private readonly Dictionary<string, Attempt> attempts = [];
    private MusicFeedbackSelection? selection;
    private double position, duration, rate = 1, listened, mediaListened;
    private long observedAt;
    private bool running, started;
    private volatile bool stopping;
    private readonly HashSet<Attempt> live = [];
    private Guid playbackId;
    private DateTimeOffset startedAt;
    private string mode = "circulation";
    public string? LastError { get; private set; }
    private sealed class Attempt(MusicFeedbackSelection selection, string platform)
    {
        internal readonly MusicFeedbackSelection Selection = selection;
        internal readonly string Platform = platform;
        internal readonly CancellationTokenSource Cancellation = new();
        internal Task Completion = Task.CompletedTask;
        internal Task Begin = Task.CompletedTask;
        internal MusicPlatformSession? Account;
        internal MusicFeedbackStart? Start;
        internal string? SessionId;
        internal bool Accepted;
        internal double Before, MediaBefore;
        internal required MusicFeedbackStart Input;
        internal Guid Occurrence;
        internal bool Finishing;
        internal bool Disposed;
    }
    internal MusicFeedbackService(MusicPreferencesService preferences, IMusicPlatformSessionSource accounts,
        MusicPlatformClient client, IStorageDatabase database)
    {
        this.preferences = preferences; this.accounts = accounts; this.client = client;
        outbox = new(database, preferences, accounts, client);
        preferences.FeedbackSettingsChanged += SettingsChanged;
    }
    internal static void Require(bool condition, string code = "INVALID_REQUEST") { if (!condition) throw new MusicFeedbackException(code); }
    internal Task InitializeAsync(CancellationToken token = default) => outbox.InitializeAsync(token);
    public Task<MusicFeedbackSettings> SaveSettingsAsync(long revision, IReadOnlyList<string> enabled, CancellationToken token = default) => preferences.SaveFeedbackSettingsAsync(revision, enabled, token);
    public void Select(MusicFeedbackSelection value)
    {
        lock (gate)
        {
            if (stopping) return;
            Finish("ui"); selection = value; playbackId = Guid.NewGuid();
            listened = mediaListened = 0; started = running = false;
        }
    }
    public void UpdateSelection(MusicFeedbackSelection value)
    {
        lock (gate) if (selection?.EntryId == value.EntryId) selection = selection with { Song = value.Song };
    }
    public void Started(string entryId, double position, double duration, double rate = 1, int mode = 1)
    {
        lock (gate)
        {
            if (stopping || selection?.EntryId != entryId) return;
            if (!started) { started = true; startedAt = DateTimeOffset.UtcNow; observedAt = TimeProvider.System.GetTimestamp(); }
            Observe(entryId, position, duration, true, rate, mode);
        }
    }
    public void Observe(string entryId, double position, double duration, bool isPlaying, double rate = 1, int mode = 1)
    {
        lock (gate)
        {
            if (selection?.EntryId != entryId || !started || stopping) return;
            Require(double.IsFinite(position) && double.IsFinite(duration) && double.IsFinite(rate) && position >= 0 && duration >= 0 && rate > 0);
            long now = TimeProvider.System.GetTimestamp();
            double wall = TimeProvider.System.GetElapsedTime(observedAt, now).TotalSeconds;
            double delta = Math.Max(0, position - this.position);
            if (running) { listened += Math.Min(wall, delta / this.rate); mediaListened += Math.Min(wall * this.rate, delta); }
            observedAt = now; this.position = position; this.duration = duration; this.rate = rate; running = isPlaying;
            this.mode = mode switch { 2 => "random", 3 => "single", _ => "circulation" };
            if (!running) return;
            foreach (string platform in new[] { "wy", "tx", "kg" })
            {
                if (attempts.ContainsKey(platform)) continue;
                if (platform == "kg" && duration <= 0) continue;
                var recording = MusicFeedbackIdentity.Resolve(selection.Song, platform);
                if (recording is null) continue;
                var input = MusicFeedbackIdentity.Start(new(), selection, recording, duration, position, rate, this.mode) with
                { PlaybackId = playbackId, EntryId = selection.EntryId, StartedAt = startedAt, AdmittedAt = DateTimeOffset.UtcNow };
                var attempt = new Attempt(selection, platform) { Input = input with { PlaybackId = Guid.NewGuid() }, Occurrence = playbackId, Before = listened, MediaBefore = mediaListened };
                attempts.Add(platform, attempt); live.Add(attempt);
                attempt.Begin = TrackAsync(() => BeginAsync(attempt));
            }
        }
    }
    private async Task BeginAsync(Attempt attempt)
    {
        await Task.Yield();
        var token = attempt.Cancellation.Token;
        if (!await preferences.IsFeedbackEnabledAsync(attempt.Platform, token).ConfigureAwait(false)) return;
        var account = await accounts.AcquireAsync(attempt.Platform, token).ConfigureAwait(false);
        if (account is null) return;
        MusicFeedbackStart input = attempt.Input;
        var recording = input.Recording;
        lock (gate)
        {
            if (stopping || token.IsCancellationRequested || !accounts.IsCurrent(account)) return;
            attempt.Start = input; attempt.Account = account;
        }
        if (attempt.Platform == "wy") await outbox.AdmitAsync(account, input, token).ConfigureAwait(false);
        else
        {
            var reply = await client.RequestAsync(attempt.Platform, attempt.Platform == "tx" ? "feedback.prepare" : "feedback.send",
                new { @event = "start", recording = input.Recording, duration = input.Duration, target = new { nativeId = recording.Id, mixsongId = recording.MixSongId, automatic = input.Automatic } }, account, token).ConfigureAwait(false);
            if (attempt.Platform == "kg") Require(reply.GetProperty("status").GetString() == "confirmed", "START_UNCONFIRMED");
            attempt.SessionId = reply.GetProperty("sessionId").GetString();
        }
        attempt.Accepted = true;
        if (attempt.Platform == "wy" && !stopping) _ = TrackAsync(() => outbox.DrainAsync(token));
    }
    public void Finish(string reason = "ui")
    {
        lock (gate)
        {
            if (!stopping) FinishLocked(reason);
        }
    }
    private void FinishLocked(string reason)
    {
        string endReason = reason switch { "end" or "playend" => "playend", "error" or "exception" => "exception", "ui" => "ui", _ => "interrupt" };
        foreach (var attempt in live.Where(a => a.Occurrence == playbackId && !a.Finishing).ToArray())
        {
            attempt.Finishing = true;
            var end = new MusicFeedbackEnd(Math.Max(0, listened - attempt.Before), Math.Max(0, mediaListened - attempt.MediaBefore), duration, position, rate, endReason, mode)
            { PlaybackId = playbackId, EndedAt = DateTimeOffset.UtcNow, PlaybackListened = listened, PlaybackMediaListened = mediaListened };
            attempt.Completion = TrackAsync(async () =>
            {
                await attempt.Begin.ConfigureAwait(false);
                try
                {
                    var token = attempt.Cancellation.Token;
                    if (!attempt.Accepted || attempt.Account is not { } account || !accounts.IsCurrent(account) || !await preferences.IsFeedbackEnabledAsync(attempt.Platform, token).ConfigureAwait(false)) return;
                    if (attempt.Platform == "wy")
                    {
                        await outbox.RecordEndLocallyAsync(account, attempt.Start!.PlaybackId, end, token).ConfigureAwait(false);
                        if (!stopping) _ = TrackAsync(() => outbox.DrainAsync(token));
                    }
                    else if (!stopping && (attempt.Platform != "tx" || end.Listened >= 1))
                    {
                        var receipt = await client.RequestAsync(attempt.Platform, "feedback.send", new { @event = "end", sessionId = attempt.SessionId, listened = end.Listened, mediaListened = end.MediaListened, duration = end.Duration, position = end.Position, rate = end.Rate, reason = end.Reason, target = new { automatic = attempt.Start!.Automatic } }, account, token).ConfigureAwait(false);
                        Require(receipt.GetProperty("status").GetString() == "confirmed", "UPSTREAM_UNCONFIRMED");
                    }
                }
                finally
                {
                    await ReleaseAttemptAsync(attempt).ConfigureAwait(false);
                }
            });
        }
        attempts.Clear(); selection = null; started = running = false;
    }
    private async Task ReleaseAttemptAsync(Attempt attempt)
    {
        try
        {
            if (!stopping && (attempt.Platform is "kg" or "tx") && attempt.Account is { } account && attempt.SessionId is { } session)
                await client.RequestAsync(attempt.Platform, "feedback.release", new { sessionId = session }, account, CancellationToken.None).ConfigureAwait(false);
        }
        finally { lock (gate) { live.Remove(attempt); if (!attempt.Disposed) { attempt.Disposed = true; attempt.Cancellation.Dispose(); } } }
    }
    private void RetireLocked(Attempt attempt)
    {
        if (!attempt.Disposed) attempt.Cancellation.Cancel();
        if (attempt.Finishing) return;
        attempt.Finishing = true;
        _ = TrackAsync(async () => { await attempt.Begin.ConfigureAwait(false); await ReleaseAttemptAsync(attempt).ConfigureAwait(false); });
    }
    public void AccountChanged(string platform)
    {
        lock (gate)
        {
            foreach (var attempt in live.Where(a => a.Platform == platform).ToArray()) RetireLocked(attempt);
            attempts.Remove(platform);
        }
        if (platform == "wy") _ = TrackAsync(outbox.AuthorizationChangedAsync);
    }
    private void SettingsChanged(MusicFeedbackSettings settings)
    {
        lock (gate)
        {
            foreach (var attempt in live.Where(a => !settings.Enabled.Contains(a.Platform)).ToArray()) RetireLocked(attempt);
            foreach (var platform in attempts.Keys.Where(p => !settings.Enabled.Contains(p)).ToArray())
            {
                RetireLocked(attempts[platform]);
                attempts.Remove(platform);
            }
        }
        if (!settings.Enabled.Contains("wy")) _ = TrackAsync(outbox.AuthorizationChangedAsync);
    }
    public void Invalidate() { lock (gate) { foreach (var attempt in live.ToArray()) RetireLocked(attempt); attempts.Clear(); selection = null; started = running = false; } }
    private Task TrackAsync(Func<Task> action)
    {
        var task = Run(); lock (gate) pending.Add(task);
        _ = task.ContinueWith(done => { _ = done.Exception; lock (gate) pending.Remove(done); },
            CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
        return task;
        async Task Run()
        {
            await Task.Yield();
            try { await action().ConfigureAwait(false); }
            catch (OperationCanceledException) { }
            catch (Exception error) { LastError = MusicErrors.ErrorCode(error) ?? "FEEDBACK_FAILED"; }
        }
    }
    public async Task DrainAsync(CancellationToken token = default)
    {
        while (true) { Task[] tasks; lock (gate) tasks = pending.ToArray(); if (tasks.Length == 0) break; await Task.WhenAll(tasks).WaitAsync(token).ConfigureAwait(false); }
        if (!stopping && outbox.IsInitialized) await outbox.DrainAsync(token).ConfigureAwait(false);
    }
    public async Task PrepareShutdownAsync(CancellationToken token = default)
    {
        Task[] local;
        lock (gate)
        {
            stopping = true;
            _ = outbox.PrepareShutdownAsync();
            foreach (var attempt in live.Where(a => a.Platform != "wy").ToArray()) RetireLocked(attempt);
            FinishLocked("interrupt");
            local = live.Where(a => a.Platform == "wy").Select(a => a.Completion).ToArray();
        }
        await Task.WhenAll(local).WaitAsync(token).ConfigureAwait(false);
    }
    public async ValueTask DisposeAsync()
    {
        preferences.FeedbackSettingsChanged -= SettingsChanged;
        await PrepareShutdownAsync().ConfigureAwait(false);
        await DrainAsync().ConfigureAwait(false);
        await outbox.DisposeAsync().ConfigureAwait(false);
    }
}
