using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;

namespace MeowFilm.Audio;

public sealed record AudioPlaybackRate(string Identity, double RequestedRate);

/// <summary>A single-use, in-memory capability; stop, replacement and authorization cancellation revoke it.</summary>
public sealed class NativePlaybackContinuation
{
    internal NativePlaybackContinuation(object ownerToken, string identity, double position, CancellationToken revoked)
    {
        OwnerToken = ownerToken;
        Identity = identity;
        PositionSeconds = position;
        Revoked = revoked;
    }

    internal object OwnerToken { get; }
    public string Identity { get; }
    public double PositionSeconds { get; }
    public CancellationToken Revoked { get; }
    internal bool Used;
}

/// <summary>
/// Off-UI serial audio playback coordinator owning decoder, native WASAPI output,
/// endpoint rebuilds and seamless handoff.
/// </summary>
public sealed class NativeAudioPlayback : IAsyncDisposable
{
    private readonly Func<CancellationToken, Task<IDisposable>>? _acquireOutput;
    private readonly AudioEndpointMonitor _endpointMonitor;
    private readonly SemaphoreSlim _serial = new(1, 1);
    private readonly List<Task> _retiredSessions = [];
    private readonly IDisposable? _leaseRegistration;

    private Session? _session;
    private Session? _prepared;
    private CancellationTokenSource? _authority;
    private CancellationTokenSource? _openingCts;
    private NativePlaybackContinuation? _continuation;
    private Task? _disposal;

    private volatile bool _disposed;
    private volatile bool _pauseRequested;
    private volatile bool _devicePaused;
    private volatile bool _recoverable;
    private volatile bool _hasMedia;
    private volatile bool _isPlaying;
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
    public bool IsBuffering => _isBuffering;
    public bool CanSeek => Volatile.Read(ref _session)?.Decoder.CanSeek == true;
    public double Rate => Volatile.Read(ref _rate);
    public double BufferedSeconds => Volatile.Read(ref _session)?.Output?.BufferedSeconds ?? 0;
    public long UnderrunCount => Volatile.Read(ref _session)?.Output?.UnderrunCount ?? 0;
    public string? ActiveDeviceId => Volatile.Read(ref _session)?.Output?.ActiveDeviceId;
    public bool PauseRequested => _pauseRequested;
    public bool ContinuationPending => _continuation is { Used: false } c && !c.Revoked.IsCancellationRequested;
    public double DurationSeconds => Volatile.Read(ref _duration);
    public string? LastErrorCode => _lastErrorCode;

