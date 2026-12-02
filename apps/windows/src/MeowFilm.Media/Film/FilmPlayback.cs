using System.ComponentModel;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using MeowFilm.Core.Debug;
using MeowFilm.Threading;
using Microsoft.UI.Dispatching;
using Windows.Graphics.Display;

namespace MeowFilm.Media;

/// <summary>App-owned libmpv playback and D3D11 renderer for one resolved runtime occurrence.</summary>
public sealed partial class FilmPlayback : INotifyPropertyChanged, IAsyncDisposable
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

    private readonly OwnerDispatcher dispatcher;
    private readonly Func<CancellationToken, Task<IDisposable>>? acquireOutput;
    private readonly FilmVideoSurface surface;
    private readonly DispatcherQueueTimer timer;
    private readonly SemaphoreSlim operations = new(1, 1);
    private readonly SemaphoreSlim commands = new(1, 1);
    private readonly HashSet<Session> sessions = [];
    private readonly object sessionsGate = new();
    private readonly object debugGate = new();
    private bool disposed;
    private Session? current, pending;
    private TaskCompletionSource firstFrame = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private NativePlaybackScope? scope;
    private long generation;
    private bool hasOutput, buffering, paused, canSeek, muted;
    private int volume = 100, videoWidth, videoHeight;
    private double position, duration, bufferedUntil, rate = 1;
    private string? aspect, lastError;
    private FilmMediaTracks? tracks;
    private IReadOnlyList<FilmMediaChapter> chapters = [];
    private MpvDiagnostics? lastDiagnostics;
    private FilmOutputObservation? output;
    private object debugSnapshot = new { activeSessions = 0, hasOutput = false };
    private Task? disposal;
    private IDisposable? leaseRegistration;

    public FilmPlayback(OwnerDispatcher? dispatcher = null,
        Func<CancellationToken, Task<IDisposable>>? acquireOutput = null)
    {
        this.dispatcher = dispatcher ?? OwnerDispatcher.Current;
        this.acquireOutput = acquireOutput;
        this.dispatcher.VerifyAccess();
        surface = new FilmVideoSurface();
        surface.TargetChanged += SurfaceChanged;
        timer = this.dispatcher.CreateTimer(TimeSpan.FromMilliseconds(100), () => _ = RefreshCurrentAsync());
        timer.Stop();
        if (DebugLog.IsEnabled)
        {
            UpdateDebugSnapshot();
            leaseRegistration = DebugLeaseRegistry.Register("film.mpv", () =>
            {
                lock (debugGate) return debugSnapshot;
            });
        }
    }

    public FilmVideoSurface VideoView => surface;
    public Task WaitForFirstFrameAsync(CancellationToken token = default) => firstFrame.Task.WaitAsync(token);
    public Task WaitForOutputAsync(NativePlaybackScope expected, CancellationToken token = default) => Dispatch(async () =>
    {
        if (scope != expected) throw new PlaybackException(PlaybackError.Superseded);
        await firstFrame.Task.WaitAsync(token);
        token.ThrowIfCancellationRequested();
        if (scope != expected || !HasOutput) throw new PlaybackException(PlaybackError.Superseded);
    });
    public NativePlaybackScope? Scope => scope;
    public string? Identity => scope?.Identity;
    public bool HasOutput => hasOutput;
    public bool IsBuffering => buffering;
    public bool IsPaused => paused;
    public bool CanSeek => canSeek;
    public double PositionSeconds => position;
    public double DurationSeconds => duration;
    public double BufferedUntilSeconds => bufferedUntil;
    public double Rate => rate;
    public string? Aspect => aspect;
    public int VideoWidth => videoWidth;
    public int VideoHeight => videoHeight;
    public string? LastErrorCode => lastError;
    public FilmOutputObservation? Output => output;
    public FilmMediaTracks? Tracks => tracks;
    public IReadOnlyList<FilmMediaChapter> Chapters => chapters;
    public MpvDiagnostics? LastDiagnostics => lastDiagnostics;

    public int Volume
    {
        get => volume;
        set
        {
            dispatcher.VerifyAccess(); ThrowIfDisposed();
            int next = Math.Clamp(value, 0, 100);
            if (Set(ref volume, next)) _ = SetVolumeAsync(current);
        }
    }
    public bool IsMuted
    {
        get => muted;
        set
        {
            dispatcher.VerifyAccess(); ThrowIfDisposed();
            if (Set(ref muted, value)) _ = SetVolumeAsync(current);
        }
    }
    public event PropertyChangedEventHandler? PropertyChanged;
    public event EventHandler? Failed;
    public event EventHandler? Ended;

    public Task PauseAsync() => Scope is { } expected
        ? SetPausedAsync(expected, true)
        : Task.CompletedTask;

    public Task SetPausedAsync(bool value) => Scope is { } expected
        ? SetPausedAsync(expected, value)
        : Task.CompletedTask;

    public Task TogglePausedAsync() => Scope is { } expected
        ? SetPausedAsync(expected, !IsPaused)
        : Task.CompletedTask;

    public Task SeekAsync(double seconds) => Scope is { } expected
        ? SeekAsync(expected, seconds)
        : Task.FromException(new PlaybackException(PlaybackError.Superseded));

    public Task StopAsync() => Dispatch(() => StopCoreAsync(null));

    public Task StopAsync(NativePlaybackScope expected) => Dispatch(() => StopCoreAsync(expected));

    private async Task StopCoreAsync(NativePlaybackScope? expected)
    {
        if (expected is not null && scope != expected) return;
        pending?.Lifetime.Cancel();
        if (pending is { Handle: not 0 } pendingSession) MpvNative.mpv_wakeup(pendingSession.Handle);
        current?.Lifetime.Cancel();
        if (current is { Handle: not 0 } currentSession) MpvNative.mpv_wakeup(currentSession.Handle);
        await operations.WaitAsync();
        try
        {
            var active = current;
            current = null;
            if (active is not null) await RetireAsync(active);
            ClearOutput();
            UpdateDebugSnapshot();
        }
        finally { operations.Release(); }
    }

    public Task<MpvDiagnostics?> ReadCurrentDiagnosticsAsync(CancellationToken token = default) => Dispatch(() =>
    {
        token.ThrowIfCancellationRequested();
        if (current is not { } active || scope is not { } expected) return null;
        return ReadDiagnostics(expected);
    });

    public async Task SetPausedAsync(NativePlaybackScope expected, bool value)
    {
        await Command(expected, handle => SetProperty(handle, "pause", value ? "yes" : "no"));
        await RefreshCurrentAsync();
    }

    public Task SeekAsync(NativePlaybackScope expected, double seconds) => Dispatch(async () =>
    {
        if (!double.IsFinite(seconds) || seconds < 0) throw new PlaybackException(PlaybackError.InvalidSeek);
        ThrowIfDisposed();
        if (current is not { } active || scope != expected) throw new PlaybackException(PlaybackError.Superseded);
        await commands.WaitAsync(active.Lifetime.Token);
        var seek = new SeekCompletion();
        try
        {
            active.Lifetime.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(current, active) || scope != expected || active.Handle == 0)
                throw new PlaybackException(PlaybackError.Superseded);
            lock (active.SeekGate) active.Seek = seek;
            SetProperty(active.Handle, "time-pos", seconds.ToString(CultureInfo.InvariantCulture));
            await seek.Completed.Task.WaitAsync(active.Lifetime.Token);
            active.Lifetime.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(current, active) || scope != expected)
                throw new PlaybackException(PlaybackError.Superseded);
            await RefreshCurrentAsync();
        }
        finally
        {
            lock (active.SeekGate)
                if (ReferenceEquals(active.Seek, seek)) active.Seek = null;
            commands.Release();
        }
    });

    public Task PlayAsync(string occurrenceId, IReadOnlyList<FilmPlaybackCandidate> candidates,
        double startPosition, bool startPaused, CancellationToken token = default) =>
        Dispatch(() => PlayCoreAsync(occurrenceId, candidates, startPosition, startPaused, token));

    private async Task PlayCoreAsync(string occurrenceId, IReadOnlyList<FilmPlaybackCandidate> candidates,
        double startPosition, bool startPaused, CancellationToken token)
    {
        if (string.IsNullOrWhiteSpace(occurrenceId) || candidates.Count == 0 ||
            !double.IsFinite(startPosition) || startPosition < 0)
            throw new PlaybackException(PlaybackError.InvalidRequest);
        token.ThrowIfCancellationRequested();
        ThrowIfDisposed();
        pending?.Lifetime.Cancel();
        if (pending is { Handle: not 0 } pendingSession) MpvNative.mpv_wakeup(pendingSession.Handle);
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
            Set(ref lastError, null, nameof(LastErrorCode));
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
                    {
                        await CloseAttemptAsync(session);
                    }
                    session.FirstFrame = new(TaskCreationOptions.RunContinuationsAsynchronously);
                    session.Handle = MpvNative.mpv_create();
                    if (session.Handle == 0) throw new PlaybackException(PlaybackError.NativeUnavailable);
                    var hdrEnabled = session.DisplayHdr = ReadHdrEnabled();
                    Configure(session.Handle, candidate, startPosition, hdrEnabled, rate, aspect);
                    MpvNative.Check(MpvNative.mpv_initialize(session.Handle));
                    await surface.WaitForTargetAsync(session.Lifetime.Token);
                    session.Renderer = new MpvD3D11Renderer(session.Handle, surface, hdrEnabled ? "hdr" : "sdr");
                    Observe(session.Handle, "time-pos"); Observe(session.Handle, "duration");
                    Observe(session.Handle, "pause"); Observe(session.Handle, "paused-for-cache");
                    Observe(session.Handle, "seekable"); Observe(session.Handle, "demuxer-cache-time");
                    Observe(session.Handle, "video-params/w"); Observe(session.Handle, "video-params/h");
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
                        if (!ReferenceEquals(pending, session)) throw new PlaybackException(PlaybackError.Superseded);
                        SetVolume(session);
                        SetProperty(session.Handle, "mute", IsMuted ? "yes" : "no");
                        SetProperty(session.Handle, "pause", startPaused ? "yes" : "no");
                        await Dispatch(() =>
                        {
                            if (!ReferenceEquals(pending, session) || session.Lifetime.IsCancellationRequested)
                                throw new PlaybackException(PlaybackError.Superseded);
                            current = session;
                            pending = null;
                            var nextScope = new NativePlaybackScope("film", occurrenceId, Interlocked.Increment(ref generation));
                            Set(ref scope, nextScope, nameof(Scope));
                            Changed(nameof(Identity));
                            Set(ref lastError, null, nameof(LastErrorCode));
                            Set(ref videoWidth, session.Width, nameof(VideoWidth));
                            Set(ref videoHeight, session.Height, nameof(VideoHeight));
                            Set(ref hasOutput, true, nameof(HasOutput));
                            firstFrame.TrySetResult();
                            timer.Start();
                            UpdateDebugSnapshot();
                            return Task.CompletedTask;
                        });
                        await RefreshCurrentAsync();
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

            Set(ref lastError, candidateErrorCode, nameof(LastErrorCode));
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

    private static void Configure(nint handle, FilmPlaybackCandidate candidate, double position, bool displayHdr,
        double rate, string? aspect)
    {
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
        var headers = string.Join(",", candidate.Headers
            .Where(pair => !pair.Key.Equals("user-agent", StringComparison.OrdinalIgnoreCase) &&
                !pair.Key.Equals("referer", StringComparison.OrdinalIgnoreCase))
            .Select(pair => $"'{pair.Key}: {EscapeListValue(pair.Value)}'"));
        SetOption(handle, "http-header-fields", headers);
        if (candidate.Headers.TryGetValue("user-agent", out var userAgent)) SetOption(handle, "user-agent", userAgent);
        if (candidate.Headers.TryGetValue("referer", out var referer)) SetOption(handle, "referrer", referer);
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
        session.EventTask = Task.Run(() => EventLoop(session, handle, token));
    }

    private void EventLoop(Session session, nint handle, CancellationToken token)
    {
        try
        {
            while (!token.IsCancellationRequested)
            {
                var pointer = MpvNative.mpv_wait_event(handle, 0.15);
                if (token.IsCancellationRequested) return;
                if (pointer == 0) continue;
                var value = Marshal.PtrToStructure<MpvNative.Event>(pointer);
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
                if (value.EventId == MpvNative.EventLogMessage && value.Data != 0)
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
                        if (ReferenceEquals(current, session) && !session.EventDisposed)
                        {
                            session.EventDisposed = true;
                            _ = Dispatch(() => { if (ReferenceEquals(current, session) && !disposed) Ended?.Invoke(this, EventArgs.Empty); return Task.CompletedTask; });
                        }
                        return;
                    }
                    if (ending.Reason == MpvNative.EndReasonError)
                    {
                        session.Error = MpvNative.MapError(ending.Error);
                        session.FirstFrame.TrySetException(new PlaybackException(session.Error));
                        _ = Dispatch(() => { if (ReferenceEquals(current, session) && !token.IsCancellationRequested) Report(new PlaybackException(session.Error)); return Task.CompletedTask; });
                        return;
                    }
                }
                if (session.Renderer?.FirstPresent.IsCompletedSuccessfully == true)
                {
                    session.HasPresentedFrame = true;
                    if (session.VideoConfigured)
                    {
                        session.FirstFrame.TrySetResult();
                    }
                }
                if (session.Renderer?.RenderFailure is { } failure)
                {
                    session.Error = Safe(failure).Code;
                    session.FirstFrame.TrySetException(failure);
                    _ = Dispatch(() => { if (ReferenceEquals(current, session) && !token.IsCancellationRequested) Report(failure); return Task.CompletedTask; });
                    return;
                }
                if (value.EventId == MpvNative.EventPropertyChange && value.Data != 0)
                {
                    var property = Marshal.PtrToStructure<MpvNative.EventProperty>(value.Data);
                    if (property.Name != 0 && Marshal.PtrToStringUTF8(property.Name) is { } name &&
                        name is "time-pos" or "duration" or "pause" or "paused-for-cache" or "seekable" or "demuxer-cache-time")
                        _ = Dispatch(() => ReferenceEquals(current, session) && !token.IsCancellationRequested
                            ? RefreshCurrentAsync() : Task.CompletedTask);
                }
            }
        }
        catch (Exception error)
        {
            session.Error = Safe(error).Code;
            session.FirstFrame.TrySetException(Safe(error));
            if (!token.IsCancellationRequested)
                _ = Dispatch(() => { if (ReferenceEquals(current, session)) Report(error); return Task.CompletedTask; });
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

    private static void Observe(nint handle, string property) =>
        MpvNative.Check(MpvNative.mpv_observe_property(handle, 0, property, MpvNative.FormatNone));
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
    private static bool ReadHdrEnabled()
    { try { return DisplayInformation.GetForCurrentView().GetAdvancedColorInfo().CurrentAdvancedColorKind == AdvancedColorKind.HighDynamicRange; } catch { return false; } }
    private Task SetVolumeAsync(Session? session) => Dispatch(() =>
    {
        if (session is null || !ReferenceEquals(current, session) || session.Handle == 0 || session.Lifetime.IsCancellationRequested)
            return Task.CompletedTask;
        SetVolume(session);
        SetProperty(session.Handle, "mute", IsMuted ? "yes" : "no");
        return Task.CompletedTask;
    });
    private void SetVolume(Session session)
    {
        double value = Volume;
        var buffer = Marshal.AllocHGlobal(sizeof(double));
        try { Marshal.StructureToPtr(value, buffer, false); MpvNative.Check(MpvNative.mpv_set_property(session.Handle, "volume", MpvNative.FormatDouble, buffer)); }
        finally { Marshal.FreeHGlobal(buffer); }
    }
    private Task Command(NativePlaybackScope expected, Action<nint> action) => Dispatch(async () =>
    {
        ThrowIfDisposed();
        if (current is not { } active || scope != expected) throw new PlaybackException(PlaybackError.Superseded);
        await commands.WaitAsync(active.Lifetime.Token);
        try
        {
            active.Lifetime.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(current, active) || scope != expected || active.Handle == 0)
                throw new PlaybackException(PlaybackError.Superseded);
            action(active.Handle);
        }
        finally { commands.Release(); }
    });
    public async Task RateAsync(NativePlaybackScope expected, double value)
    { if (!double.IsFinite(value) || value is < .25 or > 4) throw new PlaybackException(PlaybackError.InvalidRate); await Command(expected, handle => SetProperty(handle, "speed", value.ToString(CultureInfo.InvariantCulture))); await Dispatch(() => { if (scope != expected) throw new PlaybackException(PlaybackError.Superseded); Set(ref rate, value, nameof(Rate)); return Task.CompletedTask; }); }
    public async Task AspectAsync(NativePlaybackScope expected, string? value)
    {
        await Command(expected, handle => SetProperty(handle, "video-aspect-override", value ?? "no"));
        await Dispatch(() =>
        {
            if (scope != expected) throw new PlaybackException(PlaybackError.Superseded);
            Set(ref aspect, value, nameof(Aspect));
            return Task.CompletedTask;
        });
    }
    public Task SetMutedAsync(NativePlaybackScope expected, bool value) => Dispatch(() => { if (scope != expected) throw new PlaybackException(PlaybackError.Superseded); IsMuted = value; return Task.CompletedTask; });

    public Task<FilmMediaTracks> ReadTracksAsync(NativePlaybackScope expected, CancellationToken token = default) => Dispatch(() =>
    { token.ThrowIfCancellationRequested(); if (scope != expected || current is not { } active) throw new PlaybackException(PlaybackError.Superseded); var value = CaptureTracks(active); Set(ref tracks, value, nameof(Tracks)); return value; });
    public Task<IReadOnlyList<FilmMediaChapter>> ReadChaptersAsync(NativePlaybackScope expected, CancellationToken token = default) => Dispatch(() =>
    { token.ThrowIfCancellationRequested(); if (scope != expected || current is not { } active) throw new PlaybackException(PlaybackError.Superseded); var value = CaptureChapters(active); Set(ref chapters, value, nameof(Chapters)); return value; });
    public Task SelectVideoTrackAsync(NativePlaybackScope expected, int index, CancellationToken token = default) => SelectTrackAsync(expected, "vid", index, token);
    public Task SelectAudioTrackAsync(NativePlaybackScope expected, int index, CancellationToken token = default) => SelectTrackAsync(expected, "aid", index, token);
    public Task SelectSubtitleTrackAsync(NativePlaybackScope expected, int? index, CancellationToken token = default) => SelectTrackAsync(expected, "sid", index, token);
    private Task SelectTrackAsync(NativePlaybackScope expected, string name, int? index, CancellationToken token) => Command(expected, handle => { token.ThrowIfCancellationRequested(); SetProperty(handle, name, index?.ToString(CultureInfo.InvariantCulture) ?? "no"); if (current is { } active) Set(ref tracks, CaptureTracks(active), nameof(Tracks)); });

    public Task<MpvDiagnostics> ReadDiagnosticsAsync(NativePlaybackScope expected, CancellationToken token = default) => Dispatch(() =>
    {
        token.ThrowIfCancellationRequested(); if (scope != expected || current is not { } active) throw new PlaybackException(PlaybackError.Superseded);
        return ReadDiagnostics(expected);
    });

    private MpvDiagnostics ReadDiagnostics(NativePlaybackScope expected)
    {
        if (scope != expected || current is not { } active) throw new PlaybackException(PlaybackError.Superseded);
        var observed = CaptureOutput(active);
        Set(ref output, observed, nameof(Output));
        var value = new MpvDiagnostics(active.Renderer?.SubmittedFrames ?? 0, (ulong)Math.Max(0, ReadNumber(active.Handle, "frame-drop-count")),
            (ulong)Math.Max(0, ReadNumber(active.Handle, "decoder-frame-drop-count")), ReadNumber(active.Handle, "demuxer-cache-time"),
            ReadNumber(active.Handle, "demuxer-cache-duration"), ReadNumber(active.Handle, "estimated-vf-fps"),
            observed.HardwareDecoding, observed.ToneMapped, active.DisplayHdr, lastError ?? "");
        Set(ref lastDiagnostics, value, nameof(LastDiagnostics)); return value;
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
        var result = new FilmMediaTracks(scope ?? throw new PlaybackException(PlaybackError.Superseded), list.Where(t => t.Kind == FilmTrackKind.Video).ToArray(),
            list.Where(t => t.Kind == FilmTrackKind.Audio).ToArray(), list.Where(t => t.Kind == FilmTrackKind.Subtitle).ToArray(),
            Selected(list, FilmTrackKind.Video), Selected(list, FilmTrackKind.Audio), Selected(list, FilmTrackKind.Subtitle));
        return tracks is { } previous && previous.Scope == result.Scope && previous.VideoIndex == result.VideoIndex &&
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
        return new(scope ?? throw new PlaybackException(PlaybackError.Superseded), session.Renderer?.SubmittedFrames ?? 0,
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
        session.Lifetime.Dispose();
        lock (sessionsGate) sessions.Remove(session);
    }

    private async Task CloseAttemptAsync(Session session)
    {
        session.AttemptLifetime?.Cancel();
        if (session.Handle != 0) MpvNative.mpv_wakeup(session.Handle);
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

    private Task RefreshCurrentAsync() => Dispatch(() =>
    {
        var active = current;
        if (active is null || active.Handle == 0 || disposed || active.Lifetime.IsCancellationRequested) return Task.CompletedTask;
        try
        {
            double pos = ReadNumber(active.Handle, "time-pos"), length = ReadNumber(active.Handle, "duration");
            double cacheEnd = ReadNumber(active.Handle, "demuxer-cache-time");
            int width = (int)Math.Max(0, ReadNumber(active.Handle, "video-params/w")), height = (int)Math.Max(0, ReadNumber(active.Handle, "video-params/h"));
            bool seekable = ReadFlag(active.Handle, "seekable") != 0, isPaused = ReadFlag(active.Handle, "pause") != 0;
            bool waitingForCache = ReadFlag(active.Handle, "paused-for-cache") != 0;
            var tracksNow = CaptureTracks(active); var chaptersNow = CaptureChapters(active);
            Set(ref position, Math.Max(0, pos), nameof(PositionSeconds)); Set(ref duration, Math.Max(0, length), nameof(DurationSeconds));
            Set(ref bufferedUntil, Math.Max(pos, cacheEnd), nameof(BufferedUntilSeconds)); Set(ref paused, isPaused, nameof(IsPaused));
            Set(ref buffering, waitingForCache, nameof(IsBuffering)); Set(ref canSeek, seekable, nameof(CanSeek));
            Set(ref videoWidth, width, nameof(VideoWidth)); Set(ref videoHeight, height, nameof(VideoHeight));
            Set(ref tracks, tracksNow, nameof(Tracks)); Set(ref chapters, chaptersNow, nameof(Chapters));
            Set(ref output, CaptureOutput(active), nameof(Output));
            UpdateDebugSnapshot();
        }
        catch (Exception error)
        {
            timer.Stop();
            Report(error);
        }
        return Task.CompletedTask;
    });

    private void Report(Exception error)
    {
        Set(ref lastError, Safe(error).Code, nameof(LastErrorCode));
        if (current?.Renderer is { } renderer && output is { } previous)
            Set(ref output, previous with { SubmittedPictures = renderer.SubmittedFrames }, nameof(Output));
        UpdateDebugSnapshot();
        if (DebugLog.IsEnabled)
            DebugLog.Error(DebugCategories.FilmPlayback, "mpv", "playback.error",
                new { identity = scope?.Identity, code = lastError }, error: error);
        Failed?.Invoke(this, EventArgs.Empty);
    }

    private void ClearOutput()
    {
        timer.Stop();
        Set(ref output, null, nameof(Output));
        Set(ref tracks, null, nameof(Tracks));
        Set(ref chapters, [], nameof(Chapters));
        Set(ref lastDiagnostics, null, nameof(LastDiagnostics));
        Set(ref scope, null, nameof(Scope)); Changed(nameof(Identity));
        Set(ref hasOutput, false, nameof(HasOutput));
        Set(ref buffering, false, nameof(IsBuffering));
        Set(ref paused, false, nameof(IsPaused));
        Set(ref canSeek, false, nameof(CanSeek));
        Set(ref position, 0, nameof(PositionSeconds));
        Set(ref duration, 0, nameof(DurationSeconds));
        Set(ref bufferedUntil, 0, nameof(BufferedUntilSeconds));
        Set(ref videoWidth, 0, nameof(VideoWidth));
        Set(ref videoHeight, 0, nameof(VideoHeight));
        UpdateDebugSnapshot();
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
                identity = scope?.Identity,
                positionSeconds = Math.Round(position, 3),
                durationSeconds = Math.Round(duration, 3),
                bufferedUntilSeconds = Math.Round(bufferedUntil, 3),
                videoWidth,
                videoHeight,
                volume,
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

    public ValueTask DisposeAsync() => new(Dispatch(() => disposal ??= DisposeCoreAsync()));

    private async Task DisposeCoreAsync()
    {
        disposed = true;
        pending?.Lifetime.Cancel();
        current?.Lifetime.Cancel();
        timer.Stop();
        await operations.WaitAsync();
        try
        {
            surface.TargetChanged -= SurfaceChanged;
            var owned = sessions.ToArray();
            pending = current = null;
            await Task.WhenAll(owned.Select(RetireAsync));
            ClearOutput();
            surface.Dispose();
            leaseRegistration?.Dispose();
        }
        finally { operations.Release(); }
    }

    private void SurfaceChanged(object? sender, EventArgs args) { if (current?.Renderer is { } renderer) renderer.Resize(surface); }
    private void ThrowIfDisposed() { if (disposed) throw new PlaybackException(PlaybackError.Disposed); }
    private static PlaybackException Safe(Exception error) => error as PlaybackException ?? new PlaybackException(error is OperationCanceledException ? PlaybackError.Superseded : PlaybackError.CommandFailed);
    private bool Set<T>(ref T field, T value, [CallerMemberName] string? name = null) { if (EqualityComparer<T>.Default.Equals(field, value)) return false; field = value; Changed(name); return true; }
    private void Changed(string? name) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
    private Task Dispatch(Func<Task> action) => dispatcher.HasThreadAccess ? action() : dispatcher.EnqueueAsync(action);
    private Task<T> Dispatch<T>(Func<T> action) => dispatcher.HasThreadAccess ? Task.FromResult(action()) : dispatcher.EnqueueAsync(action);
    private Task<T> Dispatch<T>(Func<Task<T>> action) => dispatcher.HasThreadAccess ? action() : dispatcher.EnqueueAsync(action);
}
