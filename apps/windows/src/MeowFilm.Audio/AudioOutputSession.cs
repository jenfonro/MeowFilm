using System.Runtime.InteropServices;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;

namespace MeowFilm.Audio;

/// <summary>
/// Manages one native WASAPI output instance, its AutoResetEvent state monitor,
/// and the dedicated decode feeder thread writing 48 kHz stereo float PCM into the native SPSC ring.
/// </summary>
internal sealed class AudioOutputSession : IAsyncDisposable
{
    private const uint RingCapacityFrames = 96000;
    private const uint StatePaused = 0;
    private const uint StatePlaying = 1;
    private const uint StateDrained = 2;
    private const uint StateDeviceInvalidated = 3;
    private const uint StateFailed = 4;

    [StructLayout(LayoutKind.Sequential)]
    internal struct NativeStatus
    {
        public uint State;
        public uint IsBuffering;
        public uint FirstFrameRendered;
        public int LastHresult;
        public ulong UnderrunCount;
        public long LastUnderrunUnixMs;
        public ulong WrittenFrames;
        public ulong RenderedFrames;
        public ulong BufferedFrames;
        public double MediaPositionSeconds;
        public double BufferedSeconds;
    }

    [DllImport("meowfilm_audio_wasapi", CallingConvention = CallingConvention.Cdecl)]
    private static extern int meow_audio_output_create(
        uint sampleRate,
        uint channels,
        uint ringCapacityFrames,
        [MarshalAs(UnmanagedType.LPWStr)] string? displayName,
        [MarshalAs(UnmanagedType.LPWStr)] string? iconPath,
        IntPtr stateEventHandle,
        IntPtr spaceAvailableEvent,
        out IntPtr output);

