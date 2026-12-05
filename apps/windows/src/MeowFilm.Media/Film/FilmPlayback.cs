using System.Globalization;
using System.Runtime.InteropServices;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;

namespace MeowFilm.Media;

/// <summary>App-owned off-UI libmpv playback and D3D11 renderer for one resolved runtime occurrence.</summary>
public sealed class FilmPlayback : IAsyncDisposable
{
    private sealed class SeekCompletion
    {
        internal readonly TaskCompletionSource Completed = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal bool Started;
    }

    private sealed class Session
    {
        internal required string Identity;
        internal required CancellationTokenSource Lifetime;
        internal required TaskCompletionSource FirstFrame;
        internal readonly AutoResetEvent Wakeup = new(false);
        internal MpvNative.WakeupCallback? WakeupCallback;
        internal nint Handle;
        internal MpvD3D11Renderer? Renderer;
        internal FilmPlaybackCandidate? SelectedCandidate;
        internal string? Error;
        internal Task? EventTask;
        internal CancellationTokenSource? AttemptLifetime;
        internal readonly object SeekGate = new();
        internal SeekCompletion? Seek;
        internal bool DisplayHdr;
        internal bool EventLoopStarted, EventDisposed, Loaded, VideoConfigured, HasPresentedFrame;
        internal int Width, Height;
    }

    private readonly Func<CancellationToken, Task<IDisposable>>? acquireOutput;
    private readonly SemaphoreSlim operations = new(1, 1);
    private readonly SemaphoreSlim commands = new(1, 1);
    private readonly HashSet<Session> sessions = [];
    private readonly object sessionsGate = new();
    private readonly object debugGate = new();
    private IFilmVideoTarget? target;
    private volatile bool disposed;
    private Session? current, pending;
    private TaskCompletionSource firstFrame = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private volatile string? identity;
    private volatile bool hasOutput, buffering, paused, canSeek, muted;
    private int volume = 100, videoWidth, videoHeight;
    private double position, lastConfirmedPosition, duration, bufferedUntil, rate = 1;
    private volatile string? aspect, lastError;
    private volatile FilmMediaTracks? tracks;
    private volatile IReadOnlyList<FilmMediaChapter> chapters = [];
    private volatile MpvDiagnostics? lastDiagnostics;
    private volatile FilmOutputObservation? output;
    private object debugSnapshot = new { activeSessions = 0, hasOutput = false };
    private Task? disposal;
    private IDisposable? leaseRegistration;

    public FilmPlayback(Func<CancellationToken, Task<IDisposable>>? acquireOutput = null)
    {
        this.acquireOutput = acquireOutput;
        if (DebugLog.IsEnabled)
        {
            UpdateDebugSnapshot();
            leaseRegistration = DebugLeaseRegistry.Register("film.mpv", () =>
            {
                lock (debugGate) return debugSnapshot;
            });
        }
    }

    public void AttachTarget(IFilmVideoTarget? videoTarget) => Volatile.Write(ref target, videoTarget);

    public Task WaitForFirstFrameAsync(CancellationToken token = default) => firstFrame.Task.WaitAsync(token);

    public string? Identity => identity;
    public bool HasOutput => hasOutput;
    public bool IsBuffering => buffering;
    public bool IsPaused => paused;
    public bool CanSeek => canSeek;
    public double PositionSeconds => Volatile.Read(ref position);
    public double LastConfirmedPosition => Volatile.Read(ref lastConfirmedPosition);
    public double DurationSeconds => Volatile.Read(ref duration);
    public double BufferedUntilSeconds => Volatile.Read(ref bufferedUntil);
    public double Rate => Volatile.Read(ref rate);
    public string? Aspect => aspect;
    public int VideoWidth => Volatile.Read(ref videoWidth);
    public int VideoHeight => Volatile.Read(ref videoHeight);
    public string? LastErrorCode => lastError;
    public FilmOutputObservation? Output => output;
    public FilmMediaTracks? Tracks => tracks;
    public IReadOnlyList<FilmMediaChapter> Chapters => chapters;
    public MpvDiagnostics? LastDiagnostics => lastDiagnostics;

    public int Volume
    {
        get => Volatile.Read(ref volume);
        set
        {
            ThrowIfDisposed();
            int next = Math.Clamp(value, 0, 100);
            if (Interlocked.Exchange(ref volume, next) == next) return;
            StateChanged?.Invoke(this, EventArgs.Empty);
            _ = ApplyVolumeAsync(Volatile.Read(ref current));
        }
    }

    public bool IsMuted
    {
        get => muted;
        set
        {
            ThrowIfDisposed();
            if (muted == value) return;
            muted = value;
            StateChanged?.Invoke(this, EventArgs.Empty);
            _ = ApplyVolumeAsync(Volatile.Read(ref current));
        }
    }

    public event EventHandler? StateChanged;
    public event EventHandler? ProgressChanged;
    public event EventHandler<FilmPlaybackFailedEventArgs>? Failed;
    public event EventHandler? Ended;

    public Task PauseAsync() => Identity is { } id ? SetPausedAsync(id, true) : Task.CompletedTask;
    public Task SetPausedAsync(bool value) => Identity is { } id ? SetPausedAsync(id, value) : Task.CompletedTask;
    public Task TogglePausedAsync() => Identity is { } id ? SetPausedAsync(id, !IsPaused) : Task.CompletedTask;

    public Task SeekAsync(double seconds, CancellationToken cancellationToken = default) =>
        Identity is { } id
            ? SeekAsync(id, seconds, cancellationToken)
            : Task.FromException(new PlaybackException(PlaybackError.CommandFailed));

    public Task StopAsync() => Task.Run(() => StopCoreAsync(null));
    public Task StopAsync(string expectedOccurrenceId) => Task.Run(() => StopCoreAsync(expectedOccurrenceId));

    public Task StopForProcessExitAsync() => Task.Run(async () =>
    {
        pending?.Lifetime.Cancel();
        if (pending is { } p) { if (p.Handle != 0) MpvNative.mpv_wakeup(p.Handle); p.Wakeup.Set(); }
        current?.Lifetime.Cancel();
        if (current is { } c) { if (c.Handle != 0) MpvNative.mpv_wakeup(c.Handle); c.Wakeup.Set(); }
        await StopCoreAsync(null);
    });

