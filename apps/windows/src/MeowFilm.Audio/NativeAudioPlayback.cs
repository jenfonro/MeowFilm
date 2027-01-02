using System.Collections.Concurrent;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;

namespace MeowFilm.Audio;

/// <summary>
/// Off-UI serial audio playback coordinator owning decoder, native WASAPI output,
/// endpoint rebuilds and seamless handoff.
/// </summary>
public sealed partial class NativeAudioPlayback : IAsyncDisposable
{
    private readonly Func<CancellationToken, Task<IDisposable>>? _acquireOutput;
    private readonly AudioEndpointMonitor _endpointMonitor;
    private readonly SemaphoreSlim _serial = new(1, 1);
    private readonly object _reconfigureGate = new();
    private readonly object _authorityGate = new();
    private readonly ConcurrentDictionary<Task, byte> _retiredTasks = new();
    private readonly ConcurrentQueue<Exception> _retiredFailures = new();
    private volatile Func<bool>? _pauseIntent;
    private readonly IDisposable? _leaseRegistration;

    private Session? _session;
    private Session? _prepared;
    private PreparingFlight? _preparing;
    private CancellationTokenSource? _authority;
    private CancellationTokenSource? _activeReconfigureCts;
    private Task? _disposal;

    private volatile bool _disposed;
    private volatile bool _devicePaused;
    private volatile bool _hasMedia;
    private volatile bool _isPlaying;
    private volatile bool _isReconfiguring;
    private volatile bool _isBuffering;
    private volatile string? _identity;
    private volatile string? _lastErrorCode;
    private volatile string _title = "";
    private int _volume = 100;
    private double _basePosition;
    private double _stoppedPosition;
    private double _duration;
    private double _rate = 1.0;

    public NativeAudioPlayback(Func<CancellationToken, Task<IDisposable>>? acquireOutput = null)
    {
        _acquireOutput = acquireOutput;
        _endpointMonitor = new AudioEndpointMonitor();
        _endpointMonitor.DefaultRenderDeviceChanged += id =>
            EnqueueBackground(() => RebuildOutputForDeviceChangeAsync("default_device_changed", id));
        _endpointMonitor.RenderDeviceUnavailable += id =>
            EnqueueBackground(() => RebuildOutputForDeviceChangeAsync("device_unavailable", id));
        _endpointMonitor.RenderDeviceAvailable += id =>
            EnqueueBackground(() => RebuildOutputForDeviceChangeAsync("device_available", id));
        _endpointMonitor.Start();

        if (DebugLog.IsEnabled)
            _leaseRegistration = DebugLeaseRegistry.Register("audio.kernel", BuildDebugSnapshot);
    }

    public string? Identity => _identity;
    public string Title => _title;
    public bool HasMedia => _hasMedia;
    public bool IsPlaying => _isPlaying;
    public bool IsReconfiguring => _isReconfiguring;
    public bool IsClockAdvancing => _isPlaying && !_isReconfiguring && !_isBuffering;
    public bool IsBuffering => _isBuffering;
    public bool CanSeek => Volatile.Read(ref _session)?.Decoder.CanSeek == true;
    public double Rate => Volatile.Read(ref _rate);
    public double BufferedSeconds => Volatile.Read(ref _session)?.Output?.BufferedSeconds ?? 0;
    public long UnderrunCount => Volatile.Read(ref _session)?.Output?.UnderrunCount ?? 0;
    public string? ActiveDeviceId => Volatile.Read(ref _session)?.Output?.ActiveDeviceId;
    public bool PauseRequested => _pauseIntent?.Invoke() == true;
    public double DurationSeconds => Volatile.Read(ref _duration);
    public string? LastErrorCode => _lastErrorCode;
    public AudioStreamInfo? CurrentStreamInfo => Volatile.Read(ref _session)?.Decoder.StreamInfo;

    public double PositionSeconds
    {
        get
        {
            if (_isReconfiguring) return Volatile.Read(ref _stoppedPosition);
            var active = Volatile.Read(ref _session);
            if (active?.Output is { IsFlushIncomplete: false } output)
            {
                double next = Volatile.Read(ref _basePosition) + output.MediaPositionSeconds * Volatile.Read(ref _rate);
                double dur = Volatile.Read(ref _duration);
                return dur > 0 ? Math.Min(dur, next) : next;
            }
            return Volatile.Read(ref _stoppedPosition);
        }
    }

    public int Volume
    {
        get => Volatile.Read(ref _volume);
        set
        {
            ThrowIfDisposed();
            int clamped = Math.Clamp(value, 0, 100);
            if (Interlocked.Exchange(ref _volume, clamped) != clamped)
            {
                if (Volatile.Read(ref _session)?.Output is { } output)
                    output.Volume = clamped;
                RaiseStateChanged();
            }
        }
    }

    public event EventHandler? StateChanged;
    public event EventHandler? Started;
    public event EventHandler? Ended;
    public event EventHandler? Failed;

    public Task OpenAsync(string identity, Uri uri, string title, CancellationToken token = default,
        Func<bool>? shouldStartPaused = null, Action<double>? validateDuration = null) =>
        OpenAsync(identity, uri, title, new Dictionary<string, string>(), token, shouldStartPaused, validateDuration);

    public Task OpenAsync(string identity, Uri uri, string title,
        IReadOnlyDictionary<string, string> headers, CancellationToken token = default,
        Func<bool>? shouldStartPaused = null, Action<double>? validateDuration = null)
    {
        var validated = AudioDecoder.ValidateRequest(uri, headers);
        PreemptInFlight();
        _pauseIntent = shouldStartPaused;
        return RunSerialAsync(() => OpenCoreAsync(
            identity, title, lifetime => AudioDecoder.OpenValidatedAsync(uri, validated, lifetime), token, validateDuration), token);
    }