    public double PositionSeconds
    {
        get
        {
            var active = Volatile.Read(ref _session);
            if (active?.Output is { } output)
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

    public Task OpenAsync(string identity, Uri uri, string title, CancellationToken token = default) =>
        OpenAsync(identity, uri, title, new Dictionary<string, string>(), token);

    public Task OpenAsync(string identity, Uri uri, string title,
        IReadOnlyDictionary<string, string> headers, CancellationToken token = default)
    {
        var validated = AudioDecoder.ValidateRequest(uri, headers);
        return RunSerialAsync(() => OpenCoreAsync(
            identity, title, lifetime => AudioDecoder.OpenValidatedAsync(uri, validated, lifetime), token), token);
    }

    public Task OpenReadAsync(string identity, INativeMediaReadLease lease, string title,
        CancellationToken token = default)
    {
        if (lease is null) return Task.FromException(new PlaybackException(PlaybackError.InvalidReadLease));
        return RunSerialWithLeaseAsync(lease, lifetime => AudioDecoder.OpenReadAsync(lease, lifetime),
            (open, ct) => OpenCoreAsync(identity, title, open, ct), token);
    }

    public Task PauseAsync() => RunSerialAsync(() =>
    {
        ThrowIfDisposed();
        _pauseRequested = true;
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

    public Task ResumeAsync() => RunSerialAsync(async () =>
    {
        ThrowIfDisposed();
        _pauseRequested = false;
        var target = _session;
        if (target is null)
        {
            RaiseStateChanged();
            return;
        }
        try
        {
            target.Lifetime.Token.ThrowIfCancellationRequested();
            if (target.Output is null)
            {
                await ConfigureOutputAsync(target, Volatile.Read(ref _stoppedPosition), Volatile.Read(ref _rate),
                    target.Lifetime.Token, rewind: target.Decoder.CanSeek).ConfigureAwait(false);
                if (!ReferenceEquals(target, _session)) return;
                _devicePaused = false;
                if (_lastErrorCode == PlaybackError.AudioDeviceUnavailable)
                    _lastErrorCode = null;
            }
            if (!_pauseRequested)
                await StartOutputAsync(target, target.Lifetime.Token).ConfigureAwait(false);
            else
                RaiseStateChanged();
        }
        catch (PlaybackException error) when (error.Code == PlaybackError.AudioDeviceUnavailable &&
            ReferenceEquals(target, _session) && !_disposed)
        {
            _devicePaused = !_pauseRequested;
            _lastErrorCode = PlaybackError.AudioDeviceUnavailable;
            RaiseStateChanged();
            throw;
        }
    });

    public Task SeekAsync(double seconds) => RunSerialAsync(async () =>
    {
        ThrowIfDisposed();
        if (!double.IsFinite(seconds) || seconds < 0)
            throw new PlaybackException(PlaybackError.InvalidSeek);
        if (_session is not { } current) return;
        double dur = Volatile.Read(ref _duration);
        double clamped = dur > 0 ? Math.Min(seconds, dur) : seconds;
        await ReconfigureAsync(current, clamped, Volatile.Read(ref _rate), CancellationToken.None, "seek")
            .ConfigureAwait(false);
    });

    public Task<AudioPlaybackRate?> ReadRateAsync(CancellationToken token = default) => RunSerialAsync(() =>
    {
        ThrowIfDisposed();
        token.ThrowIfCancellationRequested();
        return Task.FromResult<AudioPlaybackRate?>(_session is null || _identity is null
            ? null
            : new AudioPlaybackRate(_identity, Volatile.Read(ref _rate)));
    }, token);

    public Task<AudioPlaybackRate> SetRateAsync(string identity, double value, CancellationToken token = default) =>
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
            return new AudioPlaybackRate(identity, Volatile.Read(ref _rate));
        }, token);

    public NativePlaybackContinuation? CaptureContinuation()
    {
        if (_disposed || !_recoverable || _authority is null || _authority.IsCancellationRequested || _identity is null)
            return null;
        if (_continuation is not null) return _continuation.Used ? null : _continuation;
        _continuation = new NativePlaybackContinuation(_authority, _identity, PositionSeconds, _authority.Token);
        RaiseStateChanged();
        return _continuation;
    }

    public Task ReopenAsync(NativePlaybackContinuation capability, Uri uri,
        IReadOnlyDictionary<string, string> headers, CancellationToken token = default)
    {
        var validated = AudioDecoder.ValidateRequest(uri, headers);
        return RunSerialAsync(() => ReopenCoreAsync(
            capability, lifetime => AudioDecoder.OpenValidatedAsync(uri, validated, lifetime), token), token);
    }

    public Task ReopenReadAsync(NativePlaybackContinuation capability, INativeMediaReadLease lease,
        CancellationToken token = default)
    {
        if (lease is null) return Task.FromException(new PlaybackException(PlaybackError.InvalidReadLease));
        return RunSerialWithLeaseAsync(lease, lifetime => AudioDecoder.OpenReadAsync(lease, lifetime),
            (open, ct) => ReopenCoreAsync(capability, open, ct), token);
    }

    public Task StopOutputForHandoffAsync() => RunSerialAsync(async () =>
    {
        ThrowIfDisposed();
        Volatile.Write(ref _stoppedPosition, PositionSeconds);
        await RetireSessionAsync().ConfigureAwait(false);
        RaiseStateChanged();
    });

    public double PreparedHandoffDurationSeconds => Volatile.Read(ref _prepared)?.Decoder.DurationSeconds ?? 0;

    public Task PrepareHandoffAsync(Uri uri, IReadOnlyDictionary<string, string> headers, CancellationToken token)
    {
        var validated = AudioDecoder.ValidateRequest(uri, headers);
        return RunSerialAsync(() => PrepareCoreAsync(
            lifetime => AudioDecoder.OpenValidatedAsync(uri, validated, lifetime), token), token);
    }

    public Task PrepareReadHandoffAsync(INativeMediaReadLease lease, CancellationToken token)
    {
        if (lease is null) return Task.FromException(new PlaybackException(PlaybackError.InvalidReadLease));
        return RunSerialWithLeaseAsync(lease, lifetime => AudioDecoder.OpenReadAsync(lease, lifetime),
            PrepareCoreAsync, token);
    }

    public Task CommitHandoffAsync(Action committed, CancellationToken token) => RunSerialAsync(async () =>
    {
        ThrowIfDisposed();
        token.ThrowIfCancellationRequested();
        var candidate = _prepared ?? throw new PlaybackException(PlaybackError.CommandFailed);
        candidate.Lifetime.Token.ThrowIfCancellationRequested();

        var donor = _session;
        double handoffPosition = PositionSeconds;
        if (handoffPosition > 0 && !candidate.Decoder.CanSeek)
            throw new PlaybackException(PlaybackError.NotSeekable);

        // Prepare, seek and prime candidate output in the background while donor continues playing uninterrupted.
        await ConfigureOutputAsync(candidate, handoffPosition, Volatile.Read(ref _rate),
            candidate.Lifetime.Token, rewind: handoffPosition > 0).ConfigureAwait(false);
        token.ThrowIfCancellationRequested();

        // Candidate is ready: atomically stop donor output, swap active session, retire donor to background, and start new output.
        donor?.Output?.StopImmediate();
        _isPlaying = false;
        _isBuffering = false;
        _prepared = null;
        _session = candidate;
        _continuation = null;
        _devicePaused = false;
        AttachSession(candidate);
        candidate.Started = true;
        committed();

        if (donor is not null) RetireToBackground(donor);

        try
        {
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
            await StartOutputAsync(candidate, candidate.Lifetime.Token).ConfigureAwait(false);
        }
        catch (Exception error)
        {
            if (ReferenceEquals(_session, candidate))
                await RetireSessionAsync().ConfigureAwait(false);
            if (!_disposed && error is not OperationCanceledException &&
                !token.IsCancellationRequested && _authority?.IsCancellationRequested == false)
                PublishFailure(error);
            throw;
        }
    }, token);

    public Task DiscardHandoffAsync() => RunSerialAsync(DiscardPreparedCoreAsync);

    public Task StopAsync() => RunSerialAsync(StopCoreAsync);

    public void StopImmediateForProcessExit()
    {
        _disposed = true;
        _isPlaying = false;
        _isBuffering = false;
        _openingCts?.Cancel();
        _authority?.Cancel();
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
        NativePlaybackContinuation? reopening = null)
    {
        ThrowIfDisposed();
        if (string.IsNullOrWhiteSpace(mediaIdentity) || mediaTitle is null)
            throw new PlaybackException(PlaybackError.InvalidRequest);
        token.ThrowIfCancellationRequested();
        _devicePaused = false;

        if (reopening is null)
        {
            RevokeAuthority();
            _authority = CancellationTokenSource.CreateLinkedTokenSource(token);
            _pauseRequested = false;
            Volatile.Write(ref _basePosition, 0);
            Volatile.Write(ref _stoppedPosition, 0);
            Volatile.Write(ref _rate, 1.0);
        }

        _openingCts?.Cancel();
        var lifetime = CancellationTokenSource.CreateLinkedTokenSource(token, _authority!.Token);
        _openingCts = lifetime;
        Session? candidate = null;

        _identity = mediaIdentity;
        _title = mediaTitle;
        _lastErrorCode = null;
        _recoverable = true;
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
            if (reopening is { PositionSeconds: > 0 } && !candidate.Decoder.CanSeek)
                throw new PlaybackException(PlaybackError.NotSeekable);
            candidate.BasePosition = reopening?.PositionSeconds ?? 0;
            await ConfigureOutputAsync(candidate, candidate.BasePosition, Volatile.Read(ref _rate), lifetime.Token)
                .ConfigureAwait(false);

            lifetime.Token.ThrowIfCancellationRequested();
            _session = candidate;
            AttachSession(candidate);
            _openingCts = null;
            Volatile.Write(ref _duration, candidate.Decoder.DurationSeconds);
            Volatile.Write(ref _basePosition, candidate.BasePosition);
            Volatile.Write(ref _stoppedPosition, candidate.BasePosition);
            _hasMedia = true;
            _continuation = null;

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

            try
            {
                await StartOutputAsync(candidate, lifetime.Token).ConfigureAwait(false);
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
        catch (Exception error)
        {
            if (candidate is not null)
                await ReleaseOwnedAsync(candidate).ConfigureAwait(false);
            else if (!ReferenceEquals(_session?.Lifetime, lifetime))
            {
                lifetime.Cancel();
                lifetime.Dispose();
            }

            if (!_disposed && !token.IsCancellationRequested && _authority?.IsCancellationRequested == false)
            {
                _continuation = null;
                PublishFailure(error);
            }
            else if (!_disposed)
            {
                RevokeAuthority();
                _identity = null;
                RaiseStateChanged();
            }
            throw;
        }
        finally
        {
            if (ReferenceEquals(_openingCts, lifetime)) _openingCts = null;
        }
    }

    private Task ReopenCoreAsync(NativePlaybackContinuation capability,
        Func<CancellationToken, Task<AudioDecoder>> open, CancellationToken token)
    {
        ThrowIfDisposed();
        if (!ReferenceEquals(_continuation, capability) || capability.Used ||
            !ReferenceEquals(capability.OwnerToken, _authority) ||
            !string.Equals(capability.Identity, _identity, StringComparison.Ordinal))
            throw new PlaybackException(PlaybackError.CommandFailed);
        capability.Revoked.ThrowIfCancellationRequested();
        token.ThrowIfCancellationRequested();
        capability.Used = true;
        return OpenCoreAsync(_identity!, _title, open, token, capability);
    }

    private async Task PrepareCoreAsync(Func<CancellationToken, Task<AudioDecoder>> open, CancellationToken token)
    {
        ThrowIfDisposed();
        token.ThrowIfCancellationRequested();
        if (_authority is null || _identity is null)
            throw new PlaybackException(PlaybackError.CommandFailed);
        await DiscardPreparedCoreAsync().ConfigureAwait(false);
        var lifetime = CancellationTokenSource.CreateLinkedTokenSource(token, _authority.Token);
        Session? candidate = null;
        try
        {
            candidate = new Session(await open(lifetime.Token).ConfigureAwait(false), lifetime, token);
            lifetime.Token.ThrowIfCancellationRequested();
            _prepared = candidate;
            candidate = null;
        }
        catch
        {
            if (candidate is not null)
                await ReleaseOwnedAsync(candidate).ConfigureAwait(false);
            else if (!ReferenceEquals(_prepared?.Lifetime, lifetime))
            {
                lifetime.Cancel();
                lifetime.Dispose();
            }
            throw;
        }
    }

    private async Task ReconfigureAsync(Session target, double seconds, double requestedRate,
        CancellationToken token, string reason)
    {
        if (!target.Decoder.CanSeek)
            throw new PlaybackException(PlaybackError.NotSeekable);
        using var operation = CancellationTokenSource.CreateLinkedTokenSource(token, target.Lifetime.Token);
        try
        {
            operation.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(target, _session))
                throw new PlaybackException(PlaybackError.CommandFailed);

            _isPlaying = false;
            _isBuffering = false;
            RaiseStateChanged();

            await ConfigureOutputAsync(target, seconds, requestedRate, operation.Token, rewind: true)
                .ConfigureAwait(false);
            operation.Token.ThrowIfCancellationRequested();

            _devicePaused = false;
            if (_lastErrorCode == PlaybackError.AudioDeviceUnavailable)
                _lastErrorCode = null;
            Volatile.Write(ref _rate, requestedRate);
            Volatile.Write(ref _basePosition, target.BasePosition);
            Volatile.Write(ref _stoppedPosition, target.BasePosition);

            if (DebugLog.IsEnabled)
                DebugLog.Debug(DebugCategories.MusicPlayback, "audiokernel", reason,
                    new { requestedSeconds = Math.Round(seconds, 3), actualSeconds = Math.Round(target.BasePosition, 3), rate = _rate });

            await StartOutputAsync(target, operation.Token).ConfigureAwait(false);
        }
        catch (PlaybackException error) when (error.Code == PlaybackError.AudioDeviceUnavailable && !_disposed)
        {
            _devicePaused = !_pauseRequested;
            _lastErrorCode = PlaybackError.AudioDeviceUnavailable;
            RaiseStateChanged();
            throw;
        }
        catch (Exception error)
        {
            if (!_disposed && error is not OperationCanceledException)
            {
                await RetireSessionAsync().ConfigureAwait(false);
                if (!_disposed) PublishFailure(error);
            }
            throw;
        }
    }

    private async Task ConfigureOutputAsync(Session target, double seconds, double requestedRate,
        CancellationToken token, bool rewind = false)
    {
        bool shouldSeek = rewind || (target.Output is not null && target.Decoder.CanSeek) ||
            (seconds > 0 && target.Decoder.CanSeek);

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
        var output = new AudioOutputSession(target.Decoder);
        target.Output = output;
        output.Stopped += error => EnqueueBackground(() => FinishSessionAsync(target, output, error));
        output.DeviceInvalidated += deviceId =>
            EnqueueBackground(() => RebuildOutputForDeviceChangeAsync("output_invalidated", deviceId));
        output.BufferingChanged += state =>
        {
            if (ReferenceEquals(_session, target) && ReferenceEquals(target.Output, output))
            {
                bool next = state && _isPlaying;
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
            Volatile.Write(ref _basePosition, actualPosition);
            Volatile.Write(ref _stoppedPosition, actualPosition);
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
        if (_pauseRequested)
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
            if (_pauseRequested) return;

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
        bool shouldResume = (_isPlaying || _devicePaused) && !_pauseRequested;
        if (DebugLog.IsEnabled)
            DebugLog.Info(DebugCategories.MusicPlayback, "audiokernel", "device.rebuild.start",
                new { reason, deviceId, positionSeconds = Math.Round(resumePos, 3), shouldResume });

        _isPlaying = false;
        _isBuffering = false;
        RaiseStateChanged();

        try
        {
            await ConfigureOutputAsync(target, resumePos, Volatile.Read(ref _rate),
                target.Lifetime.Token, rewind: target.Decoder.CanSeek).ConfigureAwait(false);
            if (_disposed || !ReferenceEquals(_session, target)) return;

            _devicePaused = false;
            if (_lastErrorCode == PlaybackError.AudioDeviceUnavailable)
                _lastErrorCode = null;
            if (shouldResume)
                await StartOutputAsync(target, target.Lifetime.Token).ConfigureAwait(false);
            else
                RaiseStateChanged();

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
            EnqueueBackground(StopCoreAsync));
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
            _recoverable = false;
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
        if (_lastErrorCode == PlaybackError.ReadRevoked)
        {
            _recoverable = false;
            RevokeAuthority();
        }
        RaiseStateChanged();
        Failed?.Invoke(this, EventArgs.Empty);
    }

    private async Task DiscardPreparedCoreAsync()
    {
        var old = _prepared;
        _prepared = null;
        if (old is null) return;
        old.Lifetime.Cancel();
        old.Decoder.Cancel();
        await ReleaseOwnedAsync(old).ConfigureAwait(false);
    }

    private async Task StopCoreAsync()
    {
        if (_disposed) return;
        _devicePaused = false;
        RevokeAuthority();
        _openingCts?.Cancel();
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
            _pauseRequested = false;
            if (DebugLog.IsEnabled)
                DebugLog.Debug(DebugCategories.MusicPlayback, "audiokernel", "state.stopped");
            RaiseStateChanged();
        }
    }

    private async Task RetireSessionAsync()
    {
        var old = _session;
        _session = null;
        _isPlaying = false;
        _isBuffering = false;
        _hasMedia = false;
        if (old is not null) await ReleaseOwnedAsync(old).ConfigureAwait(false);
    }

    private void RetireToBackground(Session owned)
    {
        var task = Task.Run(() => ReleaseOwnedAsync(owned));
        lock (_retiredSessions)
        {
            _retiredSessions.Add(task);
        }
        _ = task.ContinueWith(t =>
        {
            lock (_retiredSessions) _retiredSessions.Remove(t);
        }, CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
    }

    private async Task DrainRetiredAsync()
    {
        Task[] pending;
        lock (_retiredSessions)
        {
            if (_retiredSessions.Count == 0) return;
            pending = _retiredSessions.ToArray();
        }
        await Task.WhenAll(pending).ConfigureAwait(false);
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
        _recoverable = false;
        _continuation = null;
        var old = _authority;
        _authority = null;
        old?.Cancel();
        old?.Dispose();
    }

    private async Task DisposeCoreAsync()
    {
        _leaseRegistration?.Dispose();
        _disposed = true;
        _endpointMonitor.Dispose();
        RevokeAuthority();
        _openingCts?.Cancel();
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
                await _serial.WaitAsync().ConfigureAwait(false);
                try
                {
                    if (!_disposed) await operation().ConfigureAwait(false);
                }
                finally
                {
                    _serial.Release();
                }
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

    private async Task<T> RunSerialAsync<T>(Func<Task<T>> operation, CancellationToken token = default)
    {
        ThrowIfDisposed();
        token.ThrowIfCancellationRequested();
        await _serial.WaitAsync(token).ConfigureAwait(false);
        try
        {
            ThrowIfDisposed();
            return await operation().ConfigureAwait(false);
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
            ThrowIfDisposed();
            token.ThrowIfCancellationRequested();
            await _serial.WaitAsync(token).ConfigureAwait(false);
            try
            {
                ThrowIfDisposed();
                if (lease.Revoked.IsCancellationRequested)
                    throw new PlaybackException(PlaybackError.ReadRevoked);
                await operation(lifetime =>
                {
                    transferred = true;
                    return openFactory(lifetime);
                }, token).ConfigureAwait(false);
            }
            finally
            {
                _serial.Release();
            }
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

    private AudioKernelDebugSnapshot BuildDebugSnapshot()
    {
        var active = Volatile.Read(ref _session);
        var output = active?.Output;
        return new AudioKernelDebugSnapshot(
            HasMedia: _hasMedia,
            IsPlaying: _isPlaying,
            IsBuffering: _isBuffering,
            PauseRequested: _pauseRequested,
            DevicePaused: _devicePaused,
            CanSeek: active?.Decoder.CanSeek == true,
            Rate: Volatile.Read(ref _rate),
            InputKind: active?.Decoder.InputKind,
            DeviceId: output?.ActiveDeviceId,
            Identity: _identity,
            Title: _title,
            PositionSeconds: Math.Round(PositionSeconds, 3),
            DurationSeconds: Math.Round(Volatile.Read(ref _duration), 3),
            BufferedSeconds: Math.Round(output?.BufferedSeconds ?? 0, 3),
            UnderrunCount: output?.UnderrunCount ?? 0,
            LastUnderrunUnixMs: output?.LastUnderrunUnixMs ?? 0,
            Volume: Volatile.Read(ref _volume),
            LastErrorCode: _lastErrorCode,
            HasPrepared: Volatile.Read(ref _prepared) is not null,
            Disposed: _disposed);
    }

    private sealed record AudioKernelDebugSnapshot(
        bool HasMedia,
        bool IsPlaying,
        bool IsBuffering,
        bool PauseRequested,
        bool DevicePaused,
        bool CanSeek,
        double Rate,
        string? InputKind,
        string? DeviceId,
        string? Identity,
        string Title,
        double PositionSeconds,
        double DurationSeconds,
        double BufferedSeconds,
        long UnderrunCount,
        long LastUnderrunUnixMs,
        int Volume,
        string? LastErrorCode,
        bool HasPrepared,
        bool Disposed);

    private sealed class Session(AudioDecoder decoder, CancellationTokenSource lifetime,
        CancellationToken requestCancellation) : IAsyncDisposable
    {
        internal AudioDecoder Decoder { get; } = decoder;
        internal CancellationTokenSource Lifetime { get; } = lifetime;
        internal CancellationToken RequestCancellation { get; } = requestCancellation;
        internal AudioOutputSession? Output;
        internal CancellationTokenRegistration Cancellation, Revocation;
        internal double BasePosition;
        internal bool Started;
        private Task? _release;

        public ValueTask DisposeAsync() => new(_release ??= ReleaseAsync());

        private async Task ReleaseAsync()
        {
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
