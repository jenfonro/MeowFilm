using System.Diagnostics;
using System.Globalization;
using System.Text.RegularExpressions;
using System.Runtime.InteropServices;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;

namespace MeowFilm.Media;

/// <summary>App-owned off-UI libmpv playback and D3D11 renderer for one resolved runtime occurrence.</summary>
public sealed partial class FilmPlayback : IAsyncDisposable
{
    private const double AlignToleranceSeconds = 0.25;
    private const double AlignRepeatedLandingEpsilonSeconds = 0.05;
    private const int MaxAlignAttempts = 3;
    private static readonly TimeSpan AlignTimeout = TimeSpan.FromSeconds(15);
    private static readonly TimeSpan AlignFramePresentWait = TimeSpan.FromMilliseconds(500);

    private sealed class SeekCompletion(double targetPosition)
    {
        internal readonly double TargetPosition = targetPosition;
        internal readonly TaskCompletionSource Completed = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal bool Started;
    }

    private sealed class Session
    {
        internal required string Identity;
        internal required CancellationTokenSource Lifetime;
        internal CancellationToken Token;
        internal bool Closed;
        internal IFilmVideoTarget? Target;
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
        internal bool DisplayHdr, EofReached, DolbyVision;
        internal bool EventLoopStarted, EventDisposed, Loaded, VideoConfigured, HasPresentedFrame;
        internal int Width, Height;
        internal long FileSize;
        internal bool IsLocalComplete;
        internal double RetainedPosition, RetainedDuration;
    }

    private readonly Func<CancellationToken, Task<IDisposable>>? acquireOutput;
    private readonly SemaphoreSlim operations = new(1, 1);
    private readonly SemaphoreSlim commands = new(1, 1);
    private readonly HashSet<Session> sessions = [];
    private readonly HashSet<Task> retiring = [];
    private readonly object sessionsGate = new();
    private IFilmVideoTarget? target, previousTarget, nextTarget;
    private volatile bool disposed;
    private volatile bool shortVideo;
    private readonly object ringGate = new();
    private volatile bool desiredPaused;
    private Session? current, pending;
    private volatile string? identity;
    private volatile bool hasOutput, buffering, paused, canSeek, muted;
    private int volume = 100, videoWidth, videoHeight;
    private double videoFps;
    public long? FileSizeBytes => Interlocked.Read(ref fileSizeBytes) is > 0 and var bytes ? (long?)bytes : null;
    private double position, lastConfirmedPosition, duration, bufferedUntil, rate = 1;
    private long fileSizeBytes;
    private long lastProgressPublishTicks;
    private nint lastKnownHdrWindow;
    private bool lastKnownHdr;
    private volatile bool diskCacheEnabled = true;
    private int memoryBufferMb = 512;
    private volatile string? aspect, lastError;
    private volatile FilmMediaTracks? tracks;
    private volatile IReadOnlyList<FilmMediaChapter> chapters = [];
    private volatile MpvDiagnostics? lastDiagnostics;
    private volatile FilmOutputObservation? output;
    private volatile string engineVersion = "";
    private volatile Uri? currentAddress, currentDisplayAddress;
    private Task? disposal;
    private IDisposable? leaseRegistration;

    public FilmPlayback(Func<CancellationToken, Task<IDisposable>>? acquireOutput = null)
    {
        this.acquireOutput = acquireOutput;
        if (DebugLog.IsEnabled)
            leaseRegistration = DebugLeaseRegistry.Register("film.mpv", BuildDebugSnapshot);
    }

    public void AttachTarget(IFilmVideoTarget? videoTarget) => AttachTargets(videoTarget, null, null);

    public void AttachTargets(IFilmVideoTarget? currentTarget, IFilmVideoTarget? previousVideoTarget = null, IFilmVideoTarget? nextVideoTarget = null)
    {
        Volatile.Write(ref target, currentTarget);
        Volatile.Write(ref previousTarget, previousVideoTarget);
        Volatile.Write(ref nextTarget, nextVideoTarget);
    }

    private IFilmVideoTarget? TargetForDirection(int direction) => direction > 0
        ? Volatile.Read(ref nextTarget)
        : direction < 0 ? Volatile.Read(ref previousTarget) : Volatile.Read(ref target);

    public (double? AvgFrameIntervalMs, double? MaxFrameIntervalMs, ulong StutterFrameCount) ReadFramePacingStats() =>
        Volatile.Read(ref current)?.Renderer?.ReadFramePacingStats() ?? (null, null, 0UL);

    public void MuteOutputForShortVideoSlide(string? expectedOccurrenceId)
    {
        if (disposed || expectedOccurrenceId is null) return;
        var active = Volatile.Read(ref current);
        if (active is null || active.Identity != expectedOccurrenceId || active.Handle == 0) return;
        _ = Task.Run(async () =>
        {
            try
            {
                await commands.WaitAsync(active.Token).ConfigureAwait(false);
                try
                {
                    if (ReferenceEquals(Volatile.Read(ref current), active) && active.Handle != 0 && !active.Token.IsCancellationRequested)
                        SetProperty(active.Handle, "mute", "yes");
                }
                finally { commands.Release(); }
            }
            catch { }
        });
    }

    public void UpdateBufferPolicy(bool diskCacheEnabled, int memoryBufferMb)
    {
        this.diskCacheEnabled = diskCacheEnabled;
        this.memoryBufferMb = Math.Clamp(memoryBufferMb, 32, 4096);
        var active = Volatile.Read(ref current);
        if (active is null || active.Handle == 0 || disposed) return;
        _ = Task.Run(async () =>
        {
            await commands.WaitAsync();
            try { if (ReferenceEquals(active, Volatile.Read(ref current)) && active.Handle != 0) ApplyBufferOptions(active.Handle, false); }
            finally { commands.Release(); }
        });
    }

    private void ApplyBufferOptions(nint handle, bool isPrebuffer)
    {
        SetProperty(handle, "cache", "yes");
        if (isPrebuffer)
        {
            SetProperty(handle, "cache-secs", diskCacheEnabled ? "4" : "10");
            SetProperty(handle, "demuxer-max-bytes", diskCacheEnabled ? "8388608" : "16777216");
            SetProperty(handle, "demuxer-max-back-bytes", diskCacheEnabled ? "2097152" : "4194304");
            return;
        }
        SetProperty(handle, "cache-secs", diskCacheEnabled ? "20" : "36000");
        long total = (long)Math.Clamp(memoryBufferMb, 32, 4096) * 1024 * 1024;
        long forward = diskCacheEnabled ? 32L * 1024 * 1024 : total * 4 / 5;
        long back = diskCacheEnabled ? 16L * 1024 * 1024 : total - forward;
        SetProperty(handle, "demuxer-max-bytes", forward.ToString(CultureInfo.InvariantCulture));
        SetProperty(handle, "demuxer-max-back-bytes", back.ToString(CultureInfo.InvariantCulture));
    }

    public string? Identity => identity;
    public bool HasOutput => hasOutput;
    public bool IsBuffering => buffering;
    public bool IsPaused => paused;
    public bool DesiredPaused { get => desiredPaused; set => desiredPaused = value; }
    public bool CanSeek => canSeek;
    public double PositionSeconds => Volatile.Read(ref position);
    public double LastConfirmedPosition => Volatile.Read(ref lastConfirmedPosition);
    public double DurationSeconds => Volatile.Read(ref duration);
    public double BufferedUntilSeconds => Volatile.Read(ref bufferedUntil);
    public double Rate => Volatile.Read(ref rate);
    public string? Aspect => aspect;
    public int VideoWidth => Volatile.Read(ref videoWidth);
    public int VideoHeight => Volatile.Read(ref videoHeight);
    public double VideoFps => Volatile.Read(ref videoFps);
    public string EngineVersion => engineVersion;
    public Uri? CurrentAddress => currentAddress;
    public Uri? CurrentDisplayAddress => currentDisplayAddress;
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

    private bool PhysicalMuted => muted || DebugLog.IsEnabled;

    public event EventHandler? StateChanged;
    public event EventHandler? ProgressChanged;
    public event EventHandler<FilmPlaybackFailedEventArgs>? Failed;
    public event EventHandler? Ended;

    public Task StopAsync() => Task.Run(() => StopCoreAsync(null));
    public Task StopAsync(string expectedOccurrenceId) => Task.Run(() => StopCoreAsync(expectedOccurrenceId));

    public async Task StopForProcessExitAsync()
    {
        await StopAsync().WaitAsync(TimeSpan.FromSeconds(3));
    }