    public Task OpenReadAsync(string identity, INativeMediaReadLease lease, string title,
        CancellationToken token = default, Func<bool>? shouldStartPaused = null, Action<double>? validateDuration = null)
    {
        if (lease is null) return Task.FromException(new PlaybackException(PlaybackError.InvalidReadLease));
        PreemptInFlight();
        _pauseIntent = shouldStartPaused;
        return RunSerialWithLeaseAsync(lease, lifetime => AudioDecoder.OpenReadAsync(lease, lifetime),
            (open, ct) => OpenCoreAsync(identity, title, open, ct, validateDuration), token);
    }

    public Task PauseAsync()
    {
        _pauseIntent = static () => true;
        return RunSerialAsync(() =>
        {
            ThrowIfDisposed();
            if (!PauseRequested) return Task.CompletedTask;
            _isReconfiguring = false;
            _devicePaused = false;
            if (_session?.Output is { } output)
            {
                output.Pause();
                Volatile.Write(ref _stoppedPosition, PositionSeconds);
            }
            _isPlaying = false;
            _isBuffering = false;
            if (DebugLog.IsEnabled)
                DebugLog.Debug(DebugCategories.MusicPlayback, "audiokernel", "state.paused",
                    new { identity = _identity, title = _title, positionSeconds = Math.Round(PositionSeconds, 3) });
            RaiseStateChanged();
            return Task.CompletedTask;
        });
    }

    public Task ResumeAsync()
    {
        _pauseIntent = static () => false;
        return RunSerialAsync(async () =>
        {
            ThrowIfDisposed();
            if (PauseRequested || _isPlaying) return;
            var target = _session;
            if (target is null)
            {
                RaiseStateChanged();
                return;
            }
            bool configure = target.Output is not { IsHealthy: true };
            await ConfigureAndStartOutputAsync(target, Volatile.Read(ref _stoppedPosition), Volatile.Read(ref _rate),
                target.Lifetime.Token, rewind: target.Decoder.CanSeek, configure: configure,
                markDeviceUnavailable: true).ConfigureAwait(false);
        });
    }