    private async Task StopCoreAsync(string? expectedOccurrenceId)
    {
        if (expectedOccurrenceId is not null && identity != expectedOccurrenceId) return;
        pending?.Lifetime.Cancel();
        if (pending is { } p) { if (p.Handle != 0) MpvNative.mpv_wakeup(p.Handle); p.Wakeup.Set(); }
        current?.Lifetime.Cancel();
        if (current is { } c) { if (c.Handle != 0) MpvNative.mpv_wakeup(c.Handle); c.Wakeup.Set(); }
        await operations.WaitAsync();
        try
        {
            if (expectedOccurrenceId is not null && identity != expectedOccurrenceId) return;
            var active = current;
            current = null;
            if (active is not null) await RetireAsync(active);
            ClearOutput();
            UpdateDebugSnapshot();
        }
        finally { operations.Release(); }
    }

    public async Task<MpvDiagnostics?> ReadCurrentDiagnosticsAsync(CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        var id = identity;
        if (id is null || Volatile.Read(ref current) is null) return null;
        return await ReadDiagnosticsAsync(id, token);
    }

    public async Task SetPausedAsync(string expectedOccurrenceId, bool value)
    {
        await RunCommandAsync(expectedOccurrenceId, handle => SetProperty(handle, "pause", value ? "yes" : "no"));
        paused = value;
        StateChanged?.Invoke(this, EventArgs.Empty);
    }