    [DllImport("meowfilm_audio_wasapi", CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr meow_audio_output_device_id(IntPtr output);

    [DllImport("meowfilm_audio_wasapi", CallingConvention = CallingConvention.Cdecl)]
    private static unsafe extern uint meow_audio_output_write(
        IntPtr output,
        float* interleavedFrames,
        uint frameCount);

    [DllImport("meowfilm_audio_wasapi", CallingConvention = CallingConvention.Cdecl)]
    private static extern void meow_audio_output_mark_eof(IntPtr output);

    [DllImport("meowfilm_audio_wasapi", CallingConvention = CallingConvention.Cdecl)]
    private static extern int meow_audio_output_start(IntPtr output);

    [DllImport("meowfilm_audio_wasapi", CallingConvention = CallingConvention.Cdecl)]
    private static extern int meow_audio_output_pause(IntPtr output);

    [DllImport("meowfilm_audio_wasapi", CallingConvention = CallingConvention.Cdecl)]
    private static extern int meow_audio_output_flush(IntPtr output);

    [DllImport("meowfilm_audio_wasapi", CallingConvention = CallingConvention.Cdecl)]
    private static extern int meow_audio_output_set_volume(IntPtr output, float volume);

    [DllImport("meowfilm_audio_wasapi", CallingConvention = CallingConvention.Cdecl)]
    private static extern void meow_audio_output_get_status(IntPtr output, out NativeStatus status);

    [DllImport("meowfilm_audio_wasapi", CallingConvention = CallingConvention.Cdecl)]
    private static extern void meow_audio_output_stop_immediate(IntPtr output);

    [DllImport("meowfilm_audio_wasapi", CallingConvention = CallingConvention.Cdecl)]
    private static extern void meow_audio_output_destroy(IntPtr output);

    private readonly AudioDecoder _decoder;
    private readonly CancellationTokenSource _production = new();
    private readonly TaskCompletionSource _producerDone = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly AutoResetEvent _spaceAvailable = new(false);
    private readonly AutoResetEvent _stateEvent = new(false);
    private readonly ManualResetEvent _pauseRequested = new(false);
    private readonly ManualResetEvent _producerParked = new(false);
    private readonly AutoResetEvent _resumeProducer = new(false);
    private readonly object _gate = new();

    private CancellationTokenSource _readCts;
    private TaskCompletionSource _prebufferReady = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private IntPtr _output;
    private Thread? _producerThread;
    private RegisteredWaitHandle? _stateWaitHandle;
    private TaskCompletionSource? _renderWaiter;
    private int _deviceInvalidatedSignaled;
    private int _stoppedSignaled;
    private int _flushIncomplete;
    private bool _lastBuffering;
    private bool _disposed;

    internal string? ActiveDeviceId { get; private set; }
    internal double BufferedSeconds => GetStatus().BufferedSeconds;
    internal bool IsBuffering => GetStatus().IsBuffering != 0;
    internal long UnderrunCount => (long)GetStatus().UnderrunCount;
    internal long LastUnderrunUnixMs => GetStatus().LastUnderrunUnixMs;
    internal double MediaPositionSeconds => GetStatus().MediaPositionSeconds;
    internal bool IsDrained => GetStatus().State == StateDrained;
    internal bool IsFlushIncomplete => Volatile.Read(ref _flushIncomplete) != 0;
    internal bool IsHealthy
    {
        get
        {
            lock (_gate)
            {
                if (_disposed || _output == IntPtr.Zero || _producerThread is not { IsAlive: true } || _producerDone.Task.IsCompleted)
                    return false;
                if (Volatile.Read(ref _flushIncomplete) != 0 || _pauseRequested.WaitOne(0))
                    return false;
                meow_audio_output_get_status(_output, out var status);
                return status.State is StatePaused or StatePlaying;
            }
        }
    }

    internal event Action<Exception?>? Stopped;
    internal event Action<string?>? DeviceInvalidated;
    internal event Action<bool>? BufferingChanged;

    internal AudioOutputSession(AudioDecoder decoder)
    {
        _decoder = decoder;
        _readCts = CancellationTokenSource.CreateLinkedTokenSource(_production.Token);
    }

    internal NativeStatus GetStatus()
    {
        lock (_gate)
        {
            if (_output == IntPtr.Zero) return default;
            meow_audio_output_get_status(_output, out var status);
            return status;
        }
    }

    internal async Task PrepareAsync(CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        await Task.Run(() =>
        {
            token.ThrowIfCancellationRequested();
            AudioNativeLibrary.EnsureLoaded();
            int hr = meow_audio_output_create(
                (uint)_decoder.SampleRate,
                (uint)_decoder.Channels,
                RingCapacityFrames,
                "meowfilm",
                Environment.ProcessPath,
                _stateEvent.SafeWaitHandle.DangerousGetHandle(),
                _spaceAvailable.SafeWaitHandle.DangerousGetHandle(),
                out var handle);
            if (hr < 0 || handle == IntPtr.Zero)
            {
                if (AudioEndpointMonitor.IsDeviceInvalidation(hr))
                    throw new PlaybackException(PlaybackError.AudioDeviceUnavailable);
                throw new PlaybackException(PlaybackError.NativeUnavailable);
            }

            lock (_gate)
            {
                if (_disposed || token.IsCancellationRequested)
                {
                    meow_audio_output_destroy(handle);
                    token.ThrowIfCancellationRequested();
                    throw new PlaybackException(PlaybackError.Disposed);
                }
                _output = handle;
                IntPtr idPtr = meow_audio_output_device_id(handle);
                ActiveDeviceId = idPtr == IntPtr.Zero ? null : Marshal.PtrToStringUni(idPtr);
                _stateWaitHandle = ThreadPool.RegisterWaitForSingleObject(
                    _stateEvent,
                    (_, _) => PollNativeState(),
                    null,
                    Timeout.Infinite,
                    executeOnlyOnce: false);
                _producerThread = new Thread(ProduceLoop)
                {
                    Name = "MeowFilm.AudioDecode",
                    IsBackground = true,
                    Priority = ThreadPriority.AboveNormal
                };
                _producerThread.Start();
            }
        }, token).ConfigureAwait(false);

        await Volatile.Read(ref _prebufferReady).Task.WaitAsync(token).ConfigureAwait(false);
    }

    internal async Task<double> FlushAndReconfigureAsync(Func<double> reconfigureDecoder, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();

        CancellationTokenSource oldReadCts;
        lock (_gate)
        {
            if (_disposed || _output == IntPtr.Zero)
                throw new PlaybackException(PlaybackError.Disposed);
            if (Volatile.Read(ref _flushIncomplete) != 0)
                throw new PlaybackException(PlaybackError.PlaybackFailed);
            Volatile.Write(ref _flushIncomplete, 1);
            _pauseRequested.Set();
            oldReadCts = _readCts;
        }
        try { oldReadCts.Cancel(); } catch (ObjectDisposedException) { }

        await Task.Run(() =>
        {
            WaitHandle.WaitAny([_producerParked, _production.Token.WaitHandle]);
        }, CancellationToken.None).ConfigureAwait(false);

        IntPtr h;
        lock (_gate)
        {
            if (_disposed || _output == IntPtr.Zero)
                throw new PlaybackException(PlaybackError.Disposed);
            if (_producerDone.Task.IsCompleted)
                throw new PlaybackException(PlaybackError.PlaybackFailed);
            h = _output;
        }

        int hr = await Task.Run(() => meow_audio_output_flush(h), CancellationToken.None).ConfigureAwait(false);
        if (hr < 0)
        {
            if (AudioEndpointMonitor.IsDeviceInvalidation(hr))
                throw new PlaybackException(PlaybackError.AudioDeviceUnavailable);
            throw new PlaybackException(PlaybackError.PlaybackFailed);
        }

        Interlocked.Exchange(ref _renderWaiter, null)?.TrySetCanceled();
        Interlocked.Exchange(ref _stoppedSignaled, 0);
        _lastBuffering = false;

        double actualPosition = await Task.Run(() =>
        {
            token.ThrowIfCancellationRequested();
            return reconfigureDecoder();
        }, token).ConfigureAwait(false);

        token.ThrowIfCancellationRequested();

        TaskCompletionSource nextPrebuffer;
        CancellationTokenSource toDisposeReadCts;
        lock (_gate)
        {
            if (_disposed || _output != h)
                throw new PlaybackException(PlaybackError.Disposed);
            nextPrebuffer = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            toDisposeReadCts = _readCts;
            _readCts = CancellationTokenSource.CreateLinkedTokenSource(_production.Token);
            Volatile.Write(ref _prebufferReady, nextPrebuffer);
            _producerParked.Reset();
            _pauseRequested.Reset();
            _resumeProducer.Set();
        }
        toDisposeReadCts.Dispose();

        await nextPrebuffer.Task.WaitAsync(token).ConfigureAwait(false);

        lock (_gate)
        {
            if (_disposed || _output != h)
                throw new PlaybackException(PlaybackError.Disposed);
            Volatile.Write(ref _flushIncomplete, 0);
        }
        return actualPosition;
    }

    private void ProduceLoop()
    {
        var scratch = new float[4096];
        WaitHandle[] spaceWaits = [_spaceAvailable, _pauseRequested, _production.Token.WaitHandle];
        WaitHandle[] parkWaits = [_resumeProducer, _production.Token.WaitHandle];
        WaitHandle[] eofWaits = [_pauseRequested, _production.Token.WaitHandle];
        int prebufferFrames = _decoder.SampleRate / 5;
        long totalWrittenFrames = 0;
        bool readySignaled = false;
        try
        {
            while (!_production.IsCancellationRequested)
            {
                if (_pauseRequested.WaitOne(0))
                {
                    _producerParked.Set();
                    int woke = WaitHandle.WaitAny(parkWaits);
                    if (woke != 0 || _production.IsCancellationRequested) return;
                    totalWrittenFrames = 0;
                    readySignaled = false;
                    continue;
                }

                CancellationToken readToken;
                TaskCompletionSource prebuffer;
                lock (_gate)
                {
                    if (_disposed) return;
                    readToken = _readCts.Token;
                    prebuffer = _prebufferReady;
                }

                int count;
                try
                {
                    count = _decoder.Read(scratch, readToken);
                }
                catch (OperationCanceledException) when (_pauseRequested.WaitOne(0) && !_production.IsCancellationRequested)
                {
                    continue;
                }

                if (_pauseRequested.WaitOne(0)) continue;

                if (count == 0)
                {
                    IntPtr h = Volatile.Read(ref _output);
                    if (h != IntPtr.Zero) meow_audio_output_mark_eof(h);
                    if (!readySignaled)
                    {
                        readySignaled = true;
                        prebuffer.TrySetResult();
                    }
                    int eofWoke = WaitHandle.WaitAny(eofWaits);
                    if (eofWoke != 0 || _production.IsCancellationRequested) return;
                    continue;
                }

                int framesRemaining = count / _decoder.Channels;
                int frameOffset = 0;
                while (framesRemaining > 0 && !_production.IsCancellationRequested && !_pauseRequested.WaitOne(0))
                {
                    IntPtr h = Volatile.Read(ref _output);
                    if (h == IntPtr.Zero) return;
                    uint written;
                    unsafe
                    {
                        fixed (float* pScratch = scratch)
                        {
                            written = meow_audio_output_write(
                                h,
                                pScratch + (frameOffset * _decoder.Channels),
                                (uint)framesRemaining);
                        }
                    }
                    if (written > 0)
                    {
                        frameOffset += (int)written;
                        framesRemaining -= (int)written;
                        totalWrittenFrames += written;
                        if (!readySignaled && totalWrittenFrames >= prebufferFrames)
                        {
                            readySignaled = true;
                            prebuffer.TrySetResult();
                        }
                    }
                    else
                    {
                        int sw = WaitHandle.WaitAny(spaceWaits);
                        if (sw != 0) break;
                    }
                }
            }
        }
        catch (OperationCanceledException) when (_production.IsCancellationRequested)
        {
            Volatile.Read(ref _prebufferReady).TrySetCanceled();
        }
        catch (Exception error)
        {
            Volatile.Read(ref _prebufferReady).TrySetException(error);
            if (Interlocked.Exchange(ref _stoppedSignaled, 1) == 0)
                Stopped?.Invoke(error);
        }
        finally
        {
            _producerParked.Set();
            _producerDone.TrySetResult();
        }
    }

    private void PollNativeState()
    {
        if (Volatile.Read(ref _disposed)) return;
        var status = GetStatus();

        bool buffering = status.IsBuffering != 0;
        if (buffering != _lastBuffering)
        {
            _lastBuffering = buffering;
            BufferingChanged?.Invoke(buffering);
        }

        if (status.FirstFrameRendered != 0 || status.State == StateDrained)
        {
            Interlocked.Exchange(ref _renderWaiter, null)?.TrySetResult();
        }

        if (status.State == StateDeviceInvalidated)
        {
            Interlocked.Exchange(ref _renderWaiter, null)?.TrySetException(
                new PlaybackException(PlaybackError.AudioDeviceUnavailable));
            if (Interlocked.Exchange(ref _deviceInvalidatedSignaled, 1) == 0)
                DeviceInvalidated?.Invoke(ActiveDeviceId);
        }
        else if (status.State == StateFailed)
        {
            var err = new PlaybackException(AudioEndpointMonitor.IsDeviceInvalidation(status.LastHresult)
                ? PlaybackError.AudioDeviceUnavailable
                : PlaybackError.PlaybackFailed);
            Interlocked.Exchange(ref _renderWaiter, null)?.TrySetException(err);
            if (err.Code == PlaybackError.AudioDeviceUnavailable)
            {
                if (Interlocked.Exchange(ref _deviceInvalidatedSignaled, 1) == 0)
                    DeviceInvalidated?.Invoke(ActiveDeviceId);
            }
            else if (Interlocked.Exchange(ref _stoppedSignaled, 1) == 0)
            {
                Stopped?.Invoke(err);
            }
        }
        else if (status.State == StateDrained)
        {
            if (Interlocked.Exchange(ref _stoppedSignaled, 1) == 0)
                Stopped?.Invoke(null);
        }
    }

    internal int Volume
    {
        set
        {
            lock (_gate)
            {
                if (_output == IntPtr.Zero) return;
                float level = DebugLog.IsEnabled ? 0f : Math.Clamp(value, 0, 100) / 100f;
                Marshal.ThrowExceptionForHR(meow_audio_output_set_volume(_output, level));
            }
        }
    }

    internal async Task PlayAsync(CancellationToken token)
    {
        IntPtr h = Volatile.Read(ref _output);
        if (h == IntPtr.Zero) throw new PlaybackException(PlaybackError.NativeUnavailable);
        var waiter = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Volatile.Write(ref _renderWaiter, waiter);

        int hr;
        lock (_gate)
        {
            if (_disposed || _output != h) throw new PlaybackException(PlaybackError.Disposed);
            hr = meow_audio_output_start(h);
        }
        if (hr < 0)
        {
            Interlocked.Exchange(ref _renderWaiter, null)?.TrySetCanceled();
            if (AudioEndpointMonitor.IsDeviceInvalidation(hr))
            {
                if (Interlocked.Exchange(ref _deviceInvalidatedSignaled, 1) == 0)
                    DeviceInvalidated?.Invoke(ActiveDeviceId);
                throw new PlaybackException(PlaybackError.AudioDeviceUnavailable);
            }
            throw new PlaybackException(PlaybackError.PlaybackFailed);
        }

        var status = GetStatus();
        if (status.FirstFrameRendered != 0 || status.State == StateDrained)
        {
            Interlocked.Exchange(ref _renderWaiter, null)?.TrySetResult();
            return;
        }

        try
        {
            await waiter.Task.WaitAsync(token).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            Interlocked.Exchange(ref _renderWaiter, null)?.TrySetCanceled();
            throw;
        }
    }

    internal void Pause()
    {
        int hr;
        lock (_gate)
        {
            if (_output == IntPtr.Zero) return;
            hr = meow_audio_output_pause(_output);
        }
        if (hr < 0 && AudioEndpointMonitor.IsDeviceInvalidation(hr))
        {
            if (Interlocked.Exchange(ref _deviceInvalidatedSignaled, 1) == 0)
                DeviceInvalidated?.Invoke(ActiveDeviceId);
        }
    }

    internal void StopImmediate()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _production.Cancel();
            if (_output != IntPtr.Zero) meow_audio_output_stop_immediate(_output);
        }
    }