    public async Task SeekAsync(double seconds)
    {
        ThrowIfDisposed();
        if (!double.IsFinite(seconds) || seconds < 0)
            throw new PlaybackException(PlaybackError.InvalidSeek);
        var preempt = new CancellationTokenSource();
        lock (_reconfigureGate)
        {
            _activeReconfigureCts?.Cancel();
            _activeReconfigureCts = preempt;
        }
        try
        {
            await RunSerialAsync(async () =>
            {
                ThrowIfDisposed();
                if (preempt.IsCancellationRequested) return;
                if (_session is not { } current) return;
                double dur = Volatile.Read(ref _duration);
                double clamped = dur > 0 ? Math.Min(seconds, dur) : seconds;
                await ReconfigureAsync(current, clamped, Volatile.Read(ref _rate), preempt.Token, "seek")
                    .ConfigureAwait(false);
            }).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (preempt.IsCancellationRequested) { }
        finally
        {
            lock (_reconfigureGate)
            {
                if (ReferenceEquals(_activeReconfigureCts, preempt)) _activeReconfigureCts = null;
                preempt.Dispose();
            }
        }
    }

    public Task SetRateAsync(string identity, double value, CancellationToken token = default) =>
        RunSerialAsync(async () =>
        {
            ThrowIfDisposed();
            token.ThrowIfCancellationRequested();
            if (!double.IsFinite(value) || value is < 0.5 or > 3)
                throw new PlaybackException(PlaybackError.InvalidRate);
            var target = _session;
            if (target is null || !string.Equals(_identity, identity, StringComparison.Ordinal))
                throw new PlaybackException(PlaybackError.CommandFailed);
            if (Math.Abs(Volatile.Read(ref _rate) - value) > 0.000001)
            {
                await ReconfigureAsync(target, PositionSeconds, value, token, "rate").ConfigureAwait(false);
            }
        }, token);

    public double PreparedHandoffDurationSeconds => Volatile.Read(ref _prepared)?.Decoder.DurationSeconds ?? 0;

    public Task PrepareHandoffAsync(Uri uri, IReadOnlyDictionary<string, string> headers, CancellationToken token)
    {
        var validated = AudioDecoder.ValidateRequest(uri, headers);
        return PrepareCoreAsync(lifetime => AudioDecoder.OpenValidatedAsync(uri, validated, lifetime), token, lease: null);
    }

    public Task PrepareReadHandoffAsync(INativeMediaReadLease lease, CancellationToken token)
    {
        if (lease is null) return Task.FromException(new PlaybackException(PlaybackError.InvalidReadLease));
        return PrepareCoreAsync(lifetime => AudioDecoder.OpenReadAsync(lease, lifetime), token, lease);
    }

    public Task CommitHandoffAsync(Action committed, CancellationToken token, Func<Action, Task> commitOnOwner) => RunSerialAsync(async () =>
    {
        ThrowIfDisposed();
        token.ThrowIfCancellationRequested();
        var candidate = _prepared ?? throw new PlaybackException(PlaybackError.CommandFailed);
        if (candidate.RequestCancellation != token) throw new OperationCanceledException(token);
        candidate.Lifetime.Token.ThrowIfCancellationRequested();

        var donor = _session;
        double handoffPosition = donor is null ? Volatile.Read(ref _stoppedPosition) : PositionSeconds;
        if (handoffPosition > 0 && !candidate.Decoder.CanSeek)
            throw new PlaybackException(PlaybackError.NotSeekable);

        bool starting = false;
        try
        {
            await ConfigureAndStartOutputAsync(candidate, handoffPosition, Volatile.Read(ref _rate),
                candidate.Lifetime.Token, rewind: handoffPosition > 0, configured: () =>
                {
                    candidate.Preparation.Dispose();
                    token.ThrowIfCancellationRequested();
                    candidate.Lifetime.Token.ThrowIfCancellationRequested();
                    // Candidate is ready: atomically stop donor output, swap active session, retire donor to background, and start new output.
                    donor?.Output?.StopImmediate();
                    _isPlaying = false;
                    _isBuffering = false;
                    _prepared = null;
                    candidate.RequestCancellation = CancellationToken.None;
                    _session = candidate;
                    _devicePaused = false;
                    AttachSession(candidate);
                    candidate.Started = true;
                    committed();

                    if (donor is not null) RetireToBackground(donor);

                    starting = true;
                    candidate.Lifetime.Token.ThrowIfCancellationRequested();
                    Volatile.Write(ref _duration, candidate.Decoder.DurationSeconds);
                    Volatile.Write(ref _basePosition, candidate.BasePosition);
                    Volatile.Write(ref _stoppedPosition, candidate.BasePosition);
                    _hasMedia = true;
                    _lastErrorCode = null;
                    if (DebugLog.IsEnabled)
                        DebugLog.Info(DebugCategories.MusicPlayback, "audiokernel", "handoff.commit",
                            new
                            {
                                handoffPositionSeconds = Math.Round(handoffPosition, 3),
                                actualPositionSeconds = Math.Round(candidate.BasePosition, 3),
                                inputKind = candidate.Decoder.InputKind
                            });
                }, commitOnOwner: commitOnOwner).ConfigureAwait(false);
        }
        catch (Exception error)
        {
            if (!starting) throw;
            if (ReferenceEquals(_session, candidate)) await RetireSessionAsync().ConfigureAwait(false);
            if (!_disposed && error is not OperationCanceledException &&
                !token.IsCancellationRequested && _authority?.IsCancellationRequested == false)
                PublishFailure(error);
            throw;
        }
    }, token);

    public async Task DiscardHandoffAsync(CancellationToken owner)
    {
        Task? pendingPreparing = null;
        await RunSerialAsync(() =>
        {
            if (_preparing?.RequestCancellation == owner)
                pendingPreparing = CancelPreparingCore();
            return _prepared?.RequestCancellation == owner ? DiscardPreparedCoreAsync() : Task.CompletedTask;
        }).ConfigureAwait(false);
        if (pendingPreparing is not null)
            await pendingPreparing.ConfigureAwait(false);
    }

    public async Task StopAsync()
    {
        PreemptInFlight();
        _pauseIntent = null;
        if (_disposed)
        {
            if (_disposal is { } pending) await pending.ConfigureAwait(false);
            return;
        }
        try { await RunSerialAsync(StopCoreAsync).ConfigureAwait(false); }
        catch (PlaybackException error) when (error.Code == PlaybackError.Disposed)
        {
            if (_disposal is { } pending) await pending.ConfigureAwait(false);
        }
    }

    private void PreemptInFlight()
    {
        CancelAuthority();
        Volatile.Read(ref _preparing)?.Cancel();
        lock (_reconfigureGate) _activeReconfigureCts?.Cancel();
        Volatile.Read(ref _session)?.Decoder.Cancel();
    }

    private void CancelAuthority()
    {
        lock (_authorityGate) _authority?.Cancel();
    }

    public void StopImmediateForProcessExit()
    {
        _disposed = true;
        _isPlaying = false;
        _isReconfiguring = false;
        _isBuffering = false;

        CancelAuthority();
        Volatile.Read(ref _preparing)?.Cancel();
        Volatile.Read(ref _prepared)?.Decoder.Cancel();
        var active = Volatile.Read(ref _session);
        if (active is not null)
        {
            active.Lifetime.Cancel();
            active.Decoder.Cancel();
            active.Output?.StopImmediate();
        }
    }

    public ValueTask DisposeAsync() => new(_disposal ??= DisposeCoreAsync());

    private async Task OpenCoreAsync(string mediaIdentity, string mediaTitle,
        Func<CancellationToken, Task<AudioDecoder>> open, CancellationToken token,
        Action<double>? validateDuration)
    {
        ThrowIfDisposed();
        if (string.IsNullOrWhiteSpace(mediaIdentity) || mediaTitle is null)
            throw new PlaybackException(PlaybackError.InvalidRequest);
        token.ThrowIfCancellationRequested();
        _devicePaused = false;

        RevokeAuthority();
        lock (_authorityGate) _authority = CancellationTokenSource.CreateLinkedTokenSource(token);
        Volatile.Write(ref _basePosition, 0);
        Volatile.Write(ref _stoppedPosition, 0);

        var lifetime = CancellationTokenSource.CreateLinkedTokenSource(_authority!.Token);
        Session? candidate = null;
        bool lifetimeTransferred = false;

        _identity = mediaIdentity;
        _title = mediaTitle;
        _lastErrorCode = null;
        _hasMedia = false;
        _isPlaying = false;
        _isBuffering = false;
        RaiseStateChanged();

        await DiscardPreparedCoreAsync().ConfigureAwait(false);
        await RetireSessionAsync().ConfigureAwait(false);
        await DrainRetiredAsync().ConfigureAwait(false);

        try
        {
            lifetime.Token.ThrowIfCancellationRequested();
            candidate = new Session(await open(lifetime.Token).ConfigureAwait(false), lifetime, token);
            lifetimeTransferred = true;
            candidate.BasePosition = 0;
            try
            {
                validateDuration?.Invoke(candidate.Decoder.DurationSeconds);
                await ConfigureAndStartOutputAsync(candidate, candidate.BasePosition, Volatile.Read(ref _rate), lifetime.Token,
                    configured: () =>
                    {
                        lifetime.Token.ThrowIfCancellationRequested();
                        _session = candidate;
                        AttachSession(candidate);
                        Volatile.Write(ref _duration, candidate.Decoder.DurationSeconds);
                        Volatile.Write(ref _basePosition, candidate.BasePosition);
                        Volatile.Write(ref _stoppedPosition, candidate.BasePosition);
                        _hasMedia = true;

                        if (DebugLog.IsEnabled)
                            DebugLog.Info(DebugCategories.MusicPlayback, "audiokernel", "open.ok",
                                new
                                {
                                    identity = _identity,
                                    title = _title,
                                    inputKind = candidate.Decoder.InputKind,
                                    canSeek = candidate.Decoder.CanSeek,
                                    durationSeconds = Math.Round(_duration, 3),
                                    basePositionSeconds = Math.Round(candidate.BasePosition, 3),
                                    rate = _rate,
                                    deviceId = candidate.Output?.ActiveDeviceId
                                });
                    },
                    start: true).ConfigureAwait(false);
                candidate = null;
            }
            catch
            {
                if (ReferenceEquals(_session, candidate))
                {
                    await RetireSessionAsync().ConfigureAwait(false);
                    candidate = null;
                }
                throw;
            }
        }
        catch (Exception)
        {
            if (candidate is not null)
                await ReleaseOwnedAsync(candidate).ConfigureAwait(false);
            else if (!lifetimeTransferred)
            {
                lifetime.Cancel();
                lifetime.Dispose();
            }

            if (!_disposed)
            {
                RevokeAuthority();
                _identity = null;
                RaiseStateChanged();
            }
            throw;
        }
    }

    private async Task PrepareCoreAsync(Func<CancellationToken, Task<AudioDecoder>> open, CancellationToken token,
        INativeMediaReadLease? lease)
    {
        bool leaseTransferred = false;
        PreparingFlight? flight = null;
        AudioDecoder? decoder = null;
        Session? candidate = null;
        CancellationTokenRegistration transferredPreparation = default;
        bool mounted = false;

        try
        {
            ThrowIfDisposed();
            token.ThrowIfCancellationRequested();

            // Phase 1: short _serial critical section to validate authority, preempt old prepare/prepared, and register flight.
            await _serial.WaitAsync(token).ConfigureAwait(false);
            try
            {
                ThrowIfDisposed();
                token.ThrowIfCancellationRequested();
                if (lease is { Revoked.IsCancellationRequested: true })
                    throw new PlaybackException(PlaybackError.ReadRevoked);

                CancellationTokenSource? lifetime = null;
                lock (_authorityGate)
                {
                    if (!_disposed && _identity is not null && _authority is { IsCancellationRequested: false })
                        lifetime = CancellationTokenSource.CreateLinkedTokenSource(_authority.Token);
                }
                if (lifetime is null)
                    throw new PlaybackException(PlaybackError.CommandFailed);

                _ = CancelPreparingCore();
                if (_prepared is { } prevPrepared)
                {
                    _prepared = null;
                    prevPrepared.Lifetime.Cancel();
                    prevPrepared.Decoder.Cancel();
                    RetireToBackground(prevPrepared);
                }

                flight = new PreparingFlight(lifetime, token);
                Volatile.Write(ref _preparing, flight);
                _retiredTasks.TryAdd(flight.Completion.Task, 0);
            }
            finally
            {
                _serial.Release();
            }

            // Phase 2: execute open() outside _serial so Pause/Resume/Seek/SetRate/device rebuild are never blocked.
            flight.Lifetime.Token.ThrowIfCancellationRequested();
            leaseTransferred = true;
            decoder = await open(flight.Lifetime.Token).ConfigureAwait(false);

            // Phase 3: short _serial critical section with flight.Lifetime.Token to prevent deadlock with DrainRetiredAsync.
            await _serial.WaitAsync(flight.Lifetime.Token).ConfigureAwait(false);
            try
            {
                if (_disposed)
                    throw new PlaybackException(PlaybackError.Disposed);
                if (!ReferenceEquals(_preparing, flight) || flight.IsCancelled || token.IsCancellationRequested)
                    throw new OperationCanceledException(token);
                if (!flight.TryMarkOwnedBySession(out transferredPreparation))
                    throw new OperationCanceledException(token);

                candidate = new Session(decoder, flight.Lifetime, token);
                decoder = null;
                candidate.Preparation = token.Register(candidate.Lifetime.Cancel);
                if (token.IsCancellationRequested || candidate.Lifetime.IsCancellationRequested)
                {
                    Volatile.Write(ref _preparing, null);
                    throw new OperationCanceledException(token);
                }

                _prepared = candidate;
                Volatile.Write(ref _preparing, null);
                candidate = null;
                mounted = true;
            }
            finally
            {
                _serial.Release();
            }
        }
        finally
        {
            try
            {
                transferredPreparation.Dispose();
                if (!mounted)
                {
                    try
                    {
                        if (candidate is not null)
                            await ReleaseOwnedAsync(candidate).ConfigureAwait(false);
                        else if (decoder is not null)
                            await Task.Run(decoder.Dispose).ConfigureAwait(false);
                    }
                    finally
                    {
                        if (flight is not null)
                        {
                            Interlocked.CompareExchange(ref _preparing, null, flight);
                            flight.DisposeUnowned();
                        }
                        if (lease is not null && !leaseTransferred)
                            await lease.DisposeAsync().ConfigureAwait(false);
                    }
                }
            }
            finally
            {
                if (flight is not null)
                {
                    _retiredTasks.TryRemove(flight.Completion.Task, out _);
                    flight.Completion.TrySetResult();
                }
            }
        }
    }

    private async Task ReconfigureAsync(Session target, double seconds, double requestedRate,
        CancellationToken token, string reason)
    {
        if (!target.Decoder.CanSeek)
            throw new PlaybackException(PlaybackError.NotSeekable);
        using var operation = CancellationTokenSource.CreateLinkedTokenSource(token, target.Lifetime.Token);
        bool wasPlaying = _isPlaying && !PauseRequested;
        try
        {
            operation.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(target, _session))
                throw new PlaybackException(PlaybackError.CommandFailed);

            double holdPosition = reason == "seek" ? seconds : PositionSeconds;
            _isReconfiguring = wasPlaying;
            Volatile.Write(ref _stoppedPosition, holdPosition);
            _isBuffering = false;
            RaiseStateChanged();

            await ConfigureAndStartOutputAsync(target, seconds, requestedRate, operation.Token, rewind: true,
                configured: () =>
                {
                    operation.Token.ThrowIfCancellationRequested();
                    Volatile.Write(ref _rate, requestedRate);
                    Volatile.Write(ref _basePosition, target.BasePosition);
                    Volatile.Write(ref _stoppedPosition, target.BasePosition);

                    if (DebugLog.IsEnabled)
                        DebugLog.Debug(DebugCategories.MusicPlayback, "audiokernel", reason,
                            new { requestedSeconds = Math.Round(seconds, 3), actualSeconds = Math.Round(target.BasePosition, 3), rate = _rate });
                }, markDeviceUnavailable: true).ConfigureAwait(false);
        }
        catch (PlaybackException error) when (error.Code == PlaybackError.AudioDeviceUnavailable && !_disposed) { throw; }
        catch (Exception error)
        {
            if (!_disposed && error is not OperationCanceledException)
            {
                await RetireSessionAsync().ConfigureAwait(false);
                if (!_disposed) PublishFailure(error);
            }
            throw;
        }
        finally
        {
            _isReconfiguring = false;
            if (_session?.Output is not { IsHealthy: true } || PauseRequested) _isPlaying = false;
            RaiseStateChanged();
        }
    }