    public async Task SeekAsync(string expectedOccurrenceId, double positionSeconds, CancellationToken cancellationToken = default)
    {
        if (!double.IsFinite(positionSeconds) || positionSeconds < 0) throw new PlaybackException(PlaybackError.InvalidSeek);
        ThrowIfDisposed();
        var active = Volatile.Read(ref current);
        if (active is null || active.Identity != expectedOccurrenceId)
            throw new PlaybackException(PlaybackError.CommandFailed);

        using var linked = CancellationTokenSource.CreateLinkedTokenSource(active.Lifetime.Token, cancellationToken);
        await commands.WaitAsync(linked.Token);
        var seek = new SeekCompletion();
        try
        {
            linked.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(Volatile.Read(ref current), active) || active.Handle == 0)
                throw new PlaybackException(PlaybackError.CommandFailed);
            lock (active.SeekGate) active.Seek = seek;
            SetProperty(active.Handle, "time-pos", positionSeconds.ToString(CultureInfo.InvariantCulture));
            await seek.Completed.Task.WaitAsync(linked.Token);
            linked.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(Volatile.Read(ref current), active))
                throw new PlaybackException(PlaybackError.CommandFailed);
            double confirmed = ReadNumber(active.Handle, "time-pos");
            if (!double.IsFinite(confirmed) || confirmed < 0) confirmed = positionSeconds;
            Volatile.Write(ref position, confirmed);
            Volatile.Write(ref lastConfirmedPosition, confirmed);
            ProgressChanged?.Invoke(this, EventArgs.Empty);
        }
        catch (Exception)
        {
            Volatile.Write(ref position, Volatile.Read(ref lastConfirmedPosition));
            ProgressChanged?.Invoke(this, EventArgs.Empty);
            throw;
        }
        finally
        {
            lock (active.SeekGate)
                if (ReferenceEquals(active.Seek, seek)) active.Seek = null;
            commands.Release();
        }
    }

    public Task PlayAsync(string occurrenceId, IReadOnlyList<FilmPlaybackCandidate> candidates,
        double startPosition, bool startPaused, CancellationToken token = default) =>
        Task.Run(() => PlayCoreAsync(occurrenceId, candidates, startPosition, startPaused, token), token);

    private async Task PlayCoreAsync(string occurrenceId, IReadOnlyList<FilmPlaybackCandidate> candidates,
        double startPosition, bool startPaused, CancellationToken token)
    {
        if (string.IsNullOrWhiteSpace(occurrenceId) || candidates.Count == 0 ||
            !double.IsFinite(startPosition) || startPosition < 0)
            throw new PlaybackException(PlaybackError.InvalidRequest);
        token.ThrowIfCancellationRequested();
        ThrowIfDisposed();
        var activeTarget = Volatile.Read(ref target) ?? throw new PlaybackException(PlaybackError.InvalidRequest);

        pending?.Lifetime.Cancel();
        if (pending is { } p) { if (p.Handle != 0) MpvNative.mpv_wakeup(p.Handle); p.Wakeup.Set(); }
        await operations.WaitAsync(token);
        var session = new Session
        {
            Identity = occurrenceId,
            Lifetime = CancellationTokenSource.CreateLinkedTokenSource(token),
            FirstFrame = new(TaskCreationOptions.RunContinuationsAsynchronously)
        };
        try
        {
            ThrowIfDisposed();
            firstFrame = new(TaskCreationOptions.RunContinuationsAsynchronously);
            var oldCurrent = current;
            pending = session;
            current = null;
            if (oldCurrent is not null) await RetireAsync(oldCurrent);
            ClearOutput();
            lastError = null;
            StateChanged?.Invoke(this, EventArgs.Empty);
            lock (sessionsGate) sessions.Add(session);

            var candidateErrorCode = PlaybackError.OpenFailed;
            foreach (var candidate in candidates)
            {
                token.ThrowIfCancellationRequested();
                session.Lifetime.Token.ThrowIfCancellationRequested();
                try
                {
                    session.SelectedCandidate = candidate;
                    session.Loaded = false;
                    session.VideoConfigured = false;
                    session.Width = session.Height = 0;
                    session.HasPresentedFrame = false;
                    session.EventDisposed = false;
                    session.Error = null;
                    if (session.Handle != 0)
                        await CloseAttemptAsync(session);

                    session.FirstFrame = new(TaskCreationOptions.RunContinuationsAsynchronously);
                    session.Handle = MpvNative.mpv_create();
                    if (session.Handle == 0) throw new PlaybackException(PlaybackError.NativeUnavailable);

                    await activeTarget.WaitForTargetAsync(session.Lifetime.Token);
                    var targetDesc = activeTarget.Describe();
                    bool initialHdr = MpvD3D11Renderer.QueryDisplayHdr(targetDesc.Window);
                    session.DisplayHdr = initialHdr;

                    Configure(session.Handle, candidate, startPosition, initialHdr, Volatile.Read(ref rate), aspect);
                    MpvNative.Check(MpvNative.mpv_initialize(session.Handle));
                    session.Renderer = new MpvD3D11Renderer(session.Handle, activeTarget,
                        hdr => OnDisplayHdrChanged(session, hdr));
                    if (session.Renderer.DisplayHdr != session.DisplayHdr)
                        OnDisplayHdrChanged(session, session.Renderer.DisplayHdr);

                    Observe(session.Handle, "time-pos", MpvNative.FormatDouble);
                    Observe(session.Handle, "duration", MpvNative.FormatDouble);
                    Observe(session.Handle, "demuxer-cache-time", MpvNative.FormatDouble);
                    Observe(session.Handle, "pause", MpvNative.FormatFlag);
                    Observe(session.Handle, "paused-for-cache", MpvNative.FormatFlag);
                    Observe(session.Handle, "seekable", MpvNative.FormatFlag);
                    Observe(session.Handle, "video-params/w", MpvNative.FormatInt64);
                    Observe(session.Handle, "video-params/h", MpvNative.FormatInt64);
                    Observe(session.Handle, "hwdec-current", MpvNative.FormatString);
                    Observe(session.Handle, "video-params/gamma", MpvNative.FormatString);
                    Observe(session.Handle, "track-list", MpvNative.FormatNone);
                    Observe(session.Handle, "chapter-list", MpvNative.FormatNone);

                    MpvNative.mpv_request_event(session.Handle, MpvNative.EventFileLoaded, 1);
                    MpvNative.mpv_request_event(session.Handle, MpvNative.EventVideoReconfig, 1);
                    MpvNative.mpv_request_event(session.Handle, MpvNative.EventEndFile, 1);
                    MpvNative.mpv_request_event(session.Handle, MpvNative.EventSeek, 1);
                    MpvNative.mpv_request_event(session.Handle, MpvNative.EventPlaybackRestart, 1);
                    StartEventLoop(session);

                    Command(session.Handle, "loadfile", candidate.Address.AbsoluteUri, "replace");
                    await session.FirstFrame.Task.WaitAsync(TimeSpan.FromSeconds(45), session.Lifetime.Token);
                    token.ThrowIfCancellationRequested();
                    session.Lifetime.Token.ThrowIfCancellationRequested();

                    using (var permit = acquireOutput is null ? null : await acquireOutput(session.Lifetime.Token))
                    {
                        ThrowIfDisposed();
                        if (!ReferenceEquals(pending, session) || session.Lifetime.IsCancellationRequested)
                            throw new OperationCanceledException(session.Lifetime.Token);

                        SetVolume(session);
                        SetProperty(session.Handle, "mute", muted ? "yes" : "no");
                        SetProperty(session.Handle, "pause", startPaused ? "yes" : "no");

                        double initialPos = ReadNumber(session.Handle, "time-pos");
                        if (!double.IsFinite(initialPos) || initialPos < 0) initialPos = startPosition;
                        double initialDur = ReadNumber(session.Handle, "duration");
                        double initialCache = ReadNumber(session.Handle, "demuxer-cache-time");

                        current = session;
                        pending = null;
                        identity = occurrenceId;
                        lastError = null;
                        Volatile.Write(ref videoWidth, session.Width);
                        Volatile.Write(ref videoHeight, session.Height);
                        Volatile.Write(ref position, Math.Max(0, initialPos));
                        Volatile.Write(ref lastConfirmedPosition, Math.Max(0, initialPos));
                        Volatile.Write(ref duration, Math.Max(0, initialDur));
                        Volatile.Write(ref bufferedUntil, Math.Max(initialPos, initialCache));
                        paused = ReadFlag(session.Handle, "pause") != 0;
                        buffering = ReadFlag(session.Handle, "paused-for-cache") != 0;
                        canSeek = ReadFlag(session.Handle, "seekable") != 0;
                        tracks = CaptureTracks(session);
                        chapters = CaptureChapters(session);
                        output = CaptureOutput(session);
                        hasOutput = true;
                        firstFrame.TrySetResult();
                        UpdateDebugSnapshot();
                        StateChanged?.Invoke(this, EventArgs.Empty);
                        ProgressChanged?.Invoke(this, EventArgs.Empty);
                    }
                    return;
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested || session.Lifetime.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception error)
                {
                    candidateErrorCode = session.Error ?? Safe(error).Code;
                    if (ReferenceEquals(current, session)) current = null;
                    await CloseAttemptAsync(session);
                }
            }

            lastError = candidateErrorCode;
            StateChanged?.Invoke(this, EventArgs.Empty);
            throw new PlaybackException(candidateErrorCode);
        }
        finally
        {
            if (!ReferenceEquals(current, session))
            {
                if (ReferenceEquals(pending, session)) pending = null;
                await RetireAsync(session);
                ClearOutput();
            }
            operations.Release();
        }
    }

    private void OnDisplayHdrChanged(Session session, bool displayHdr)
    {
        session.DisplayHdr = displayHdr;
        var handle = session.Handle;
        if (handle == 0 || session.Lifetime.IsCancellationRequested) return;
        _ = Task.Run(async () =>
        {
            await commands.WaitAsync();
            try
            {
                if (session.Handle != handle || session.Lifetime.IsCancellationRequested) return;
                SetProperty(handle, "target-colorspace-hint", displayHdr ? "yes" : "no");
                SetProperty(handle, "target-trc", displayHdr ? "linear" : "srgb");
                if (ReferenceEquals(Volatile.Read(ref current), session))
                {
                    output = CaptureOutput(session);
                    UpdateDebugSnapshot();
                    StateChanged?.Invoke(this, EventArgs.Empty);
                }
            }
            catch (Exception error)
            {
                if (DebugLog.IsEnabled)
                    DebugLog.Warn(DebugCategories.FilmPlayback, "mpv", "hdr.update_failed",
                        new { identity = session.Identity }, error: error);
            }
            finally { commands.Release(); }
        });
    }

    private static void Configure(nint handle, FilmPlaybackCandidate candidate, double position, bool displayHdr,
        double rate, string? aspect)
    {
        var normalized = NativeHttpMediaPolicy.ValidateRequest(candidate.Address, candidate.Headers, allowAdaptive: true);
        SetOption(handle, "vo", "libmpv"); SetOption(handle, "ao", "wasapi");
        SetOption(handle, "hwdec", "d3d11va"); SetOption(handle, "keep-open", "no");
        SetOption(handle, "config", "no"); SetOption(handle, "vo-mmcss-profile", "Playback");
        SetOption(handle, "target-colorspace-hint", displayHdr ? "yes" : "no");
        SetOption(handle, "target-colorspace-hint-mode", "target");
        SetOption(handle, "target-prim", "bt.709");
        SetOption(handle, "target-trc", displayHdr ? "linear" : "srgb");
        SetOption(handle, "tone-mapping", "spline");
        SetOption(handle, "speed", rate.ToString(CultureInfo.InvariantCulture));
        SetOption(handle, "video-aspect-override", aspect ?? "no");
        SetOption(handle, "idle", "yes"); SetOption(handle, "force-window", "no");
        SetOption(handle, "audio-display", "no"); SetOption(handle, "terminal", "no");
        var headers = string.Join(",", normalized
            .Where(pair => !pair.Key.Equals("user-agent", StringComparison.OrdinalIgnoreCase) &&
                !pair.Key.Equals("referer", StringComparison.OrdinalIgnoreCase))
            .Select(pair => $"'{pair.Key}: {EscapeListValue(pair.Value)}'"));
        SetOption(handle, "http-header-fields", headers);
        if (normalized.TryGetValue("user-agent", out var userAgent)) SetOption(handle, "user-agent", userAgent);
        if (normalized.TryGetValue("referer", out var referer)) SetOption(handle, "referrer", referer);
        if (position > 0) SetOption(handle, "start", position.ToString(CultureInfo.InvariantCulture));
        SetOption(handle, "pause", "yes");
        SetOption(handle, "mute", "yes");
    }

    private void StartEventLoop(Session session)
    {
        if (session.EventLoopStarted) return;
        session.EventLoopStarted = true;
        session.AttemptLifetime = CancellationTokenSource.CreateLinkedTokenSource(session.Lifetime.Token);
        var handle = session.Handle;
        var token = session.AttemptLifetime.Token;
        session.WakeupCallback = _ => session.Wakeup.Set();
        MpvNative.mpv_set_wakeup_callback(handle, session.WakeupCallback, 0);
        session.EventTask = Task.Run(() => EventLoop(session, handle, token));
    }

    private void EventLoop(Session session, nint handle, CancellationToken token)
    {
        try
        {
            while (!token.IsCancellationRequested)
            {
                while (!token.IsCancellationRequested)
                {
                    var pointer = MpvNative.mpv_wait_event(handle, 0);
                    if (pointer == 0) break;
                    var value = Marshal.PtrToStructure<MpvNative.Event>(pointer);
                    if (value.EventId == MpvNative.EventNone) break;
                    if (value.EventId == MpvNative.EventShutdown) return;

                    if (value.EventId == MpvNative.EventSeek)
                    {
                        lock (session.SeekGate)
                            if (session.Seek is { } seek) seek.Started = true;
                    }
                    else if (value.EventId == MpvNative.EventPlaybackRestart)
                    {
                        lock (session.SeekGate)
                            if (session.Seek is { Started: true } seek) seek.Completed.TrySetResult();
                    }
                    else if (value.EventId == MpvNative.EventLogMessage && value.Data != 0)
                    {
                        var message = Marshal.PtrToStructure<MpvNative.EventLogMessageData>(value.Data);
                        if (message.LogLevel <= 30 && DebugLog.IsEnabled)
                            DebugLog.Warn(DebugCategories.FilmPlayback, "mpv", "native.warning",
                                new { identity = session.Identity, message = "libmpv playback warning" });
                    }
                    else if (value.EventId == MpvNative.EventFileLoaded)
                    {
                        session.Loaded = true;
                    }
                    else if (value.EventId == MpvNative.EventVideoReconfig)
                    {
                        session.Width = (int)Math.Max(0, ReadNumber(session.Handle, "video-params/w"));
                        session.Height = (int)Math.Max(0, ReadNumber(session.Handle, "video-params/h"));
                        session.VideoConfigured = session.Width > 0 && session.Height > 0;
                        session.Renderer?.NotifyUpdate();
                        if (session.VideoConfigured && session.HasPresentedFrame) session.FirstFrame.TrySetResult();
                    }
                    else if (value.EventId == MpvNative.EventEndFile && value.Data != 0)
                    {
                        var ending = Marshal.PtrToStructure<MpvNative.EndFileEvent>(value.Data);
                        if (ending.Reason == MpvNative.EndReasonRedirect) continue;
                        if (ending.Reason == MpvNative.EndReasonEof)
                        {
                            if (!session.VideoConfigured) session.FirstFrame.TrySetException(new PlaybackException(PlaybackError.OpenFailed));
                            if (ReferenceEquals(Volatile.Read(ref current), session) && !session.EventDisposed)
                            {
                                session.EventDisposed = true;
                                Ended?.Invoke(this, EventArgs.Empty);
                            }
                            return;
                        }
                        if (ending.Reason == MpvNative.EndReasonError)
                        {
                            session.Error = MpvNative.MapError(ending.Error);
                            bool duringUserSeek;
                            lock (session.SeekGate)
                            {
                                duringUserSeek = session.Seek is not null;
                                if (session.Seek is { } seek)
                                    seek.Completed.TrySetException(new PlaybackException(session.Error));
                            }
                            session.FirstFrame.TrySetException(new PlaybackException(session.Error));
                            if (ReferenceEquals(Volatile.Read(ref current), session) && !token.IsCancellationRequested)
                                Report(new PlaybackException(session.Error), duringUserSeek);
                            return;
                        }
                    }
                    else if (value.EventId == MpvNative.EventPropertyChange && value.Data != 0)
                    {
                        HandlePropertyChange(session, Marshal.PtrToStructure<MpvNative.EventProperty>(value.Data));
                    }
                }

                if (session.Renderer?.FirstPresent.IsCompletedSuccessfully == true && !session.HasPresentedFrame)
                {
                    session.HasPresentedFrame = true;
                    if (session.VideoConfigured) session.FirstFrame.TrySetResult();
                }
                if (session.Renderer?.RenderFailure is { } failure)
                {
                    session.Error = Safe(failure).Code;
                    session.FirstFrame.TrySetException(failure);
                    if (ReferenceEquals(Volatile.Read(ref current), session) && !token.IsCancellationRequested)
                        Report(failure, duringUserSeek: false);
                    return;
                }

                if (!token.IsCancellationRequested) session.Wakeup.WaitOne();
            }
        }
        catch (Exception error)
        {
            session.Error = Safe(error).Code;
            session.FirstFrame.TrySetException(Safe(error));
            if (ReferenceEquals(Volatile.Read(ref current), session) && !token.IsCancellationRequested)
                Report(error, duringUserSeek: false);
        }
        finally
        {
            lock (session.SeekGate)
            {
                if (token.IsCancellationRequested) session.Seek?.Completed.TrySetCanceled(token);
                else session.Seek?.Completed.TrySetException(new PlaybackException(session.Error ?? PlaybackError.InvalidSeek));
            }
        }
    }

    private void HandlePropertyChange(Session session, MpvNative.EventProperty property)
    {
        if (!ReferenceEquals(Volatile.Read(ref current), session) || disposed || session.Lifetime.IsCancellationRequested)
            return;
        if (property.Name == 0 || Marshal.PtrToStringUTF8(property.Name) is not { } name) return;

        switch (name)
        {
            case "time-pos":
                if (property.Format == MpvNative.FormatDouble && property.Data != 0)
                {
                    bool seeking;
                    lock (session.SeekGate) seeking = session.Seek is not null;
                    if (seeking) return;
                    double val = Marshal.PtrToStructure<double>(property.Data);
                    if (double.IsFinite(val) && val >= 0)
                    {
                        Volatile.Write(ref position, val);
                        if (session.HasPresentedFrame) Volatile.Write(ref lastConfirmedPosition, val);
                        UpdateDebugSnapshot();
                        ProgressChanged?.Invoke(this, EventArgs.Empty);
                    }
                }
                break;
            case "duration":
                if (property.Format == MpvNative.FormatDouble && property.Data != 0)
                {
                    double val = Marshal.PtrToStructure<double>(property.Data);
                    if (double.IsFinite(val) && val >= 0)
                    {
                        Volatile.Write(ref duration, val);
                        UpdateDebugSnapshot();
                        ProgressChanged?.Invoke(this, EventArgs.Empty);
                    }
                }
                break;
            case "demuxer-cache-time":
                if (property.Format == MpvNative.FormatDouble && property.Data != 0)
                {
                    double val = Marshal.PtrToStructure<double>(property.Data);
                    if (double.IsFinite(val) && val >= 0)
                    {
                        Volatile.Write(ref bufferedUntil, Math.Max(Volatile.Read(ref position), val));
                        UpdateDebugSnapshot();
                        ProgressChanged?.Invoke(this, EventArgs.Empty);
                    }
                }
                break;
            case "pause":
                if (property.Format == MpvNative.FormatFlag && property.Data != 0)
                {
                    paused = Marshal.ReadInt32(property.Data) != 0;
                    UpdateDebugSnapshot();
                    StateChanged?.Invoke(this, EventArgs.Empty);
                }
                break;
            case "paused-for-cache":
                if (property.Format == MpvNative.FormatFlag && property.Data != 0)
                {
                    buffering = Marshal.ReadInt32(property.Data) != 0;
                    UpdateDebugSnapshot();
                    StateChanged?.Invoke(this, EventArgs.Empty);
                }
                break;
            case "seekable":
                if (property.Format == MpvNative.FormatFlag && property.Data != 0)
                {
                    canSeek = Marshal.ReadInt32(property.Data) != 0;
                    UpdateDebugSnapshot();
                    StateChanged?.Invoke(this, EventArgs.Empty);
                }
                break;
            case "video-params/w":
                if (property.Format == MpvNative.FormatInt64 && property.Data != 0)
                {
                    Volatile.Write(ref videoWidth, (int)Math.Max(0, Marshal.ReadInt64(property.Data)));
                    UpdateDebugSnapshot();
                    StateChanged?.Invoke(this, EventArgs.Empty);
                }
                break;
            case "video-params/h":
                if (property.Format == MpvNative.FormatInt64 && property.Data != 0)
                {
                    Volatile.Write(ref videoHeight, (int)Math.Max(0, Marshal.ReadInt64(property.Data)));
                    UpdateDebugSnapshot();
                    StateChanged?.Invoke(this, EventArgs.Empty);
                }
                break;
            case "hwdec-current":
            case "video-params/gamma":
                output = CaptureOutput(session);
                UpdateDebugSnapshot();
                StateChanged?.Invoke(this, EventArgs.Empty);
                break;
            case "track-list":
                tracks = CaptureTracks(session);
                output = CaptureOutput(session);
                UpdateDebugSnapshot();
                StateChanged?.Invoke(this, EventArgs.Empty);
                break;
            case "chapter-list":
                chapters = CaptureChapters(session);
                UpdateDebugSnapshot();
                StateChanged?.Invoke(this, EventArgs.Empty);
                break;
        }
    }

    private static void Observe(nint handle, string property, int format) =>
        MpvNative.Check(MpvNative.mpv_observe_property(handle, 0, property, format));
    private static string EscapeListValue(string value) => value.Replace("\\", "\\\\", StringComparison.Ordinal)
        .Replace("'", "\\'", StringComparison.Ordinal).Replace(",", "\\,", StringComparison.Ordinal);
    private static void SetOption(nint handle, string name, string value) => MpvNative.Check(MpvNative.mpv_set_option_string(handle, name, value));
    private static void SetProperty(nint handle, string name, string value) => MpvNative.Check(MpvNative.mpv_set_property_string(handle, name, value));

    private static int ReadFlag(nint handle, string name)
    {
        var buffer = Marshal.AllocHGlobal(sizeof(int));
        try
        {
            int result = MpvNative.mpv_get_property(handle, name, MpvNative.FormatFlag, buffer);
            if (result == MpvNative.ErrorPropertyUnavailable) return 0;
            MpvNative.Check(result);
            return Marshal.ReadInt32(buffer);
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static double ReadNumber(nint handle, string name)
    {
        var buffer = Marshal.AllocHGlobal(sizeof(double));
        try
        {
            int result = MpvNative.mpv_get_property(handle, name, MpvNative.FormatDouble, buffer);
            if (result == MpvNative.ErrorPropertyUnavailable) return 0;
            MpvNative.Check(result);
            return Marshal.PtrToStructure<double>(buffer);
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static string ReadString(nint handle, string name)
    {
        nint buffer = Marshal.AllocHGlobal(IntPtr.Size);
        try
        {
            int result = MpvNative.mpv_get_property(handle, name, MpvNative.FormatString, buffer);
            if (result == MpvNative.ErrorPropertyUnavailable) return "";
            MpvNative.Check(result);
            return MpvNative.TakeString(Marshal.ReadIntPtr(buffer));
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static void Command(nint handle, params string[] values)
    {
        nint[] pointers = values.Select(Marshal.StringToCoTaskMemUTF8).ToArray();
        try { MpvNative.Check(MpvNative.mpv_command(handle, pointers.Append(0).ToArray())); }
        finally { foreach (nint value in pointers) Marshal.FreeCoTaskMem(value); }
    }

    private async Task ApplyVolumeAsync(Session? session)
    {
        if (session is null || !ReferenceEquals(Volatile.Read(ref current), session) ||
            session.Handle == 0 || session.Lifetime.IsCancellationRequested)
            return;
        await commands.WaitAsync(session.Lifetime.Token);
        try
        {
            if (!ReferenceEquals(Volatile.Read(ref current), session) ||
                session.Handle == 0 || session.Lifetime.IsCancellationRequested)
                return;
            SetVolume(session);
            SetProperty(session.Handle, "mute", muted ? "yes" : "no");
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (DebugLog.IsEnabled)
                DebugLog.Warn(DebugCategories.FilmPlayback, "mpv", "volume.apply_failed",
                    new { identity = session.Identity }, error: error);
        }
        finally { commands.Release(); }
    }

    private void SetVolume(Session session)
    {
        double value = Volatile.Read(ref volume);
        var buffer = Marshal.AllocHGlobal(sizeof(double));
        try { Marshal.StructureToPtr(value, buffer, false); MpvNative.Check(MpvNative.mpv_set_property(session.Handle, "volume", MpvNative.FormatDouble, buffer)); }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private async Task RunCommandAsync(string expectedOccurrenceId, Action<nint> action, CancellationToken token = default)
    {
        ThrowIfDisposed();
        var active = Volatile.Read(ref current);
        if (active is null || active.Identity != expectedOccurrenceId)
            throw new PlaybackException(PlaybackError.CommandFailed);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(active.Lifetime.Token, token);
        await commands.WaitAsync(linked.Token);
        try
        {
            linked.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(Volatile.Read(ref current), active) || active.Handle == 0)
                throw new PlaybackException(PlaybackError.CommandFailed);
            action(active.Handle);
        }
        finally { commands.Release(); }
    }

    private async Task<T> RunCommandAsync<T>(string expectedOccurrenceId, Func<Session, T> action, CancellationToken token = default)
    {
        ThrowIfDisposed();
        var active = Volatile.Read(ref current);
        if (active is null || active.Identity != expectedOccurrenceId)
            throw new PlaybackException(PlaybackError.CommandFailed);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(active.Lifetime.Token, token);
        await commands.WaitAsync(linked.Token);
        try
        {
            linked.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(Volatile.Read(ref current), active) || active.Handle == 0)
                throw new PlaybackException(PlaybackError.CommandFailed);
            return action(active);
        }
        finally { commands.Release(); }
    }

    public async Task RateAsync(string expectedOccurrenceId, double value)
    {
        if (!double.IsFinite(value) || value is < .25 or > 4) throw new PlaybackException(PlaybackError.InvalidRate);
        await RunCommandAsync(expectedOccurrenceId, handle => SetProperty(handle, "speed", value.ToString(CultureInfo.InvariantCulture)));
        Volatile.Write(ref rate, value);
        StateChanged?.Invoke(this, EventArgs.Empty);
    }

    public async Task AspectAsync(string expectedOccurrenceId, string? value)
    {
        await RunCommandAsync(expectedOccurrenceId, handle => SetProperty(handle, "video-aspect-override", value ?? "no"));
        aspect = value;
        StateChanged?.Invoke(this, EventArgs.Empty);
    }

    public Task SetMutedAsync(string expectedOccurrenceId, bool value) => Task.Run(() =>
    {
        ThrowIfDisposed();
        if (identity != expectedOccurrenceId) throw new PlaybackException(PlaybackError.CommandFailed);
        IsMuted = value;
    });

    public async Task<FilmMediaTracks> ReadTracksAsync(string expectedOccurrenceId, CancellationToken token = default)
    {
        var value = await RunCommandAsync(expectedOccurrenceId, CaptureTracks, token);
        tracks = value;
        StateChanged?.Invoke(this, EventArgs.Empty);
        return value;
    }

    public async Task<IReadOnlyList<FilmMediaChapter>> ReadChaptersAsync(string expectedOccurrenceId, CancellationToken token = default)
    {
        var value = await RunCommandAsync(expectedOccurrenceId, CaptureChapters, token);
        chapters = value;
        StateChanged?.Invoke(this, EventArgs.Empty);
        return value;
    }

    public Task SelectVideoTrackAsync(string expectedOccurrenceId, int index, CancellationToken token = default) =>
        SelectTrackAsync(expectedOccurrenceId, "vid", index, token);
    public Task SelectAudioTrackAsync(string expectedOccurrenceId, int index, CancellationToken token = default) =>
        SelectTrackAsync(expectedOccurrenceId, "aid", index, token);
    public Task SelectSubtitleTrackAsync(string expectedOccurrenceId, int? index, CancellationToken token = default) =>
        SelectTrackAsync(expectedOccurrenceId, "sid", index, token);

    private async Task SelectTrackAsync(string expectedOccurrenceId, string name, int? index, CancellationToken token)
    {
        var updated = await RunCommandAsync(expectedOccurrenceId, active =>
        {
            SetProperty(active.Handle, name, index?.ToString(CultureInfo.InvariantCulture) ?? "no");
            return CaptureTracks(active);
        }, token);
        tracks = updated;
        StateChanged?.Invoke(this, EventArgs.Empty);
    }

    public Task<MpvDiagnostics> ReadDiagnosticsAsync(string expectedOccurrenceId, CancellationToken token = default) =>
        RunCommandAsync(expectedOccurrenceId, ReadDiagnostics, token);

    private MpvDiagnostics ReadDiagnostics(Session active)
    {
        var observed = CaptureOutput(active);
        output = observed;
        var value = new MpvDiagnostics(active.Renderer?.SubmittedFrames ?? 0, (ulong)Math.Max(0, ReadNumber(active.Handle, "frame-drop-count")),
            (ulong)Math.Max(0, ReadNumber(active.Handle, "decoder-frame-drop-count")), ReadNumber(active.Handle, "demuxer-cache-time"),
            ReadNumber(active.Handle, "demuxer-cache-duration"), ReadNumber(active.Handle, "estimated-vf-fps"),
            observed.HardwareDecoding, observed.ToneMapped, active.DisplayHdr, lastError ?? "");
        lastDiagnostics = value;
        StateChanged?.Invoke(this, EventArgs.Empty);
        return value;
    }

    private FilmMediaTracks CaptureTracks(Session session)
    {
        var list = ReadNode(session.Handle, "track-list", root => NodeArray(root).Select(row =>
        {
            FilmTrackKind kind = NodeText(NodeMember(row, "type")) switch
            {
                "video" => FilmTrackKind.Video,
                "audio" => FilmTrackKind.Audio,
                "sub" => FilmTrackKind.Subtitle,
                _ => throw new PlaybackException(PlaybackError.TrackMetadataInvalid)
            };
            return new FilmMediaTrack(checked((int)NodeInteger(NodeMember(row, "id"))), kind,
                NodeText(NodeMember(row, "codec")), NodeText(NodeMember(row, "lang")), NodeText(NodeMember(row, "title")),
                NodeBoolean(NodeMember(row, "selected")));
        }).ToArray());
        var result = new FilmMediaTracks(list.Where(t => t.Kind == FilmTrackKind.Video).ToArray(),
            list.Where(t => t.Kind == FilmTrackKind.Audio).ToArray(), list.Where(t => t.Kind == FilmTrackKind.Subtitle).ToArray(),
            Selected(list, FilmTrackKind.Video), Selected(list, FilmTrackKind.Audio), Selected(list, FilmTrackKind.Subtitle));
        return tracks is { } previous && previous.VideoIndex == result.VideoIndex &&
            previous.AudioIndex == result.AudioIndex && previous.SubtitleIndex == result.SubtitleIndex &&
            previous.Video.SequenceEqual(result.Video) && previous.Audio.SequenceEqual(result.Audio) &&
            previous.Subtitles.SequenceEqual(result.Subtitles) ? previous : result;
    }

    private static int? Selected(IReadOnlyList<FilmMediaTrack> items, FilmTrackKind kind) =>
        items.FirstOrDefault(item => item.Kind == kind && item.Selected)?.Index;

    private IReadOnlyList<FilmMediaChapter> CaptureChapters(Session session)
    {
        var rows = ReadNode(session.Handle, "chapter-list", root => NodeArray(root).Select(row =>
            (Time: NodeNumber(NodeMember(row, "time")), Title: NodeText(NodeMember(row, "title")))).ToArray());
        double endOfMedia = ReadNumber(session.Handle, "duration");
        var result = new List<FilmMediaChapter>();
        for (int index = 0; index < rows.Length; index++)
        {
            double start = rows[index].Time;
            double end = index + 1 < rows.Length ? rows[index + 1].Time : endOfMedia;
            if (!double.IsFinite(start) || start < 0 || !double.IsFinite(end) || end <= start) continue;
            result.Add(new(index, start, end, rows[index].Title));
        }
        return chapters.SequenceEqual(result) ? chapters : result;
    }

    private FilmOutputObservation CaptureOutput(Session session)
    {
        string gamma = ReadString(session.Handle, "video-params/gamma");
        bool hdrSource = gamma is "pq" or "hlg";
        string decoder = ReadString(session.Handle, "hwdec-current");
        bool dolbyVision = ReadNode(session.Handle, "track-list", root => NodeArray(root).Any(row =>
            NodeText(NodeMember(row, "type")) == "video" && NodeBoolean(NodeMember(row, "selected")) &&
            NodeMember(row, "dolby-vision-profile") is { Format: MpvNative.FormatInt64, Value.Int64: > 0 }));
        bool hasAudio = tracks?.Audio.Any(track => track.Selected) == true;
        bool audioAvailable = ReadString(session.Handle, "current-ao").Length > 0;
        return new(session.Renderer?.SubmittedFrames ?? 0,
            hdrSource && session.DisplayHdr, hdrSource && !session.DisplayHdr, dolbyVision,
            decoder.Length > 0 && decoder != "no", hasAudio && !audioAvailable);
    }

    private static T ReadNode<T>(nint handle, string property, Func<MpvNative.Node, T> consume)
    {
        nint address = Marshal.AllocHGlobal(Marshal.SizeOf<MpvNative.Node>());
        try
        {
            MpvNative.Check(MpvNative.mpv_get_property(handle, property, MpvNative.FormatNode, address));
            var node = Marshal.PtrToStructure<MpvNative.Node>(address);
            try { return consume(node); }
            finally { MpvNative.mpv_free_node_contents(ref node); }
        }
        finally { Marshal.FreeHGlobal(address); }
    }

    private static IReadOnlyList<MpvNative.Node> NodeArray(MpvNative.Node node)
    {
        if (node.Format != MpvNative.FormatNodeArray) throw new PlaybackException(PlaybackError.TrackMetadataInvalid);
        var list = Marshal.PtrToStructure<MpvNative.NodeList>(node.Value.List);
        var values = new MpvNative.Node[list.Count];
        int size = Marshal.SizeOf<MpvNative.Node>();
        for (int index = 0; index < list.Count; index++)
            values[index] = Marshal.PtrToStructure<MpvNative.Node>(list.Values + index * size);
        return values;
    }

    private static MpvNative.Node NodeMember(MpvNative.Node node, string key)
    {
        if (node.Format != MpvNative.FormatNodeMap) throw new PlaybackException(PlaybackError.TrackMetadataInvalid);
        var list = Marshal.PtrToStructure<MpvNative.NodeList>(node.Value.List);
        int size = Marshal.SizeOf<MpvNative.Node>();
        for (int index = 0; index < list.Count; index++)
            if (Marshal.PtrToStringUTF8(Marshal.ReadIntPtr(list.Keys, index * IntPtr.Size)) == key)
                return Marshal.PtrToStructure<MpvNative.Node>(list.Values + index * size);
        return default;
    }

    private static string NodeText(MpvNative.Node node) => node.Format switch
    {
        MpvNative.FormatString => Marshal.PtrToStringUTF8(node.Value.String) ?? "",
        MpvNative.FormatNone => "",
        _ => throw new PlaybackException(PlaybackError.TrackMetadataInvalid)
    };
    private static long NodeInteger(MpvNative.Node node) => node.Format == MpvNative.FormatInt64
        ? node.Value.Int64 : throw new PlaybackException(PlaybackError.TrackMetadataInvalid);
    private static bool NodeBoolean(MpvNative.Node node) => node.Format switch
    {
        MpvNative.FormatFlag => node.Value.Flag != 0,
        MpvNative.FormatNone => false,
        _ => throw new PlaybackException(PlaybackError.TrackMetadataInvalid)
    };
    private static double NodeNumber(MpvNative.Node node) => node.Format switch
    {
        MpvNative.FormatDouble => node.Value.Double,
        MpvNative.FormatInt64 => node.Value.Int64,
        _ => throw new PlaybackException(PlaybackError.TrackMetadataInvalid)
    };

    private async Task RetireAsync(Session session)
    {
        session.Lifetime.Cancel();
        await CloseAttemptAsync(session);
        session.Wakeup.Dispose();
        session.Lifetime.Dispose();
        lock (sessionsGate) sessions.Remove(session);
    }

    private async Task CloseAttemptAsync(Session session)
    {
        session.AttemptLifetime?.Cancel();
        if (session.Handle != 0) MpvNative.mpv_wakeup(session.Handle);
        session.Wakeup.Set();
        if (session.EventTask is not null)
        {
            await session.EventTask;
            session.EventTask = null;
        }
        session.AttemptLifetime?.Dispose();
        session.AttemptLifetime = null;
        if (session.Renderer is not null) { session.Renderer.Dispose(); session.Renderer = null; }
        if (session.Handle != 0)
        {
            MpvNative.mpv_set_wakeup_callback(session.Handle, null, 0);
            var handle = session.Handle;
            session.Handle = 0;
            await Task.Run(() => MpvNative.mpv_terminate_destroy(handle));
        }
        session.EventLoopStarted = false;
    }

    private void Report(Exception error, bool duringUserSeek)
    {
        string code = Safe(error).Code;
        lastError = code;
        if (duringUserSeek)
            Volatile.Write(ref position, Volatile.Read(ref lastConfirmedPosition));
        if (Volatile.Read(ref current)?.Renderer is { } renderer && output is { } previous)
            output = previous with { SubmittedPictures = renderer.SubmittedFrames };
        UpdateDebugSnapshot();
        if (DebugLog.IsEnabled)
            DebugLog.Error(DebugCategories.FilmPlayback, "mpv", "playback.error",
                new { identity, code, duringUserSeek }, error: error);
        StateChanged?.Invoke(this, EventArgs.Empty);
        Failed?.Invoke(this, new FilmPlaybackFailedEventArgs(code, duringUserSeek));
    }

    private void ClearOutput()
    {
        output = null;
        tracks = null;
        chapters = [];
        lastDiagnostics = null;
        identity = null;
        hasOutput = false;
        buffering = false;
        paused = false;
        canSeek = false;
        Volatile.Write(ref position, 0);
        Volatile.Write(ref lastConfirmedPosition, 0);
        Volatile.Write(ref duration, 0);
        Volatile.Write(ref bufferedUntil, 0);
        Volatile.Write(ref videoWidth, 0);
        Volatile.Write(ref videoHeight, 0);
        UpdateDebugSnapshot();
        StateChanged?.Invoke(this, EventArgs.Empty);
    }

    private void UpdateDebugSnapshot()
    {
        if (!DebugLog.IsEnabled) return;
        object value;
        lock (sessionsGate)
        {
            value = new
            {
                activeSessions = sessions.Count,
                hasOutput,
                buffering,
                paused,
                canSeek,
                identity,
                positionSeconds = Math.Round(Volatile.Read(ref position), 3),
                durationSeconds = Math.Round(Volatile.Read(ref duration), 3),
                bufferedUntilSeconds = Math.Round(Volatile.Read(ref bufferedUntil), 3),
                videoWidth = Volatile.Read(ref videoWidth),
                videoHeight = Volatile.Read(ref videoHeight),
                volume = Volatile.Read(ref volume),
                muted,
                hardwareDecoding = output?.HardwareDecoding ?? false,
                nativeHdr = output?.NativeHdr ?? false,
                toneMapped = output?.ToneMapped ?? false,
                droppedFrames = lastDiagnostics?.DroppedFrames ?? 0UL,
                lastErrorCode = lastError,
                disposed
            };
        }
        lock (debugGate) debugSnapshot = value;
    }

    public ValueTask DisposeAsync() => new(disposal ??= Task.Run(DisposeCoreAsync));

    private async Task DisposeCoreAsync()
    {
        disposed = true;
        pending?.Lifetime.Cancel();
        current?.Lifetime.Cancel();
        await operations.WaitAsync();
        try
        {
            Session[] owned;
            lock (sessionsGate) owned = sessions.ToArray();
            pending = current = null;
            await Task.WhenAll(owned.Select(RetireAsync));
            ClearOutput();
            Volatile.Write(ref target, null);
            leaseRegistration?.Dispose();
        }
        finally { operations.Release(); }
    }

    private void ThrowIfDisposed() { if (disposed) throw new PlaybackException(PlaybackError.Disposed); }

    private static PlaybackException Safe(Exception error) =>
        error as PlaybackException ?? new PlaybackException(PlaybackError.CommandFailed, error);
}
