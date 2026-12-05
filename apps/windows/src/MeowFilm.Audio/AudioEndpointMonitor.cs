using System.Runtime.InteropServices;
using MeowFilm.Core.Debug;

namespace MeowFilm.Audio;

/// <summary>CoreAudio render endpoint change monitor backed by native meowfilm_audio_wasapi.</summary>
internal sealed partial class AudioEndpointMonitor : IDisposable
{
    private const uint EventDefaultChanged = 1;
    private const uint EventStateChanged = 2;
    private const uint EventAdded = 3;
    private const uint EventRemoved = 4;

    private const int AudclntEDeviceInvalidated = unchecked((int)0x88890004);
    private const int AudclntEDeviceInUse = unchecked((int)0x8889000A);
    private const int AudclntEEndpointCreateFailed = unchecked((int)0x8889000F);
    private const int AudclntEServiceNotRunning = unchecked((int)0x88890010);
    private const int AudclntEResourcesInvalidated = unchecked((int)0x88890026);
    private const int ErrorNotFound = unchecked((int)0x80070490);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void EndpointCallback(uint eventKind, IntPtr deviceId, IntPtr userData);

    [DllImport("meowfilm_audio_wasapi", CallingConvention = CallingConvention.Cdecl)]
    private static extern int meow_audio_endpoint_monitor_create(
        EndpointCallback callback,
        IntPtr userData,
        out IntPtr monitor);

    [DllImport("meowfilm_audio_wasapi", CallingConvention = CallingConvention.Cdecl)]
    private static extern void meow_audio_endpoint_monitor_destroy(IntPtr monitor);

    private readonly object _gate = new();
    private readonly EndpointCallback _callback;
    private IntPtr _monitor;
    private bool _disposed;

    internal event Action<string?>? DefaultRenderDeviceChanged;
    internal event Action<string>? RenderDeviceUnavailable;
    internal event Action<string>? RenderDeviceAvailable;

    internal AudioEndpointMonitor()
    {
        _callback = OnEndpointEvent;
    }

    internal static bool IsDeviceInvalidation(int hresult) => hresult is
        AudclntEDeviceInvalidated or
        AudclntEDeviceInUse or
        AudclntEEndpointCreateFailed or
        AudclntEServiceNotRunning or
        AudclntEResourcesInvalidated or
        ErrorNotFound;

    internal void Start()
    {
        lock (_gate)
        {
            if (_disposed || _monitor != IntPtr.Zero) return;
            try
            {
                AudioNativeLibrary.EnsureLoaded();
                int hr = meow_audio_endpoint_monitor_create(_callback, IntPtr.Zero, out var monitor);
                if (hr < 0 || monitor == IntPtr.Zero)
                {
                    if (DebugLog.IsEnabled)
                        DebugLog.Warn(DebugCategories.MusicPlayback, "audiokernel", "endpoint_monitor.start_failed",
                            new { hresult = hr });
                    return;
                }
                _monitor = monitor;
            }
            catch (Exception ex)
            {
                if (DebugLog.IsEnabled)
                    DebugLog.Warn(DebugCategories.MusicPlayback, "audiokernel", "endpoint_monitor.start_failed", error: ex);
            }
        }
    }

    public void Dispose()
    {
        IntPtr toDestroy;
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            toDestroy = _monitor;
            _monitor = IntPtr.Zero;
        }
        if (toDestroy != IntPtr.Zero)
        {
            meow_audio_endpoint_monitor_destroy(toDestroy);
        }
    }

    private void OnEndpointEvent(uint eventKind, IntPtr deviceIdPtr, IntPtr userData)
    {
        if (Volatile.Read(ref _disposed)) return;
        string? deviceId = deviceIdPtr == IntPtr.Zero ? null : Marshal.PtrToStringUni(deviceIdPtr);
        switch (eventKind)
        {
            case EventDefaultChanged:
                DefaultRenderDeviceChanged?.Invoke(deviceId);
                break;
            case EventStateChanged:
            case EventAdded:
                if (!string.IsNullOrEmpty(deviceId))
                    RenderDeviceAvailable?.Invoke(deviceId);
                break;
            case EventRemoved:
                if (!string.IsNullOrEmpty(deviceId))
                    RenderDeviceUnavailable?.Invoke(deviceId);
                break;
        }
    }
}