    private async Task ConfigureAndStartOutputAsync(Session target, double seconds, double requestedRate,
        CancellationToken token, bool rewind = false, Action? configured = null, bool configure = true,
        bool start = true, bool markDeviceUnavailable = false, Func<Action, Task>? commitOnOwner = null,
        bool forceRebuild = false)
    {
        try
        {
            token.ThrowIfCancellationRequested();
            if (configure)
            {
                await ConfigureOutputAsync(target, seconds, requestedRate, token, rewind, forceRebuild).ConfigureAwait(false);
                token.ThrowIfCancellationRequested();
                if (configured is null && (_disposed || !ReferenceEquals(target, _session))) return;
                if (ReferenceEquals(target, _session))
                {
                    _devicePaused = false;
                    if (_lastErrorCode == PlaybackError.AudioDeviceUnavailable) _lastErrorCode = null;
                }
            }
            if (commitOnOwner is not null) await commitOnOwner(configured!).ConfigureAwait(false);
            else configured?.Invoke();
            if (start) await StartOutputAsync(target, token).ConfigureAwait(false);
            else RaiseStateChanged();
            if (PauseRequested || _isPlaying && ReferenceEquals(target, _session) && target.Output is not null)
            { _isReconfiguring = false; RaiseStateChanged(); }
        }
        catch (PlaybackException error) when (markDeviceUnavailable && error.Code == PlaybackError.AudioDeviceUnavailable &&
            ReferenceEquals(target, _session) && !_disposed)
        {
            _isReconfiguring = false;
            _isPlaying = false;
            _devicePaused = !PauseRequested;
            _lastErrorCode = PlaybackError.AudioDeviceUnavailable;
            RaiseStateChanged();
            throw;
        }
    }