    private async Task StopCoreAsync(string? expectedOccurrenceId)
    {
        if (expectedOccurrenceId is not null && identity != expectedOccurrenceId) return;
        SignalSessions(cancelCurrent: true);
        await operations.WaitAsync();
        try
        {
            if (expectedOccurrenceId is not null && identity != expectedOccurrenceId) return;
            var active = current;
            current = null;
            if (active is not null) await RetireAsync(active);
            await DrainShortVideoRingAsync();
            await DrainRetiringAsync();
            ClearOutput();

        }
        finally { operations.Release(); }
    }

    // Apply to this output only; a queued command must not replace a newer playback intent.
    public async Task SetPausedAsync(string expectedOccurrenceId, bool value)
    {
        if (Volatile.Read(ref pending)?.Identity == expectedOccurrenceId) return;
        IDisposable? permit = null;
        if (!value && acquireOutput is not null)
        {
            ThrowIfDisposed();
            var active = Volatile.Read(ref current);
            if (active is null || active.Identity != expectedOccurrenceId)
                throw new PlaybackException(PlaybackError.CommandFailed);
            permit = await acquireOutput(active.Token).ConfigureAwait(false);
            if (desiredPaused || !ReferenceEquals(Volatile.Read(ref current), active))
            {
                permit.Dispose();
                return;
            }
        }
        using (permit)
        {
            await RunCommandAsync(expectedOccurrenceId, active =>
            {
                SetProperty(active.Handle, "pause", value ? "yes" : "no");
                active.Renderer?.SetActivePlayback(!value);
                paused = value;
                return true;
            });
        }
        StateChanged?.Invoke(this, EventArgs.Empty);
    }

    private static bool IsCurrentSeek(Session active, SeekCompletion seek)
    {
        lock (active.SeekGate) return ReferenceEquals(active.Seek, seek);
    }

    public async Task SeekAsync(string expectedOccurrenceId, double positionSeconds, CancellationToken cancellationToken = default)
    {
        if (!double.IsFinite(positionSeconds) || positionSeconds < 0) throw new PlaybackException(PlaybackError.InvalidSeek);
        ThrowIfDisposed();
        var active = Volatile.Read(ref current);
        if (active is null || active.Identity != expectedOccurrenceId)
            throw new PlaybackException(PlaybackError.CommandFailed);

        using var linked = CancellationTokenSource.CreateLinkedTokenSource(active.Token, cancellationToken);
        var seek = new SeekCompletion(positionSeconds);

        // Phase 1: short hold on commands lock to preempt any older seek and issue mpv time-pos.
        await commands.WaitAsync(linked.Token);
        try
        {
            linked.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(Volatile.Read(ref current), active) || active.Handle == 0)
                throw new PlaybackException(PlaybackError.CommandFailed);
            lock (active.SeekGate)
            {
                active.Seek?.Completed.TrySetCanceled();
                active.Seek = seek;
            }
            SetProperty(active.Handle, "time-pos", positionSeconds.ToString(CultureInfo.InvariantCulture));
        }
        catch (Exception)
        {
            bool isCurrent;
            lock (active.SeekGate)
            {
                isCurrent = ReferenceEquals(active.Seek, seek);
                if (isCurrent) active.Seek = null;
            }
            if (isCurrent)
            {
                Volatile.Write(ref position, Volatile.Read(ref lastConfirmedPosition));
                Interlocked.Exchange(ref lastProgressPublishTicks, Stopwatch.GetTimestamp());
                ProgressChanged?.Invoke(this, EventArgs.Empty);
            }
            throw;
        }
        finally
        {
            commands.Release();
        }

        // Phase 2: wait for seek completion outside commands lock so pause/volume/rate/tracks/new seeks never stall.
        try
        {
            await seek.Completed.Task.WaitAsync(linked.Token);
        }
        catch (OperationCanceledException) when (!linked.Token.IsCancellationRequested && !IsCurrentSeek(active, seek))
        {
            return;
        }
        catch (Exception)
        {
            bool isCurrent;
            lock (active.SeekGate)
            {
                isCurrent = ReferenceEquals(active.Seek, seek);
                if (isCurrent) active.Seek = null;
            }
            if (!isCurrent) return;
            if (!ReferenceEquals(Volatile.Read(ref current), active)) return;
            Volatile.Write(ref position, Volatile.Read(ref lastConfirmedPosition));
            Interlocked.Exchange(ref lastProgressPublishTicks, Stopwatch.GetTimestamp());
            ProgressChanged?.Invoke(this, EventArgs.Empty);
            throw;
        }