    public async ValueTask DisposeAsync()
    {
        RegisteredWaitHandle? waitHandle;
        bool hadProducer;
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            waitHandle = _stateWaitHandle;
            _stateWaitHandle = null;
            hadProducer = _producerThread is not null;
        }

        _production.Cancel();
        Interlocked.Exchange(ref _renderWaiter, null)?.TrySetCanceled();
        Volatile.Read(ref _prebufferReady).TrySetCanceled();

        IntPtr h;
        lock (_gate)
        {
            h = _output;
            _output = IntPtr.Zero;
            if (h != IntPtr.Zero) meow_audio_output_stop_immediate(h);
        }

        if (hadProducer)
        {
            try { await _producerDone.Task.ConfigureAwait(false); }
            catch (OperationCanceledException) { }
            catch (Exception error)
            {
                if (DebugLog.IsEnabled)
                    DebugLog.Warn(DebugCategories.MusicPlayback, "audiokernel", "producer.dispose_failed", error: error);
            }
        }

        if (waitHandle is not null)
        {
            using var callbacksDone = new ManualResetEvent(false);
            if (waitHandle.Unregister(callbacksDone))
                await Task.Run(() => callbacksDone.WaitOne()).ConfigureAwait(false);
        }
        if (h != IntPtr.Zero)
        {
            meow_audio_output_destroy(h);
        }
        _readCts.Dispose();
        _pauseRequested.Dispose();
        _producerParked.Dispose();
        _resumeProducer.Dispose();
        _stateEvent.Dispose();
        _spaceAvailable.Dispose();
        _production.Dispose();
    }
}