    private async Task ConfigureOutputAsync(Session target, double seconds, double requestedRate,
        CancellationToken token, bool rewind = false, bool forceRebuild = false)
    {
        bool shouldSeek = rewind || (target.Output is not null && target.Decoder.CanSeek) ||
            (seconds > 0 && target.Decoder.CanSeek);

        if (!forceRebuild && target.Output is { IsHealthy: true } reusable)
        {
            try
            {
                double reusedPosition = await reusable.FlushAndReconfigureAsync(() =>
                {
                    if (shouldSeek || requestedRate != target.Decoder.Rate)
                    {
                        double resolved = target.Decoder.Reconfigure(requestedRate, shouldSeek ? seconds : null, token);
                        return shouldSeek ? resolved : seconds;
                    }
                    return seconds;
                }, token).ConfigureAwait(false);

                token.ThrowIfCancellationRequested();
                target.BasePosition = reusedPosition;
                if (ReferenceEquals(_session, target))
                {
                    Volatile.Write(ref _basePosition, reusedPosition);
                    Volatile.Write(ref _stoppedPosition, reusedPosition);
                }
                reusable.Volume = Volatile.Read(ref _volume);
                return;
            }
            catch (PlaybackException error) when (error.Code is PlaybackError.AudioDeviceUnavailable or PlaybackError.PlaybackFailed or PlaybackError.Disposed)
            {
                if (DebugLog.IsEnabled)
                    DebugLog.Warn(DebugCategories.MusicPlayback, "audiokernel", "output.flush_fallback_rebuild",
                        new { code = error.Code, seconds = Math.Round(seconds, 3), rate = requestedRate });
            }
        }

        if (target.Output is { } old)
        {
            target.Output = null;
            old.Pause();
            await old.DisposeAsync().ConfigureAwait(false);
        }

        double actualPosition = seconds;
        if (shouldSeek || requestedRate != target.Decoder.Rate)
        {
            await Task.Run(() =>
            {
                token.ThrowIfCancellationRequested();
                double resolved = target.Decoder.Reconfigure(requestedRate, shouldSeek ? seconds : null, token);
                if (shouldSeek) actualPosition = resolved;
            }, token).ConfigureAwait(false);
        }

        token.ThrowIfCancellationRequested();
        target.BasePosition = actualPosition;
        if (ReferenceEquals(_session, target))
        {
            Volatile.Write(ref _basePosition, actualPosition);
            Volatile.Write(ref _stoppedPosition, actualPosition);
        }
        var output = new AudioOutputSession(target.Decoder);
        target.Output = output;
        output.Stopped += error => EnqueueBackground(() => FinishSessionAsync(target, output, error));
        output.DeviceInvalidated += deviceId =>
            EnqueueBackground(() => RebuildOutputForDeviceChangeAsync("output_invalidated", deviceId));
        output.BufferingChanged += state =>
        {
            if (ReferenceEquals(_session, target) && ReferenceEquals(target.Output, output))
            {
                bool next = state && _isPlaying && !_isReconfiguring;
                if (_isBuffering != next)
                {
                    _isBuffering = next;
                    if (DebugLog.IsEnabled)
                        DebugLog.Debug(DebugCategories.MusicPlayback, "audiokernel", "state.buffering",
                            new { buffering = _isBuffering, bufferedSeconds = Math.Round(output.BufferedSeconds, 3), underrunCount = output.UnderrunCount });
                    RaiseStateChanged();
                }
            }
        };

        try
        {
            await output.PrepareAsync(token).ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            target.BasePosition = actualPosition;
            if (ReferenceEquals(_session, target))
            {
                Volatile.Write(ref _basePosition, actualPosition);
                Volatile.Write(ref _stoppedPosition, actualPosition);
            }
            output.Volume = Volatile.Read(ref _volume);
        }
        catch
        {
            target.Output = null;
            await output.DisposeAsync().ConfigureAwait(false);
            throw;
        }
    }