        // Phase 3: short hold on commands lock to confirm landed position unless preempted by a newer seek.
        bool acquired = false;
        try
        {
            await commands.WaitAsync(linked.Token);
            acquired = true;
            if (!IsCurrentSeek(active, seek)) return;
            if (!ReferenceEquals(Volatile.Read(ref current), active)) return;
            linked.Token.ThrowIfCancellationRequested();
            if (active.Handle == 0)
                throw new PlaybackException(PlaybackError.CommandFailed);
            double confirmed = ReadNumber(active.Handle, "time-pos");
            if (!double.IsFinite(confirmed) || confirmed < 0) confirmed = positionSeconds;
            Volatile.Write(ref position, confirmed);
            Volatile.Write(ref lastConfirmedPosition, confirmed);
            double cache = ReadNumber(active.Handle, "demuxer-cache-time");
            if (double.IsFinite(cache) && cache >= 0)
                Volatile.Write(ref bufferedUntil, Math.Max(confirmed, cache));
            Interlocked.Exchange(ref lastProgressPublishTicks, Stopwatch.GetTimestamp());
            ProgressChanged?.Invoke(this, EventArgs.Empty);
        }
        catch (Exception)
        {
            if (!IsCurrentSeek(active, seek)) return;
            if (!ReferenceEquals(Volatile.Read(ref current), active)) return;
            Volatile.Write(ref position, Volatile.Read(ref lastConfirmedPosition));
            Interlocked.Exchange(ref lastProgressPublishTicks, Stopwatch.GetTimestamp());
            ProgressChanged?.Invoke(this, EventArgs.Empty);
            throw;
        }
        finally
        {
            lock (active.SeekGate)
                if (ReferenceEquals(active.Seek, seek)) active.Seek = null;
            if (acquired) commands.Release();
        }
    }

    private bool IsLiveDonorActive(Session? donor) =>
        donor is not null && ReferenceEquals(Volatile.Read(ref current), donor) &&
        !donor.Closed && !donor.EventDisposed && !donor.EofReached &&
        donor.Error is null && donor.Handle != 0 && !donor.Token.IsCancellationRequested;

    private double ReadLiveDonorTargetPosition(Session donor, double fallback)
    {
        lock (donor.SeekGate)
            if (donor.Seek is { } activeSeek) return activeSeek.TargetPosition;
        double currentPos = Volatile.Read(ref position);
        return double.IsFinite(currentPos) && currentPos >= 0 ? currentPos : fallback;
    }

    private async Task AlignCandidateToDonorAsync(Session candidate, Session donor, CancellationToken token)
    {
        if (ReadFlag(candidate.Handle, "seekable") == 0)
        {
            LogHandoffAlign(donor, candidate, 0, TryReadNumber(candidate.Handle, "time-pos"), ReadLiveDonorTargetPosition(donor, 0), "not_seekable");
            return;
        }
        double candidateDuration = ReadNumber(candidate.Handle, "duration");
        long deadlineTicks = Stopwatch.GetTimestamp() + (long)(AlignTimeout.TotalSeconds * Stopwatch.Frequency);
        int attempts = 0;
        double? lastLanded = null;
        string exitReason = "converged";
        double? finalLanded = null;
        double finalTarget = 0;

        while (true)
        {
            token.ThrowIfCancellationRequested();
            candidate.Token.ThrowIfCancellationRequested();
            if (!IsLiveDonorActive(donor))
            {
                exitReason = "donor_inactive";
                break;
            }

            double targetPos = ReadLiveDonorTargetPosition(donor, 0);
            double landed = TryReadNumber(candidate.Handle, "time-pos") ?? 0;
            finalTarget = targetPos;
            finalLanded = landed;

            if (candidateDuration > 0 && targetPos >= candidateDuration - 0.5)
            {
                exitReason = "target_past_duration";
                break;
            }
            if (Math.Abs(landed - targetPos) <= AlignToleranceSeconds)
            {
                exitReason = "within_tolerance";
                break;
            }
            if (attempts >= MaxAlignAttempts)
            {
                exitReason = "max_attempts";
                break;
            }
            if (Stopwatch.GetTimestamp() >= deadlineTicks)
            {
                exitReason = "timeout";
                break;
            }

            long alignStartTicks = Stopwatch.GetTimestamp();
            await SeekCandidateForAlignAsync(candidate, targetPos, deadlineTicks, token).ConfigureAwait(false);
            attempts++;

            token.ThrowIfCancellationRequested();
            candidate.Token.ThrowIfCancellationRequested();
            if (!IsLiveDonorActive(donor))
            {
                exitReason = "donor_inactive";
                break;
            }

            double alignElapsedSec = (Stopwatch.GetTimestamp() - alignStartTicks) / (double)Stopwatch.Frequency;
            double? postLandedOpt = TryReadNumber(candidate.Handle, "time-pos");
            double postLanded = postLandedOpt ?? targetPos;
            double postTarget = ReadLiveDonorTargetPosition(donor, targetPos);
            double postDelta = Math.Abs(postLanded - postTarget);
            finalLanded = postLanded;
            finalTarget = postTarget;

            bool repeatedLanding = lastLanded.HasValue && Math.Abs(lastLanded.Value - postLanded) < AlignRepeatedLandingEpsilonSeconds;
            lastLanded = postLanded;
            double remainingSec = (deadlineTicks - Stopwatch.GetTimestamp()) / (double)Stopwatch.Frequency;
            bool cannotConvergeWithinBudget = remainingSec <= 0 || remainingSec < alignElapsedSec;
            bool donorDriftExceedsTolerance = !desiredPaused && alignElapsedSec >= 1.0 &&
                alignElapsedSec * Math.Max(Volatile.Read(ref rate), 1.0) >= 2.0;

            if (!double.IsFinite(postDelta))
            {
                exitReason = "non_finite_delta";
                break;
            }
            if (postDelta <= AlignToleranceSeconds)
            {
                exitReason = "converged";
                break;
            }
            if (attempts >= MaxAlignAttempts)
            {
                exitReason = "max_attempts";
                break;
            }
            if (repeatedLanding)
            {
                exitReason = "repeated_landing";
                break;
            }
            if (cannotConvergeWithinBudget)
            {
                exitReason = "budget_exhausted";
                break;
            }
            if (donorDriftExceedsTolerance)
            {
                exitReason = "donor_drift";
                break;
            }
        }

        LogHandoffAlign(donor, candidate, attempts, finalLanded, finalTarget, exitReason);
    }

    private async Task SeekCandidateForAlignAsync(Session candidate, double targetPos, long deadlineTicks, CancellationToken token)
    {
        double remainingSec = (deadlineTicks - Stopwatch.GetTimestamp()) / (double)Stopwatch.Frequency;
        if (remainingSec <= 0) return;
        TimeSpan remaining = TimeSpan.FromSeconds(remainingSec);

        using var linked = CancellationTokenSource.CreateLinkedTokenSource(candidate.Token, token);
        var renderer = candidate.Renderer;
        if (renderer?.RenderFailure is { } renderFailure) throw renderFailure;
        ulong beforeFrames = renderer?.SubmittedFrames ?? 0;
        renderer?.ResetFirstPresent();

        var seek = new SeekCompletion(targetPos);
        lock (candidate.SeekGate)
            candidate.Seek = seek;
        try
        {
            SetProperty(candidate.Handle, "time-pos", targetPos.ToString(CultureInfo.InvariantCulture));
            await seek.Completed.Task.WaitAsync(remaining, linked.Token).ConfigureAwait(false);
        }
        finally
        {
            lock (candidate.SeekGate)
                if (ReferenceEquals(candidate.Seek, seek)) candidate.Seek = null;
        }

        if (renderer is not null && renderer.SubmittedFrames == beforeFrames)
        {
            double postSeekRemainingSec = (deadlineTicks - Stopwatch.GetTimestamp()) / (double)Stopwatch.Frequency;
            if (postSeekRemainingSec > 0)
            {
                TimeSpan presentWait = TimeSpan.FromSeconds(postSeekRemainingSec);
                if (presentWait > AlignFramePresentWait) presentWait = AlignFramePresentWait;
                try
                {
                    await renderer.FirstPresent.WaitAsync(presentWait, linked.Token).ConfigureAwait(false);
                }
                catch (TimeoutException)
                {
                    renderer.RequestRedraw();
                }
            }
            else
            {
                renderer.RequestRedraw();
            }
        }
    }

    private void LogHandoffAlign(Session donor, Session candidate, int attempts, double? landedSec, double donorSec, string exitReason)
    {
        if (!DebugLog.IsEnabled) return;
        double? deltaSec = landedSec.HasValue && double.IsFinite(landedSec.Value) && double.IsFinite(donorSec)
            ? Math.Round(Math.Abs(landedSec.Value - donorSec), 3)
            : null;
        DebugLog.Info(DebugCategories.FilmPlayback, "mpv", "handoff.align", new
        {
            donorIdentity = donor.Identity,
            candidateIdentity = candidate.Identity,
            attempts,
            landedSec = landedSec.HasValue && double.IsFinite(landedSec.Value) ? Math.Round(landedSec.Value, 3) : (double?)null,
            donorSec = double.IsFinite(donorSec) ? Math.Round(donorSec, 3) : (double?)null,
            deltaSec,
            paused = desiredPaused,
            exitReason
        });
    }

    public Task PlayAsync(string occurrenceId, IReadOnlyList<FilmPlaybackCandidate> candidates,
        double startPosition, CancellationToken token = default, bool preserveFrameOnSwitch = false, int? shortVideoDirection = null) =>
        Task.Run(() => PlayCoreAsync(occurrenceId, candidates, startPosition, token, preserveFrameOnSwitch, shortVideoDirection), token);

    private async Task PlayCoreAsync(string occurrenceId, IReadOnlyList<FilmPlaybackCandidate> candidates,
        double startPosition, CancellationToken token, bool preserveFrameOnSwitch, int? shortVideoDirection)
    {
        if (string.IsNullOrWhiteSpace(occurrenceId) || candidates.Count == 0 ||
            !double.IsFinite(startPosition) || startPosition < 0)
            throw new PlaybackException(PlaybackError.InvalidRequest);
        token.ThrowIfCancellationRequested();
        ThrowIfDisposed();
        var activeTarget = Volatile.Read(ref target) ?? throw new PlaybackException(PlaybackError.InvalidRequest);

        SignalSessions(cancelCurrent: false);
        await operations.WaitAsync(token);
        Session? session = null;
        Session? deferredResumeSession = null;
        try
        {
            ThrowIfDisposed();
            await DrainRetiringAsync();
            ThrowIfDisposed();
            token.ThrowIfCancellationRequested();
            var oldCurrent = current;
            bool preserveOldFrame = preserveFrameOnSwitch && oldCurrent is not null;
            if (!preserveOldFrame) current = null;
            int? direction = shortVideo ? shortVideoDirection : null;
            session = direction is { } step
                ? await TakeShortVideoSessionAsync(step, occurrenceId, candidates, activeTarget) : null;
            if (direction is null || session is null)
                await CancelShortVideoPrebufferingAsync(direction is { } activeDirection ? -activeDirection : null);
            SlotEntry? nextSlot = null;
            if (session is not null)
                lock (ringGate) if (direction is { } requested && shortVideoSlots.TryGetValue(requested, out var found)) nextSlot = found;
            if (session is { } buffered && (buffered.EventDisposed || buffered.EventTask is not { IsCompleted: false }))
            {
                await RetireAsync(buffered);
                session = null;
                nextSlot = null;
            }
            await DrainShortVideoRingAsync(keep: nextSlot);
            if (session is null && !preserveOldFrame && !shortVideo && oldCurrent is not null && oldCurrent.Target == activeTarget &&
                oldCurrent.Renderer?.RenderFailure is null)
            {
                session = oldCurrent;
                oldCurrent = null;
                await ResetSessionAsync(session, occurrenceId, token);
            }
            if (oldCurrent is not null && !preserveOldFrame)
            {
                if (direction is { } offset)
                {
                    var retainTarget = TargetForDirection(-offset);
                    if (retainTarget is not null && ReferenceEquals(oldCurrent.Target, retainTarget))
                        await RetainPreviousAsync(oldCurrent, -offset, retainTarget);
                    else
                        await RetireAsync(oldCurrent);
                }
                else
                {
                    await RetireAsync(oldCurrent);
                }
                if (shortVideo && session is null)
                    await activeTarget.BindSwapChainAsync(0);
            }
            else if (shortVideo && session is null && !preserveOldFrame)
            {
                await activeTarget.BindSwapChainAsync(0);
            }
            bool hotPromote = session is not null && session.Loaded;
            session ??= CreateSession(occurrenceId, activeTarget, CancellationToken.None);
            if (session.Loaded && session.Handle != 0) ApplyBufferOptions(session.Handle, false);
            using var attemptCancel = token.Register(() => { session.Lifetime.Cancel(); if (session.Handle != 0) MpvNative.mpv_wakeup(session.Handle); session.Wakeup.Set(); });
            pending = session;
            if (!preserveOldFrame && !hotPromote)
            {
                Interlocked.Exchange(ref fileSizeBytes, 0);
                ClearOutput();
                identity = occurrenceId;
            }
            if (!preserveOldFrame) lastError = null;
            if (!hotPromote && !preserveOldFrame) StateChanged?.Invoke(this, EventArgs.Empty);

            var candidateErrorCode = PlaybackError.OpenFailed;
            foreach (var candidate in candidates)
            {
                token.ThrowIfCancellationRequested();
                session.Token.ThrowIfCancellationRequested();
                try
                {
                    double openStartPosition = preserveOldFrame && IsLiveDonorActive(oldCurrent)
                        ? ReadLiveDonorTargetPosition(oldCurrent!, startPosition)
                        : startPosition;
                    bool prepared = session.Loaded && session.SelectedCandidate?.Id == candidate.Id &&
                        session.SelectedCandidate.Address == candidate.Address;
                    if (!prepared)
                    {
                        await StopAttemptForReuseAsync(session);
                        session.SelectedCandidate = candidate;
                        session.IsLocalComplete = false;
                        session.DolbyVision = false;
                        session.Loaded = session.VideoConfigured = session.HasPresentedFrame = session.EventDisposed = false;
                        session.Width = session.Height = 0;
                        Interlocked.Exchange(ref session.FileSize, 0);
                        session.Error = null;
                        session.FirstFrame = new(TaskCreationOptions.RunContinuationsAsynchronously);
                        if (session.Handle == 0)
                            await InitializeSessionAsync(session, activeTarget, candidate, openStartPosition);
                        else
                            ConfigureMedia(session.Handle, candidate, openStartPosition);
                        session.Renderer!.ResetFirstPresent();
                        StartEventLoop(session);
                        Command(session.Handle, "loadfile", candidate.Address.AbsoluteUri, "replace");
                    }
                    await session.FirstFrame.Task.WaitAsync(TimeSpan.FromSeconds(45), session.Token);
                    token.ThrowIfCancellationRequested();
                    session.Token.ThrowIfCancellationRequested();

                    if (preserveOldFrame && IsLiveDonorActive(oldCurrent))
                    {
                        await AlignCandidateToDonorAsync(session, oldCurrent!, token);
                        token.ThrowIfCancellationRequested();
                        session.Token.ThrowIfCancellationRequested();
                    }

                    if (session.Renderer?.RenderFailure is { } preCommitFailure) throw preCommitFailure;
                    IDisposable? permit = !desiredPaused ? await AcquireOutputAsync(session) : null;
                    try
                    {
                        ThrowIfDisposed();
                        token.ThrowIfCancellationRequested();
                        session.Token.ThrowIfCancellationRequested();
                        if (!ReferenceEquals(pending, session)) throw new OperationCanceledException(session.Token);
                        if (session.Renderer?.RenderFailure is { } postAcquireFailure) throw postAcquireFailure;

                        if (permit is null && acquireOutput is not null && !desiredPaused)
                        {
                            permit = await AcquireOutputAsync(session);
                            ThrowIfDisposed();
                            token.ThrowIfCancellationRequested();
                            session.Token.ThrowIfCancellationRequested();
                            if (!ReferenceEquals(pending, session)) throw new OperationCanceledException(session.Token);
                            if (session.Renderer?.RenderFailure is { } postRetryFailure) throw postRetryFailure;
                        }

                        bool hasDonor = preserveOldFrame && oldCurrent is not null && ReferenceEquals(current, oldCurrent);
                        if (hasDonor) oldCurrent!.Renderer?.DetachTarget();
                        await session.Renderer!.CommitToTargetAsync(CancellationToken.None, activeTarget);

                        double? donorCommitPos = hasDonor ? Volatile.Read(ref position) : null;
                        bool hasAdmission = acquireOutput is null || permit is not null;
                        bool committedPaused;
                        double committedPos;
                        await commands.WaitAsync(CancellationToken.None);
                        try
                        {
                            if (hasDonor && oldCurrent!.Handle != 0)
                            {
                                try
                                {
                                    MpvNative.mpv_set_property_string(oldCurrent.Handle, "mute", "yes");
                                    MpvNative.mpv_set_property_string(oldCurrent.Handle, "pause", "yes");
                                }
                                catch { }
                            }
                            committedPaused = !hasAdmission ? true : desiredPaused;
                            SetVolume(session);
                            SetProperty(session.Handle, "speed", Volatile.Read(ref rate).ToString(CultureInfo.InvariantCulture));
                            SetProperty(session.Handle, "video-aspect-override", aspect ?? "no");
                            SetProperty(session.Handle, "mute", PhysicalMuted ? "yes" : "no");
                            SetProperty(session.Handle, "pause", committedPaused ? "yes" : "no");
                            session.Renderer?.SetActivePlayback(!committedPaused);

                            current = session;
                            pending = null;
                            identity = occurrenceId;

                            ReadFileSize(session);
                            Interlocked.Exchange(ref fileSizeBytes, session.FileSize > 0 ? session.FileSize : 0);
                            double initialPos = TryReadNumber(session.Handle, "time-pos") is >= 0 and var confirmed ? confirmed : openStartPosition;
                            committedPos = initialPos;
                            currentAddress = session.SelectedCandidate?.Address;
                            currentDisplayAddress = session.SelectedCandidate?.DisplayAddress ?? session.SelectedCandidate?.Address;
                            lastError = null;
                            Volatile.Write(ref videoWidth, session.Width);
                            Volatile.Write(ref videoHeight, session.Height);
                            double initialFps = TryReadNumber(session.Handle, "container-fps") is > 0 and var fps ? fps : 0;
                            if (initialFps > 0)
                            {
                                Volatile.Write(ref videoFps, initialFps);
                                session.Renderer?.SetExpectedFps(initialFps);
                            }
                            Volatile.Write(ref position, initialPos);
                            Volatile.Write(ref lastConfirmedPosition, initialPos);
                            Volatile.Write(ref duration, Math.Max(0, ReadNumber(session.Handle, "duration")));
                            hasOutput = true;
                            Volatile.Write(ref bufferedUntil, Math.Max(initialPos, ReadNumber(session.Handle, "demuxer-cache-time")));
                            paused = committedPaused;
                            buffering = ReadFlag(session.Handle, "paused-for-cache") != 0;
                            canSeek = ReadFlag(session.Handle, "seekable") != 0;
                            tracks = CaptureTracks(session);
                            chapters = CaptureChapters(session);
                            output = CaptureOutput(session, tracks, session.DolbyVision);
                            Interlocked.Exchange(ref lastProgressPublishTicks, Stopwatch.GetTimestamp());
                        }
                        finally { commands.Release(); }

                        permit?.Dispose();
                        permit = null;

                        if (DebugLog.IsEnabled && hasDonor)
                        {
                            DebugLog.Info(DebugCategories.FilmPlayback, "mpv", "handoff.committed", new
                            {
                                donorIdentity = oldCurrent!.Identity,
                                candidateIdentity = occurrenceId,
                                donorSec = donorCommitPos.HasValue && double.IsFinite(donorCommitPos.Value) ? Math.Round(donorCommitPos.Value, 3) : (double?)null,
                                candidateSec = double.IsFinite(committedPos) ? Math.Round(committedPos, 3) : (double?)null,
                                deltaSec = donorCommitPos.HasValue && double.IsFinite(donorCommitPos.Value) && double.IsFinite(committedPos)
                                    ? Math.Round(Math.Abs(committedPos - donorCommitPos.Value), 3) : (double?)null,
                                paused = committedPaused,
                                deferredResume = !hasAdmission && !desiredPaused
                            });
                        }
                        StateChanged?.Invoke(this, EventArgs.Empty);
                        if (hasDonor) BeginRetire(oldCurrent!);
                        if (!hasAdmission && !desiredPaused) deferredResumeSession = session;
                        break;
                    }
                    finally
                    {
                        permit?.Dispose();
                    }
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested || session.Token.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception error)
                {
                    candidateErrorCode = session.Error ?? Safe(error).Code;
                    if (DebugLog.IsEnabled)
                        DebugLog.Error(DebugCategories.FilmPlayback, "mpv", "play.attempt_failed",
                            new { identity = occurrenceId, candidateId = candidate.Id, code = candidateErrorCode,
                                hasOutput, buffering, paused }, error: error);
                    if (ReferenceEquals(current, session)) current = null;
                    if (session.Renderer is null || session.Renderer.RenderFailure is not null) await CloseAttemptAsync(session);
                    else await StopAttemptForReuseAsync(session);
                }
            }

            if (!ReferenceEquals(current, session))
            {
                if (!preserveOldFrame || !IsLiveDonorActive(oldCurrent))
                {
                    lastError = candidateErrorCode;
                    StateChanged?.Invoke(this, EventArgs.Empty);
                }
                throw new PlaybackException(candidateErrorCode);
            }
        }
        finally
        {
            if (session is not null && !ReferenceEquals(current, session))
            {
                if (ReferenceEquals(pending, session)) pending = null;
                await RetireAsync(session);
                if (current is null && pending is null) ClearOutput();
            }
            operations.Release();
        }

        if (deferredResumeSession is { } resumed && acquireOutput is not null && !desiredPaused &&
            ReferenceEquals(Volatile.Read(ref current), resumed) && !disposed && !resumed.Token.IsCancellationRequested)
        {
            try
            {
                using var resumePermit = await acquireOutput(resumed.Token).ConfigureAwait(false);
                bool didResume = false;
                await commands.WaitAsync(resumed.Token).ConfigureAwait(false);
                try
                {
                    if (ReferenceEquals(Volatile.Read(ref current), resumed) && !desiredPaused && !disposed && resumed.Handle != 0)
                    {
                        SetProperty(resumed.Handle, "pause", "no");
                        resumed.Renderer?.SetActivePlayback(true);
                        paused = false;
                        didResume = true;
                    }
                }
                finally { commands.Release(); }
                if (didResume) StateChanged?.Invoke(this, EventArgs.Empty);
            }
            catch (OperationCanceledException) { }
        }
    }

    private Session CreateSession(string occurrenceId, IFilmVideoTarget activeTarget, CancellationToken token)
    {
        var lifetime = CancellationTokenSource.CreateLinkedTokenSource(token);
        var session = new Session { Identity = occurrenceId, Lifetime = lifetime, Token = lifetime.Token,
            Target = activeTarget, FirstFrame = new(TaskCreationOptions.RunContinuationsAsynchronously) };
        lock (sessionsGate) sessions.Add(session);
        return session;
    }

    private async Task InitializeSessionAsync(Session session, IFilmVideoTarget activeTarget,
        FilmPlaybackCandidate candidate, double startPosition, bool isPrebuffer = false)
    {
        lock (sessionsGate) session.Handle = MpvNative.mpv_create();
        if (session.Handle == 0) throw new PlaybackException(PlaybackError.NativeUnavailable);

        await activeTarget.WaitForTargetAsync(session.Token);
        var targetDesc = activeTarget.Describe();
        bool initialHdr = targetDesc.Window != 0 && targetDesc.Window == Volatile.Read(ref lastKnownHdrWindow)
            && Volatile.Read(ref lastKnownHdr);
        session.DisplayHdr = initialHdr;

        Configure(session.Handle, candidate, startPosition, initialHdr, Volatile.Read(ref rate), aspect, isPrebuffer);
        if (DebugLog.IsEnabled) MpvNative.Check(MpvNative.mpv_request_log_messages(session.Handle, "warn"));
        MpvNative.Check(MpvNative.mpv_initialize(session.Handle));
        engineVersion = NormalizeEngineVersion(ReadString(session.Handle, "mpv-version"));
        session.Renderer = new MpvD3D11Renderer(session.Handle, activeTarget,
            hdr => OnDisplayHdrChanged(session, hdr));
        if (targetDesc.Window != 0)
        {
            Volatile.Write(ref lastKnownHdrWindow, targetDesc.Window);
            Volatile.Write(ref lastKnownHdr, session.Renderer.DisplayHdr);
        }
        if (session.Renderer.DisplayHdr != session.DisplayHdr)
        {
            session.DisplayHdr = session.Renderer.DisplayHdr;
            SetProperty(session.Handle, "target-colorspace-hint", session.DisplayHdr ? "yes" : "no");
            SetProperty(session.Handle, "target-trc", session.DisplayHdr ? "linear" : "srgb");
        }

        Observe(session.Handle, "time-pos", MpvNative.FormatDouble);
        Observe(session.Handle, "duration", MpvNative.FormatDouble);
        Observe(session.Handle, "demuxer-cache-time", MpvNative.FormatDouble);
        Observe(session.Handle, "eof-reached", MpvNative.FormatFlag);
        Observe(session.Handle, "pause", MpvNative.FormatFlag);
        Observe(session.Handle, "paused-for-cache", MpvNative.FormatFlag);
        Observe(session.Handle, "seekable", MpvNative.FormatFlag);
        Observe(session.Handle, "file-size", MpvNative.FormatInt64);
        Observe(session.Handle, "video-params/w", MpvNative.FormatInt64);
        Observe(session.Handle, "video-params/h", MpvNative.FormatInt64);
        Observe(session.Handle, "container-fps", MpvNative.FormatDouble);
        Observe(session.Handle, "hwdec-current", MpvNative.FormatString);
        Observe(session.Handle, "video-params/gamma", MpvNative.FormatString);
        Observe(session.Handle, "track-list", MpvNative.FormatNone);
        Observe(session.Handle, "chapter-list", MpvNative.FormatNone);

        MpvNative.mpv_request_event(session.Handle, MpvNative.EventFileLoaded, 1);
        MpvNative.mpv_request_event(session.Handle, MpvNative.EventVideoReconfig, 1);
        MpvNative.mpv_request_event(session.Handle, MpvNative.EventEndFile, 1);
        MpvNative.mpv_request_event(session.Handle, MpvNative.EventSeek, 1);
        MpvNative.mpv_request_event(session.Handle, MpvNative.EventPlaybackRestart, 1);

    }

    private void ConfigureMedia(nint handle, FilmPlaybackCandidate candidate, double startPosition)
    {
        var headers = NativeHttpMediaPolicy.ValidateRequest(candidate.Address, candidate.Headers, allowAdaptive: true);
        SetProperty(handle, "pause", "yes");
        SetProperty(handle, "mute", "yes");
        SetProperty(handle, "start", startPosition.ToString(CultureInfo.InvariantCulture));
        SetProperty(handle, "speed", Volatile.Read(ref rate).ToString(CultureInfo.InvariantCulture));
        SetProperty(handle, "video-aspect-override", aspect ?? "no");
        SetProperty(handle, "http-header-fields", string.Join(",", headers.Where(pair =>
            !pair.Key.Equals("user-agent", StringComparison.OrdinalIgnoreCase) &&
            !pair.Key.Equals("referer", StringComparison.OrdinalIgnoreCase)).Select(pair => $"'{pair.Key}: {EscapeListValue(pair.Value)}'")));
        SetProperty(handle, "user-agent", headers.TryGetValue("user-agent", out var agent) ? agent : "");
        SetProperty(handle, "referrer", headers.TryGetValue("referer", out var referer) ? referer : "");
        ApplyBufferOptions(handle, false);
    }

    private async Task<IDisposable?> AcquireOutputAsync(Session session)
    {
        if (acquireOutput is null) return null;
        var token = session.Token;
        operations.Release();
        IDisposable? permit = null;
        try
        {
            permit = await acquireOutput(token);
            return permit;
        }
        finally
        {
            await operations.WaitAsync();
            if (token.IsCancellationRequested || !ReferenceEquals(pending, session)) permit?.Dispose();
        }
    }

    private void SignalSessions(bool cancelCurrent)
    {
        lock (sessionsGate)
        {
            foreach (var session in sessions)
            {
                if (session.Closed) continue;
                if (!cancelCurrent && !ReferenceEquals(session, pending)) continue;
                session.Lifetime.Cancel();
                if (session.Handle != 0) MpvNative.mpv_wakeup(session.Handle);
                session.Wakeup.Set();
            }
        }
    }

    private async Task ResetSessionAsync(Session session, string occurrenceId, CancellationToken token)
    {
        lock (sessionsGate) session.Lifetime.Cancel();
        await StopAttemptForReuseAsync(session);
        await commands.WaitAsync();
        try
        {
            lock (sessionsGate)
            {
                session.Lifetime.Dispose();
                session.Lifetime = CancellationTokenSource.CreateLinkedTokenSource(token);
                session.Token = session.Lifetime.Token;
                session.Identity = occurrenceId;
            }
        }
        finally { commands.Release(); }
    }

    private async Task StopAttemptForReuseAsync(Session session)
    {
        lock (sessionsGate)
        {
            session.AttemptLifetime?.Cancel();
            if (session.Handle != 0) MpvNative.mpv_wakeup(session.Handle);
            session.Wakeup.Set();
        }
        if (session.EventTask is not null) { await session.EventTask; session.EventTask = null; }
        session.AttemptLifetime?.Dispose();
        session.AttemptLifetime = null;
        session.EventLoopStarted = false;
        await commands.WaitAsync();
        try
        {
            if (session.Handle == 0) return;
            Command(session.Handle, "stop");
            while (true)
            {
                var pointer = MpvNative.mpv_wait_event(session.Handle, 0);
                if (pointer == 0 || Marshal.PtrToStructure<MpvNative.Event>(pointer).EventId == MpvNative.EventNone) break;
            }
            session.Loaded = false;
        }
        finally { commands.Release(); }
    }

    private void OnDisplayHdrChanged(Session session, bool displayHdr)
    {
        session.DisplayHdr = displayHdr;
        var handle = session.Handle;
        if (handle == 0 || session.Token.IsCancellationRequested) return;
        _ = Task.Run(async () =>
        {
            await commands.WaitAsync();
            try
            {
                if (session.Handle != handle || session.Token.IsCancellationRequested) return;
                SetProperty(handle, "target-colorspace-hint", displayHdr ? "yes" : "no");
                SetProperty(handle, "target-trc", displayHdr ? "linear" : "srgb");
                if (ReferenceEquals(Volatile.Read(ref current), session))
                {
                    output = CaptureOutput(session);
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

    private void Configure(nint handle, FilmPlaybackCandidate candidate, double position, bool displayHdr,
        double rate, string? aspect, bool isPrebuffer)
    {
        var normalized = NativeHttpMediaPolicy.ValidateRequest(candidate.Address, candidate.Headers, allowAdaptive: true);
        SetOption(handle, "vo", "libmpv"); SetOption(handle, "ao", "wasapi");
        SetOption(handle, "hwdec", "d3d11va,d3d11va-copy"); SetOption(handle, "keep-open", "no");
        SetOption(handle, "config", "no"); SetOption(handle, "vo-mmcss-profile", "Playback"); SetOption(handle, "video-timing-offset", "0.005");
        SetOption(handle, "target-colorspace-hint", displayHdr ? "yes" : "no");
        SetOption(handle, "target-colorspace-hint-mode", "target");
        SetOption(handle, "target-prim", "bt.709");
        SetOption(handle, "target-trc", displayHdr ? "linear" : "srgb");
        SetOption(handle, "tone-mapping", "bt.2390");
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
        SetOption(handle, "cache", "yes");
        long total = (long)Math.Clamp(memoryBufferMb, 32, 4096) * 1024 * 1024;
        bool disk = diskCacheEnabled;
        SetOption(handle, "cache-secs", isPrebuffer ? (disk ? "4" : "10") : disk ? "20" : "36000");
        long forward = isPrebuffer ? (disk ? 8L : 16L) * 1024 * 1024 : disk ? 32L * 1024 * 1024 : total * 4 / 5;
        long back = isPrebuffer ? (disk ? 2L : 4L) * 1024 * 1024 : disk ? 16L * 1024 * 1024 : total - forward;
        SetOption(handle, "demuxer-max-bytes", forward.ToString(CultureInfo.InvariantCulture));
        SetOption(handle, "demuxer-max-back-bytes", back.ToString(CultureInfo.InvariantCulture));
    }

    private void StartEventLoop(Session session)
    {
        if (session.EventLoopStarted) return;
        session.EventLoopStarted = true;
        session.AttemptLifetime = CancellationTokenSource.CreateLinkedTokenSource(session.Token);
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
                                new { identity = session.Identity, prefix = NativeLogText(message.Prefix),
                                    level = NativeLogText(message.Level), message = NativeLogText(message.Text) });
                    }
                    else if (value.EventId == MpvNative.EventFileLoaded)
                    {
                        session.Loaded = true;
                        ReadFileSize(session);
                    }
                    else if (value.EventId == MpvNative.EventVideoReconfig)
                    {
                        session.Width = ReadDimension(session.Handle, "video-params/w");
                        session.Height = ReadDimension(session.Handle, "video-params/h");
                        session.VideoConfigured = session.Width > 0 && session.Height > 0;
                        session.Renderer?.RequestRedraw();
                        if (session.VideoConfigured && session.HasPresentedFrame) session.FirstFrame.TrySetResult();
                    }
                    else if (value.EventId == MpvNative.EventEndFile && value.Data != 0)
                    {
                        var ending = Marshal.PtrToStructure<MpvNative.EndFileEvent>(value.Data);
                        if (ending.Reason == MpvNative.EndReasonRedirect) continue;
                        if (ending.Reason == MpvNative.EndReasonEof)
                        {
                            session.Renderer?.SetActivePlayback(false);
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
                            session.Renderer?.SetActivePlayback(false);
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
            if (DebugLog.IsEnabled)
                DebugLog.Error(DebugCategories.FilmPlayback, "mpv", "event.loop_failed",
                    new { identity = session.Identity, code = session.Error, hasOutput, buffering, paused }, error: error);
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
        if (!ReferenceEquals(Volatile.Read(ref current), session) || disposed || session.Token.IsCancellationRequested)
            return;
        if (property.Name == 0 || Marshal.PtrToStringUTF8(property.Name) is not { } name) return;

        if (name == "eof-reached")
        {
            if (property.Format != MpvNative.FormatFlag || property.Data == 0) return;
            session.EofReached = Marshal.PtrToStructure<int>(property.Data) != 0;
            if (session.EofReached)
            {
                session.Renderer?.SetActivePlayback(false);
                if (Volatile.Read(ref duration) > 0) Volatile.Write(ref bufferedUntil, Volatile.Read(ref duration));
            }
            Interlocked.Exchange(ref lastProgressPublishTicks, Stopwatch.GetTimestamp());
            ProgressChanged?.Invoke(this, EventArgs.Empty);
            return;
        }
        if (name is "time-pos" or "duration" or "demuxer-cache-time")
        {
            if (property.Format != MpvNative.FormatDouble || property.Data == 0) return;
            if (name == "time-pos")
                lock (session.SeekGate)
                    if (session.Seek is not null) return;
            double value = Marshal.PtrToStructure<double>(property.Data);
            if (!double.IsFinite(value) || value < 0) return;
            if (name == "time-pos")
            {
                Volatile.Write(ref position, value);
                if (session.HasPresentedFrame) Volatile.Write(ref lastConfirmedPosition, value);
            }
            else if (name == "duration")
            {
                Volatile.Write(ref duration, value);
                Interlocked.Exchange(ref lastProgressPublishTicks, Stopwatch.GetTimestamp());
                ProgressChanged?.Invoke(this, EventArgs.Empty);
                return;
            }
            else
            {
                double totalDuration = Volatile.Read(ref duration);
                Volatile.Write(ref bufferedUntil, totalDuration > 0 && (session.EofReached || value >= totalDuration - 0.5)
                    ? totalDuration : Math.Max(Volatile.Read(ref position), value));
            }
            long nowTicks = Stopwatch.GetTimestamp();
            long prevTicks = Interlocked.Read(ref lastProgressPublishTicks);
            if (nowTicks - prevTicks >= Stopwatch.Frequency / 4 &&
                Interlocked.CompareExchange(ref lastProgressPublishTicks, nowTicks, prevTicks) == prevTicks)
            {
                ProgressChanged?.Invoke(this, EventArgs.Empty);
            }
            return;
        }
        switch (name)
        {
            case "pause" or "paused-for-cache" or "seekable":
                if (property.Format != MpvNative.FormatFlag || property.Data == 0) return;
                bool flag = Marshal.ReadInt32(property.Data) != 0;
                if (name == "pause")
                {
                    bool changed = paused != flag;
                    paused = flag;
                    session.Renderer?.SetActivePlayback(!flag && !session.EofReached);
                    if (!changed) return;
                }
                else if (name == "paused-for-cache")
                {
                    if (buffering == flag) return;
                    buffering = flag;
                }
                else
                {
                    if (canSeek == flag) return;
                    canSeek = flag;
                }
                break;
            case "file-size":
                if (property.Format != MpvNative.FormatInt64 || property.Data == 0) return;
                long nextSize = Marshal.ReadInt64(property.Data);
                long prevSessionSize = Interlocked.Exchange(ref session.FileSize, nextSize);
                if (ReferenceEquals(Volatile.Read(ref current), session))
                {
                    long nextPublished = nextSize > 0 ? nextSize : 0;
                    if (Interlocked.Exchange(ref fileSizeBytes, nextPublished) == nextPublished) return;
                }
                else if (prevSessionSize == nextSize) return;
                break;
            case "video-params/w" or "video-params/h":
                if (property.Format != MpvNative.FormatInt64 || property.Data == 0) return;
                int size = (int)Math.Max(0, Marshal.ReadInt64(property.Data));
                if (name == "video-params/w")
                {
                    if (Interlocked.Exchange(ref videoWidth, size) == size) return;
                }
                else
                {
                    if (Interlocked.Exchange(ref videoHeight, size) == size) return;
                }
                break;
            case "container-fps":
                if (property.Format != MpvNative.FormatDouble || property.Data == 0) return;
                double fps = Marshal.PtrToStructure<double>(property.Data);
                if (!double.IsFinite(fps) || fps < 0) fps = 0;
                double prevFps = Volatile.Read(ref videoFps);
                Volatile.Write(ref videoFps, fps);
                session.Renderer?.SetExpectedFps(fps);
                if (prevFps == fps) return;
                break;
            case "hwdec-current" or "video-params/gamma":
                var prevGammaOutput = output;
                var nextGammaOutput = CaptureOutput(session);
                output = nextGammaOutput;
                if (SameOutputCapabilities(prevGammaOutput, nextGammaOutput)) return;
                break;
            case "track-list":
                var prevTracks = tracks;
                var nextTracks = CaptureTracks(session);
                tracks = nextTracks;
                var prevTrackOutput = output;
                var nextTrackOutput = CaptureOutput(session, nextTracks, session.DolbyVision);
                output = nextTrackOutput;
                if (ReferenceEquals(prevTracks, nextTracks) && SameOutputCapabilities(prevTrackOutput, nextTrackOutput)) return;
                break;
            case "chapter-list":
                var prevChapters = chapters;
                var nextChapters = CaptureChapters(session);
                chapters = nextChapters;
                if (ReferenceEquals(prevChapters, nextChapters)) return;
                break;
            default: return;
        }
        StateChanged?.Invoke(this, EventArgs.Empty);
    }

    private static void Observe(nint handle, string property, int format) =>
        MpvNative.Check(MpvNative.mpv_observe_property(handle, 0, property, format));
    private static string EscapeListValue(string value) => value.Replace("\\", "\\\\", StringComparison.Ordinal)
        .Replace("'", "\\'", StringComparison.Ordinal).Replace(",", "\\,", StringComparison.Ordinal);
    private static void SetOption(nint handle, string name, string value) => MpvNative.Check(MpvNative.mpv_set_option_string(handle, name, value));
    private static void SetProperty(nint handle, string name, string value) => MpvNative.Check(MpvNative.mpv_set_property_string(handle, name, value));

    private static int ReadFlag(nint handle, string name)
    {
        int result = MpvNative.mpv_get_property(handle, name, MpvNative.FormatFlag, out int value);
        if (result == MpvNative.ErrorPropertyUnavailable) return 0;
        MpvNative.Check(result);
        return value;
    }

    private static void ReadFileSize(Session session)
    {
        if (TryReadNumber(session.Handle, "file-size") is > 0 and var bytes)
            Interlocked.Exchange(ref session.FileSize, (long)bytes);
    }

    private static double ReadNumber(nint handle, string name) => TryReadNumber(handle, name) ?? 0;

    private static double? TryReadNumber(nint handle, string name)
    {
        int result = MpvNative.mpv_get_property(handle, name, MpvNative.FormatDouble, out double value);
        if (result == MpvNative.ErrorPropertyUnavailable) return null;
        MpvNative.Check(result);
        return double.IsFinite(value) ? value : null;
    }

    private static int ReadDimension(nint handle, string property)
    {
        double? value = TryReadNumber(handle, property);
        return value is >= 0 and <= int.MaxValue ? (int)value.Value : 0;
    }

    private static ulong ReadCounter(nint handle, string property)
    {
        double? value = TryReadNumber(handle, property);
        return value is >= 0 && value < ulong.MaxValue ? (ulong)value.Value : 0;
    }

    private static string NativeLogText(nint pointer)
    {
        if (pointer == 0) return "";
        int length = 0;
        while (length < 2048 && Marshal.ReadByte(pointer, length) != 0) length++;
        string text = Marshal.PtrToStringUTF8(pointer, length) ?? "";
        text = Regex.Replace(text, @"https?://\S+", "[url]");
        return Regex.Replace(text, @"(?im)(authorization|cookie|set-cookie|proxy-authorization)\s*:[^\r\n]*", "$1: [redacted]");
    }

    private static string ReadString(nint handle, string name)
    {
        int result = MpvNative.mpv_get_property(handle, name, MpvNative.FormatString, out nint value);
        if (result == MpvNative.ErrorPropertyUnavailable) return "";
        MpvNative.Check(result);
        return MpvNative.TakeString(value);
    }

    private static string NormalizeEngineVersion(string value)
    {
        if (string.IsNullOrWhiteSpace(value)) return "";
        value = value.Trim();
        return value.StartsWith("libmpv", StringComparison.OrdinalIgnoreCase) ? value : $"libmpv {value}";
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
            session.Handle == 0 || session.Token.IsCancellationRequested)
            return;
        await commands.WaitAsync(session.Token);
        try
        {
            if (!ReferenceEquals(Volatile.Read(ref current), session) ||
                session.Handle == 0 || session.Token.IsCancellationRequested)
                return;
            SetVolume(session);
            SetProperty(session.Handle, "mute", PhysicalMuted ? "yes" : "no");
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
        MpvNative.Check(MpvNative.mpv_set_property(session.Handle, "volume", MpvNative.FormatDouble, ref value));
    }

    private async Task<T> RunCommandAsync<T>(string expectedOccurrenceId, Func<Session, T> action, CancellationToken token = default)
    {
        ThrowIfDisposed();
        var active = Volatile.Read(ref current);
        if (active is null || active.Identity != expectedOccurrenceId)
            throw new PlaybackException(PlaybackError.CommandFailed);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(active.Token, token);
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
        await RunCommandAsync(expectedOccurrenceId, active =>
        {
            SetProperty(active.Handle, "speed", value.ToString(CultureInfo.InvariantCulture));
            Volatile.Write(ref rate, value);
            return true;
        });
        StateChanged?.Invoke(this, EventArgs.Empty);
    }

    public async Task AspectAsync(string expectedOccurrenceId, string? value)
    {
        await RunCommandAsync(expectedOccurrenceId, active =>
        {
            SetProperty(active.Handle, "video-aspect-override", value ?? "no");
            aspect = value;
            return true;
        });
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
        var previous = tracks;
        var value = await RunCommandAsync(expectedOccurrenceId, CaptureTracks, token);
        tracks = value;
        if (!ReferenceEquals(previous, value)) StateChanged?.Invoke(this, EventArgs.Empty);
        return value;
    }

    public async Task<IReadOnlyList<FilmMediaChapter>> ReadChaptersAsync(string expectedOccurrenceId, CancellationToken token = default)
    {
        var previous = chapters;
        var value = await RunCommandAsync(expectedOccurrenceId, CaptureChapters, token);
        chapters = value;
        if (!ReferenceEquals(previous, value)) StateChanged?.Invoke(this, EventArgs.Empty);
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

    private static bool SameOutputCapabilities(FilmOutputObservation? a, FilmOutputObservation? b) =>
        (a is null && b is null) ||
        (a is not null && b is not null &&
         a.NativeHdr == b.NativeHdr &&
         a.ToneMapped == b.ToneMapped &&
         a.DolbyVision == b.DolbyVision &&
         a.HardwareDecoding == b.HardwareDecoding &&
         a.AudioDegraded == b.AudioDegraded);

    private MpvDiagnostics ReadDiagnostics(Session active)
    {
        var previous = output;
        var observed = CaptureOutput(active);
        output = observed;
        var value = new MpvDiagnostics(active.Renderer?.SubmittedFrames ?? 0, ReadCounter(active.Handle, "frame-drop-count"),
            ReadCounter(active.Handle, "decoder-frame-drop-count"), TryReadNumber(active.Handle, "demuxer-cache-time"),
            TryReadNumber(active.Handle, "demuxer-cache-duration"), TryReadNumber(active.Handle, "estimated-vf-fps"),
            observed.HardwareDecoding, observed.ToneMapped, active.DisplayHdr, lastError ?? "",
            TryReadNumber(active.Handle, "avsync") ?? 0,
            ReadString(active.Handle, "hwdec-current") is { Length: > 0 } hwdecCurrent ? hwdecCurrent : null,
            ReadString(active.Handle, "video-params/pixelformat") is { Length: > 0 } pixelFormat ? pixelFormat : null,
            ReadString(active.Handle, "video-params/hw-pixelformat") is { Length: > 0 } hwPixelFormat ? hwPixelFormat : null);
        lastDiagnostics = value;
        if (!SameOutputCapabilities(previous, observed))
            StateChanged?.Invoke(this, EventArgs.Empty);
        return value;
    }

    private FilmMediaTracks CaptureTracks(Session session)
    {
        bool dolbyVision = false;
        var list = ReadNode<FilmMediaTrack[]>(session.Handle, "track-list", root =>
        {
            var items = new List<FilmMediaTrack>();
            foreach (var row in NodeArray(root))
            {
                if (row.Format != MpvNative.FormatNodeMap) continue;
                FilmTrackKind kind;
                switch (NodeText(NodeMember(row, "type")))
                {
                    case "video": kind = FilmTrackKind.Video; break;
                    case "audio": kind = FilmTrackKind.Audio; break;
                    case "sub": kind = FilmTrackKind.Subtitle; break;
                    default: continue;
                }
                long? id = TryNodeInteger(NodeMember(row, "id"));
                if (id is null || id.Value < int.MinValue || id.Value > int.MaxValue) continue;
                bool selected = NodeBoolean(NodeMember(row, "selected"));
                if (kind == FilmTrackKind.Video && selected &&
                    NodeMember(row, "dolby-vision-profile") is { Format: MpvNative.FormatInt64, Value.Int64: > 0 })
                    dolbyVision = true;
                items.Add(new FilmMediaTrack((int)id.Value, kind,
                    NodeText(NodeMember(row, "codec")), NodeText(NodeMember(row, "lang")),
                    NodeText(NodeMember(row, "title")), selected));
            }
            return items.ToArray();
        }, []);
        session.DolbyVision = dolbyVision;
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
        var rows = ReadNode<(double Time, string Title)[]>(session.Handle, "chapter-list", root =>
        {
            var items = new List<(double Time, string Title)>();
            foreach (var row in NodeArray(root))
            {
                if (row.Format != MpvNative.FormatNodeMap) continue;
                if (TryNodeNumber(NodeMember(row, "time")) is not { } time) continue;
                items.Add((time, NodeText(NodeMember(row, "title"))));
            }
            return items.ToArray();
        }, []);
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

    private FilmOutputObservation CaptureOutput(Session session, FilmMediaTracks? effectiveTracks = null, bool? dolbyVision = null)
    {
        string gamma = ReadString(session.Handle, "video-params/gamma");
        bool hdrSource = gamma is "pq" or "hlg";
        string decoder = ReadString(session.Handle, "hwdec-current");
        bool hasAudio = (effectiveTracks ?? tracks)?.Audio.Any(track => track.Selected) == true;
        bool audioAvailable = ReadString(session.Handle, "current-ao").Length > 0;
        return new(session.Renderer?.SubmittedFrames ?? 0,
            hdrSource && session.DisplayHdr, hdrSource && !session.DisplayHdr, dolbyVision ?? session.DolbyVision,
            decoder.Length > 0 && decoder != "no", hasAudio && !audioAvailable);
    }

    private static T ReadNode<T>(nint handle, string property, Func<MpvNative.Node, T> consume, T fallback)
    {
        int result = MpvNative.mpv_get_property(handle, property, MpvNative.FormatNode, out MpvNative.Node node);
        if (result == MpvNative.ErrorPropertyUnavailable) return fallback;
        MpvNative.Check(result);
        try { return consume(node); }
        finally { MpvNative.mpv_free_node_contents(ref node); }
    }

    private static IReadOnlyList<MpvNative.Node> NodeArray(MpvNative.Node node)
    {
        if (node.Format != MpvNative.FormatNodeArray) return [];
        var list = Marshal.PtrToStructure<MpvNative.NodeList>(node.Value.List);
        if (list.Count <= 0) return [];
        var values = new MpvNative.Node[list.Count];
        int size = Marshal.SizeOf<MpvNative.Node>();
        for (int index = 0; index < list.Count; index++)
            values[index] = Marshal.PtrToStructure<MpvNative.Node>(list.Values + index * size);
        return values;
    }

    private static MpvNative.Node NodeMember(MpvNative.Node node, string key)
    {
        if (node.Format != MpvNative.FormatNodeMap) return default;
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
        _ => ""
    };
    private static long? TryNodeInteger(MpvNative.Node node) => node.Format == MpvNative.FormatInt64
        ? node.Value.Int64 : null;
    private static bool NodeBoolean(MpvNative.Node node) => node.Format switch
    {
        MpvNative.FormatFlag => node.Value.Flag != 0,
        MpvNative.FormatInt64 => node.Value.Int64 != 0,
        _ => false
    };
    private static double? TryNodeNumber(MpvNative.Node node) => node.Format switch
    {
        MpvNative.FormatDouble => node.Value.Double,
        MpvNative.FormatInt64 => node.Value.Int64,
        _ => null
    };

    private void BeginRetire(Session session)
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        lock (sessionsGate) retiring.Add(done.Task);
        _ = Task.Run(async () =>
        {
            try
            {
                await RetireAsync(session).ConfigureAwait(false);
            }
            catch (Exception error)
            {
                if (DebugLog.IsEnabled)
                    DebugLog.Warn(DebugCategories.FilmPlayback, "mpv", "retire.background_failed",
                        new { identity = session.Identity }, error: error);
            }
            finally
            {
                lock (sessionsGate) retiring.Remove(done.Task);
                done.TrySetResult();
            }
        });
    }

    private async Task DrainRetiringAsync()
    {
        while (true)
        {
            Task[] pendingRetires;
            lock (sessionsGate)
            {
                if (retiring.Count == 0) return;
                pendingRetires = retiring.ToArray();
            }
            await Task.WhenAll(pendingRetires).ConfigureAwait(false);
        }
    }

    private async Task RetireAsync(Session session)
    {
        lock (sessionsGate)
        {
            if (session.Closed) return;
            session.Closed = true;
            session.Lifetime.Cancel();
        }
        await CloseAttemptAsync(session);
        lock (sessionsGate)
        {
            sessions.Remove(session);
            session.Wakeup.Dispose();
            session.Lifetime.Dispose();
        }
    }

    private async Task CloseAttemptAsync(Session session)
    {
        lock (sessionsGate)
        {
            session.AttemptLifetime?.Cancel();
            if (session.Handle != 0) MpvNative.mpv_wakeup(session.Handle);
            session.Wakeup.Set();
        }
        if (session.EventTask is not null)
        {
            await session.EventTask;
            session.EventTask = null;
        }
        session.AttemptLifetime?.Dispose();
        session.AttemptLifetime = null;
        if (session.Renderer is not null) { await session.Renderer.DisposeAsync(); session.Renderer = null; }
        if (session.Handle != 0)
        {
            await commands.WaitAsync();
            nint handle;
            try
            {
                lock (sessionsGate)
                {
                    handle = session.Handle;
                    session.Handle = 0;
                }
                if (handle != 0) MpvNative.mpv_set_wakeup_callback(handle, null, 0);
            }
            finally { commands.Release(); }
            if (handle != 0) await Task.Run(() => MpvNative.mpv_terminate_destroy(handle));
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

        if (DebugLog.IsEnabled)
            DebugLog.Error(DebugCategories.FilmPlayback, "mpv", "playback.error",
                new { identity, code, duringUserSeek }, error: error);
        StateChanged?.Invoke(this, EventArgs.Empty);
        Failed?.Invoke(this, new FilmPlaybackFailedEventArgs(code, duringUserSeek));
    }

    private void ClearOutput()
    {
        output = null;
        Interlocked.Exchange(ref fileSizeBytes, 0);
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
        Volatile.Write(ref videoFps, 0);
        currentAddress = null;
        currentDisplayAddress = null;
        StateChanged?.Invoke(this, EventArgs.Empty);
    }

    private object BuildDebugSnapshot()
    {
        lock (sessionsGate)
        {
            return new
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
    }

    public ValueTask DisposeAsync() => new(disposal ??= Task.Run(DisposeCoreAsync));

    private async Task DisposeCoreAsync()
    {
        disposed = true;
        SignalSessions(cancelCurrent: true);
        await operations.WaitAsync();
        try
        {
            await DrainShortVideoRingAsync();
            Session[] owned;
            lock (sessionsGate) owned = sessions.ToArray();
            pending = current = null;
            await Task.WhenAll(owned.Select(RetireAsync));
            await DrainRetiringAsync();
            ClearOutput();
            AttachTargets(null, null, null);
            leaseRegistration?.Dispose();
        }
        finally { operations.Release(); }
    }

    private void ThrowIfDisposed() { if (disposed) throw new PlaybackException(PlaybackError.Disposed); }

    private static PlaybackException Safe(Exception error) =>
        error as PlaybackException ?? new PlaybackException(PlaybackError.CommandFailed, error);
}