    private async Task StartOutputAsync(Session target, CancellationToken token)
    {
        if (PauseRequested)
        {
            RaiseStateChanged();
            return;
        }

        var output = target.Output ?? throw new PlaybackException(PlaybackError.NativeUnavailable);
        IDisposable? admission = null;
        if (_acquireOutput is not null)
        {
            admission = await _acquireOutput(token).ConfigureAwait(false);
        }

        using (admission)
        {
            token.ThrowIfCancellationRequested();
            target.Lifetime.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(_session, target) || !ReferenceEquals(target.Output, output))
                return;
            if (PauseRequested) return;

            target.Decoder.CheckAvailable();
            await output.PlayAsync(token).ConfigureAwait(false);
            if (!ReferenceEquals(_session, target) || !ReferenceEquals(target.Output, output))
                return;

            _isPlaying = true;
            _isBuffering = output.IsBuffering;
            if (DebugLog.IsEnabled)
                DebugLog.Info(DebugCategories.MusicPlayback, "audiokernel", "state.playing",
                    new
                    {
                        identity = _identity,
                        title = _title,
                        positionSeconds = Math.Round(PositionSeconds, 3),
                        durationSeconds = Math.Round(_duration, 3),
                        rate = _rate,
                        deviceId = output.ActiveDeviceId
                    });
            RaiseStateChanged();
            if (!target.Started)
            {
                target.Started = true;
                Started?.Invoke(this, EventArgs.Empty);
            }
        }
    }

    private async Task RebuildOutputForDeviceChangeAsync(string reason, string? deviceId)
    {
        if (_disposed || _session is not { } target || target.Lifetime.IsCancellationRequested)
            return;

        string? activeId = target.Output?.ActiveDeviceId;
        if (reason == "device_available" && !_devicePaused) return;
        if (reason == "device_unavailable")
        {
            if (target.Output is null) return;
            if (activeId is not null && deviceId is not null &&
                !string.Equals(activeId, deviceId, StringComparison.OrdinalIgnoreCase))
                return;
        }
        if (reason == "default_device_changed" && !_devicePaused &&
            activeId is not null && deviceId is not null &&
            string.Equals(activeId, deviceId, StringComparison.OrdinalIgnoreCase))
            return;

        double resumePos = PositionSeconds;
        Volatile.Write(ref _stoppedPosition, resumePos);
        bool shouldResume = (_isPlaying || _devicePaused) && !PauseRequested;
        if (DebugLog.IsEnabled)
            DebugLog.Info(DebugCategories.MusicPlayback, "audiokernel", "device.rebuild.start",
                new { reason, deviceId, positionSeconds = Math.Round(resumePos, 3), shouldResume });

        _isPlaying = false;
        _isBuffering = false;
        RaiseStateChanged();

        try
        {
            await ConfigureAndStartOutputAsync(target, resumePos, Volatile.Read(ref _rate),
                target.Lifetime.Token, rewind: target.Decoder.CanSeek, start: shouldResume, forceRebuild: true).ConfigureAwait(false);
            if (_disposed || !ReferenceEquals(_session, target)) return;

            if (DebugLog.IsEnabled)
                DebugLog.Info(DebugCategories.MusicPlayback, "audiokernel", "device.rebuild.ok",
                    new
                    {
                        reason,
                        activeDeviceId = target.Output?.ActiveDeviceId,
                        positionSeconds = Math.Round(PositionSeconds, 3),
                        resumed = shouldResume && _isPlaying
                    });
        }
        catch (PlaybackException ex) when (ex.Code == PlaybackError.AudioDeviceUnavailable)
        {
            _isReconfiguring = false;
            _devicePaused = shouldResume;
            _isPlaying = false;
            _isBuffering = false;
            _lastErrorCode = PlaybackError.AudioDeviceUnavailable;
            if (DebugLog.IsEnabled)
                DebugLog.Warn(DebugCategories.MusicPlayback, "audiokernel", "device.unavailable",
                    new { reason, deviceId, positionSeconds = Math.Round(resumePos, 3) });
            RaiseStateChanged();
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (!_disposed)
            {
                await RetireSessionAsync().ConfigureAwait(false);
                if (!_disposed) PublishFailure(error);
            }
        }
    }

    private void AttachSession(Session target)
    {
        target.Cancellation = target.Lifetime.Token.Register(() =>
            EnqueueBackground(() => ReferenceEquals(_session, target) ? StopCoreAsync() : Task.CompletedTask));
        target.Revocation = target.Decoder.Revoked.Register(() =>
            EnqueueBackground(() => FinishSessionAsync(target, target.Output, new PlaybackException(PlaybackError.ReadRevoked))));
    }

    private async Task FinishSessionAsync(Session target, AudioOutputSession? output, Exception? error)
    {
        if (!ReferenceEquals(_session, target) || target.Lifetime.IsCancellationRequested ||
            !ReferenceEquals(target.Output, output))
            return;

        Volatile.Write(ref _stoppedPosition, PositionSeconds);
        bool ended = error is null && output?.IsDrained == true;
        var ownerCancellation = _authority?.Token ?? default;
        await RetireSessionAsync().ConfigureAwait(false);
        if (_disposed) return;

        bool cancelled = ownerCancellation.IsCancellationRequested || target.RequestCancellation.IsCancellationRequested;
        if (cancelled)
        {
            await StopCoreAsync().ConfigureAwait(false);
            return;
        }

        if (ended)
        {
            double dur = Volatile.Read(ref _duration);
            if (dur > 0) Volatile.Write(ref _stoppedPosition, dur);
            if (DebugLog.IsEnabled)
                DebugLog.Info(DebugCategories.MusicPlayback, "audiokernel", "state.ended",
                    new { identity = _identity, title = _title, positionSeconds = Math.Round(PositionSeconds, 3) });
            RaiseStateChanged();
            Ended?.Invoke(this, EventArgs.Empty);
        }
        else
        {
            PublishFailure(error ?? new PlaybackException(PlaybackError.PlaybackFailed));
        }
    }

    private void PublishFailure(Exception error)
    {
        _isPlaying = false;
        _isBuffering = false;
        _hasMedia = false;
        _lastErrorCode = error is PlaybackException known ? known.Code : PlaybackError.OpenFailed;
        if (DebugLog.IsEnabled)
            DebugLog.Error(DebugCategories.MusicPlayback, "audiokernel", "playback.error",
                new { identity = _identity, title = _title, code = _lastErrorCode }, error: error);
        if (_lastErrorCode == PlaybackError.ReadRevoked) _ = RetireSessionAsync();
        RaiseStateChanged();
        Failed?.Invoke(this, EventArgs.Empty);
    }

    private Task? CancelPreparingCore()
    {
        var old = Interlocked.Exchange(ref _preparing, null);
        if (old is null) return null;
        old.Cancel();
        return old.Completion.Task;
    }

    private async Task DiscardPreparedCoreAsync()
    {
        _ = CancelPreparingCore();
        var old = _prepared;
        _prepared = null;
        if (old is null) return;
        old.Lifetime.Cancel();
        old.Decoder.Cancel();
        await ReleaseOwnedAsync(old).ConfigureAwait(false);
    }

    private async Task StopCoreAsync()
    {
        _isReconfiguring = false;
        if (_disposed) return;
        _devicePaused = false;
        RevokeAuthority();

        await DiscardPreparedCoreAsync().ConfigureAwait(false);
        await RetireSessionAsync().ConfigureAwait(false);
        await DrainRetiredAsync().ConfigureAwait(false);
        if (!_disposed)
        {
            _identity = null;
            _title = "";
            Volatile.Write(ref _basePosition, 0);
            Volatile.Write(ref _stoppedPosition, 0);
            Volatile.Write(ref _duration, 0);
            if (DebugLog.IsEnabled)
                DebugLog.Debug(DebugCategories.MusicPlayback, "audiokernel", "state.stopped");
            RaiseStateChanged();
        }
    }

    private async Task RetireSessionAsync()
    {
        _isReconfiguring = false;
        var old = _session;
        _session = null;
        _isPlaying = false;
        _isBuffering = false;
        _hasMedia = false;
        if (old is not null) await ReleaseOwnedAsync(old).ConfigureAwait(false);
    }

    private void RetireToBackground(Session owned)
    {
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _retiredTasks.TryAdd(completion.Task, 0);
        _ = Task.Run(async () =>
        {
            try
            {
                await ReleaseOwnedAsync(owned).ConfigureAwait(false);
                _retiredTasks.TryRemove(completion.Task, out _);
            }
            catch (Exception error) { _retiredFailures.Enqueue(error); }
            finally { completion.TrySetResult(); }
        });
    }

    private async Task DrainRetiredAsync()
    {
        var tasks = _retiredTasks.Keys.ToArray();
        await Task.WhenAll(tasks).ConfigureAwait(false);
        foreach (var task in tasks) _retiredTasks.TryRemove(task, out _);
        var failures = new List<Exception>();
        while (_retiredFailures.TryDequeue(out var error)) failures.Add(error);
        if (failures.Count > 0) throw new AggregateException(failures);
    }

    private static async Task ReleaseOwnedAsync(Session owned)
    {
        try
        {
            await owned.DisposeAsync().ConfigureAwait(false);
        }
        catch (Exception error)
        {
            if (DebugLog.IsEnabled)
                DebugLog.Error(DebugCategories.MusicPlayback, "audiokernel", "release.failed", error: error);
            throw new PlaybackException(PlaybackError.ReleaseFailed, error);
        }
    }

    private void RevokeAuthority()
    {
        lock (_authorityGate)
        {
            var old = _authority;
            _authority = null;
            old?.Cancel();
            old?.Dispose();
        }
    }

    private async Task DisposeCoreAsync()
    {
        _leaseRegistration?.Dispose();
        _disposed = true;
        _endpointMonitor.Dispose();
        RevokeAuthority();

        await _serial.WaitAsync().ConfigureAwait(false);
        try
        {
            await DiscardPreparedCoreAsync().ConfigureAwait(false);
            await RetireSessionAsync().ConfigureAwait(false);
            await DrainRetiredAsync().ConfigureAwait(false);
        }
        finally
        {
            _serial.Release();
        }
    }

    private void EnqueueBackground(Func<Task> operation)
    {
        if (_disposed) return;
        _ = Task.Run(async () =>
        {
            try
            {
                await RunSerialAsync(operation).ConfigureAwait(false);
            }
            catch (Exception error)
            {
                if (!_disposed && error is not OperationCanceledException)
                    PublishFailure(error);
            }
        });
    }

    private async Task RunSerialAsync(Func<Task> operation, CancellationToken token = default)
    {
        ThrowIfDisposed();
        token.ThrowIfCancellationRequested();
        await _serial.WaitAsync(token).ConfigureAwait(false);
        try
        {
            ThrowIfDisposed();
            await operation().ConfigureAwait(false);
        }
        finally
        {
            _serial.Release();
        }
    }

    private async Task RunSerialWithLeaseAsync(INativeMediaReadLease lease,
        Func<CancellationToken, Task<AudioDecoder>> openFactory,
        Func<Func<CancellationToken, Task<AudioDecoder>>, CancellationToken, Task> operation,
        CancellationToken token)
    {
        bool transferred = false;
        try
        {
            await RunSerialAsync(async () =>
            {
                if (lease.Revoked.IsCancellationRequested)
                    throw new PlaybackException(PlaybackError.ReadRevoked);
                await operation(lifetime =>
                {
                    transferred = true;
                    return openFactory(lifetime);
                }, token).ConfigureAwait(false);
            }, token).ConfigureAwait(false);
        }
        finally
        {
            if (!transferred)
                await lease.DisposeAsync().ConfigureAwait(false);
        }
    }

    private void ThrowIfDisposed()
    {
        if (_disposed) throw new PlaybackException(PlaybackError.Disposed);
    }

    private void RaiseStateChanged() => StateChanged?.Invoke(this, EventArgs.Empty);

    private object? BuildDebugSnapshot()
    {
        var active = Volatile.Read(ref _session);
        var output = active?.Output;
        return new
        {
            HasMedia = _hasMedia,
            IsPlaying = _isPlaying,
            IsBuffering = _isBuffering,
            PauseRequested,
            DevicePaused = _devicePaused,
            CanSeek = active?.Decoder.CanSeek == true,
            Rate = Volatile.Read(ref _rate),
            InputKind = active?.Decoder.InputKind,
            DeviceId = output?.ActiveDeviceId,
            Identity = _identity,
            Title = _title,
            PositionSeconds = Math.Round(PositionSeconds, 3),
            DurationSeconds = Math.Round(Volatile.Read(ref _duration), 3),
            BufferedSeconds = Math.Round(output?.BufferedSeconds ?? 0, 3),
            UnderrunCount = output?.UnderrunCount ?? 0,
            LastUnderrunUnixMs = output?.LastUnderrunUnixMs ?? 0,
            Volume = Volatile.Read(ref _volume),
            LastErrorCode = _lastErrorCode,
            HasPrepared = Volatile.Read(ref _prepared) is not null,
            HasPreparing = Volatile.Read(ref _preparing) is not null,
            Disposed = _disposed
        };
    }

    private sealed class PreparingFlight
    {
        private readonly object _gate = new();
        private CancellationTokenRegistration _preparation;
        private bool _cancelled;
        private bool _lifetimeDisposed;
        private bool _ownedBySession;

        internal PreparingFlight(CancellationTokenSource lifetime, CancellationToken requestCancellation)
        {
            Lifetime = lifetime;
            RequestCancellation = requestCancellation;
            _preparation = requestCancellation.Register(Cancel);
        }

        internal CancellationTokenSource Lifetime { get; }
        internal CancellationToken RequestCancellation { get; }
        internal TaskCompletionSource Completion { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        internal bool IsCancelled
        {
            get { lock (_gate) return _cancelled; }
        }

        internal void Cancel()
        {
            lock (_gate)
            {
                _cancelled = true;
                if (_ownedBySession || _lifetimeDisposed) return;
                try { Lifetime.Cancel(); }
                catch (ObjectDisposedException) { }
            }
        }

        internal bool TryMarkOwnedBySession(out CancellationTokenRegistration preparation)
        {
            lock (_gate)
            {
                if (_cancelled || _lifetimeDisposed || _ownedBySession)
                {
                    preparation = default;
                    return false;
                }
                _ownedBySession = true;
                preparation = _preparation;
                _preparation = default;
                return true;
            }
        }

        internal void DisposeUnowned()
        {
            CancellationTokenRegistration preparation;
            lock (_gate)
            {
                if (_ownedBySession) return;
                _cancelled = true;
                preparation = _preparation;
                _preparation = default;
            }
            preparation.Dispose();
            lock (_gate)
            {
                if (_ownedBySession || _lifetimeDisposed) return;
                _lifetimeDisposed = true;
                try { Lifetime.Cancel(); }
                catch (ObjectDisposedException) { }
                Lifetime.Dispose();
            }
        }
    }

    private sealed class Session(AudioDecoder decoder, CancellationTokenSource lifetime,
        CancellationToken requestCancellation) : IAsyncDisposable
    {
        internal AudioDecoder Decoder { get; } = decoder;
        internal CancellationTokenSource Lifetime { get; } = lifetime;
        internal CancellationToken RequestCancellation { get; set; } = requestCancellation;
        internal AudioOutputSession? Output;
        internal CancellationTokenRegistration Preparation, Cancellation, Revocation;
        internal double BasePosition;
        internal bool Started;
        private Task? _release;

        public ValueTask DisposeAsync() => new(_release ??= ReleaseAsync());

        private async Task ReleaseAsync()
        {
            Preparation.Dispose();
            Cancellation.Dispose();
            Revocation.Dispose();
            Lifetime.Cancel();
            Decoder.Cancel();
            try
            {
                if (Output is not null) await Output.DisposeAsync().ConfigureAwait(false);
            }
            finally
            {
                try { await Task.Run(Decoder.Dispose).ConfigureAwait(false); }
                finally { Lifetime.Dispose(); }
            }
        }
    }
}
