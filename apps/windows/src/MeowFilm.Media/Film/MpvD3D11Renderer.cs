using System.Diagnostics;
using System.Runtime.InteropServices;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;

namespace MeowFilm.Media;

internal sealed class MpvD3D11Renderer : IAsyncDisposable
{
    private const uint D3D11CreateDeviceBgraSupport = 0x20;
    private const uint D3D11SdkVersion = 7;
    private const uint DxgiUsageRenderTargetOutput = 0x20;
    private const uint DxgiSwapEffectFlipDiscard = 4;
    private const uint DxgiScalingStretch = 0;
    private const uint DxgiAlphaIgnore = 3;
    private const uint DxgiFormatB8G8R8A8Unorm = 87;
    private const uint DxgiFormatR16G16B16A16Float = 10;
    private const uint FeatureLevel110 = 0xb000;
    private const uint D3DDriverTypeHardware = 1;
    private const uint D3DDriverTypeWarp = 5;
    private const uint MonitorDefaultToPrimary = 1;
    private const uint MonitorDefaultToNearest = 2;
    private const int DxgiColorSpaceRgbFullG2084NoneP2020 = 12;
    private const int DxgiErrorNotFound = unchecked((int)0x887A0002);
    private const int DxgiErrorDeviceRemoved = unchecked((int)0x887A0005);
    private const int DxgiErrorDeviceReset = unchecked((int)0x887A0007);

    private readonly MpvNative.RenderUpdateCallback updateCallback;
    private readonly AutoResetEvent update = new(false);
    private readonly CancellationTokenSource lifetime = new();
    private readonly Thread renderThread;
    private readonly IFilmVideoTarget target;
    private readonly Action<bool>? onDisplayHdrChanged;
    private readonly object targetGate = new();
    private readonly object failureGate = new();
    private readonly object pacingGate = new();
    private const int SwapChainBufferCount = 3;
    private const int FrameIntervalWindowSize = 120;
    private const uint D3D11CreateDeviceVideoSupport = 0x800;
    private static readonly object highResTimerGate = new();
    private static int highResTimerRefCount;
    private static bool timerPeriodActive;
    private readonly object swapChainGate = new();
    private readonly double[] frameIntervalsMs = new double[FrameIntervalWindowSize];
    private int frameIntervalCursor, frameIntervalCount;
    private double frameIntervalSumMs;
    private double expectedFrameMs = 1000.0 / 30.0;
    private long lastVideoFrameTimestamp;
    private long stutterFrameCount;
    private nint mpv;
    private nint renderContext;
    private nint device;
    private nint immediateContext;
    private nint dxgiDevice;
    private nint factory;
    private nint swapChain;
    private nint swapChain3;
    private nint backBuffer;
    private nint multithread;
    private TaskCompletionSource firstPresent = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private bool displayDirty;
    private bool targetSubscribed = true;
    private Task lastBind = Task.CompletedTask;
    private Task? disposal;
    private PresentDelegate present = null!;
    private FilmSurfaceDescription pendingTarget;
    private bool hasPendingTarget;
    private bool displayHdr;
    private nint lastHdrWindow;
    private (int Left, int Top) lastHdrOrigin;
    private int renderRequested;
    private int width, height;
    private int lastResizeWidth, lastResizeHeight;
    private double lastDipWidth, lastDipHeight;
    private float lastScaleX = 1, lastScaleY = 1;
    private volatile bool committed;
    private volatile bool playbackActive;
    private volatile bool disposed;
    private long submittedFrames;
    private Exception? renderFailure;

    internal MpvD3D11Renderer(nint handle, IFilmVideoTarget target, Action<bool>? onDisplayHdrChanged = null)
    {
        mpv = handle;
        this.target = target;
        this.onDisplayHdrChanged = onDisplayHdrChanged;
        updateCallback = _ => WakeupRender();
        target.TargetChanged += SurfaceChanged;
        renderThread = new Thread(RenderLoop) { IsBackground = true, Name = "meowfilm-mpv-d3d11" };
        renderThread.SetApartmentState(ApartmentState.MTA);
        try
        {
            CreateDevice();
            var initial = target.Describe();
            pendingTarget = initial;
            hasPendingTarget = true;
            displayHdr = QueryDisplayHdr(factory, initial.Window);
            lastHdrWindow = initial.Window;
            lastHdrOrigin = WindowOrigin(initial.Window);
            CreateSwapChain(initial, displayHdr);
            var init = new MpvNative.D3D11InitParams { Device = device };
            var api = Marshal.StringToCoTaskMemUTF8("d3d11");
            var initMemory = Marshal.AllocHGlobal(Marshal.SizeOf<MpvNative.D3D11InitParams>());
            try
            {
                Marshal.StructureToPtr(init, initMemory, false);
                nint advancedControlMemory = Marshal.AllocHGlobal(sizeof(int));
                try
                {
                    Marshal.WriteInt32(advancedControlMemory, 1);
                    var parameters = new[]
                    {
                        new MpvNative.RenderParam { Type = MpvNative.RenderParamApiType, Data = api },
                        new MpvNative.RenderParam { Type = MpvNative.RenderParamD3D11Init, Data = initMemory },
                        new MpvNative.RenderParam { Type = MpvNative.RenderParamAdvancedControl, Data = advancedControlMemory },
                        new MpvNative.RenderParam { Type = MpvNative.RenderParamInvalid }
                    };
                    MpvNative.Check(MpvNative.mpv_render_context_create(out renderContext, mpv, parameters));
                }
                finally { Marshal.FreeHGlobal(advancedControlMemory); }
            }
            finally
            {
                Marshal.FreeCoTaskMem(api);
                Marshal.FreeHGlobal(initMemory);
            }
            MpvNative.mpv_render_context_set_update_callback(renderContext, updateCallback, 0);
            renderThread.Start();
            update.Set();
        }
        catch
        {
            DisposeAsync().AsTask().GetAwaiter().GetResult();
            throw;
        }
    }

    internal bool DisplayHdr => Volatile.Read(ref displayHdr);
    internal IFilmVideoTarget Target => target;
    internal Exception? RenderFailure { get { lock (failureGate) return renderFailure; } }
    internal ulong SubmittedFrames => (ulong)Math.Max(0, Interlocked.Read(ref submittedFrames));
    internal Task FirstPresent => Volatile.Read(ref firstPresent).Task;

    internal void SetExpectedFps(double fps)
    {
        if (double.IsFinite(fps) && fps >= 1.0 && fps <= 240.0)
            Volatile.Write(ref expectedFrameMs, 1000.0 / fps);
    }

    internal (double? AvgFrameIntervalMs, double? MaxFrameIntervalMs, ulong StutterFrameCount) ReadFramePacingStats()
    {
        ulong stutters = (ulong)Math.Max(0, Interlocked.Read(ref stutterFrameCount));
        lock (pacingGate)
        {
            if (frameIntervalCount == 0) return (null, null, stutters);
            double max = 0;
            for (int i = 0; i < frameIntervalCount; i++)
                if (frameIntervalsMs[i] > max) max = frameIntervalsMs[i];
            return (frameIntervalSumMs / frameIntervalCount, max, stutters);
        }
    }

    internal static bool QueryDisplayHdr(nint hwnd)
    {
        var factoryId = new Guid("7b7166ec-21c7-44ae-b21a-c9ae321ae369");
        if (CreateDXGIFactory2(0, in factoryId, out nint tempFactory) < 0 || tempFactory == 0)
            return false;
        try { return QueryDisplayHdr(tempFactory, hwnd); }
        finally { Marshal.Release(tempFactory); }
    }

    private static bool QueryDisplayHdr(nint dxgiFactory, nint hwnd)
    {
        if (dxgiFactory == 0) return false;
        nint monitor = MonitorFromWindow(hwnd, hwnd != 0 ? MonitorDefaultToNearest : MonitorDefaultToPrimary);
        if (monitor == 0) return false;

        var factoryTable = Marshal.ReadIntPtr(dxgiFactory);
        var enumAdapters1 = Marshal.GetDelegateForFunctionPointer<EnumAdapters1Delegate>(Marshal.ReadIntPtr(factoryTable, 12 * IntPtr.Size));
        var output6Id = new Guid("068346e8-aaec-4b84-add7-137f513f77a1");

        for (uint adapterIndex = 0; ; adapterIndex++)
        {
            int hrAdapter = enumAdapters1(dxgiFactory, adapterIndex, out nint adapter);
            if (hrAdapter == DxgiErrorNotFound || hrAdapter < 0 || adapter == 0) break;
            try
            {
                var adapterTable = Marshal.ReadIntPtr(adapter);
                var enumOutputs = Marshal.GetDelegateForFunctionPointer<EnumOutputsDelegate>(Marshal.ReadIntPtr(adapterTable, 7 * IntPtr.Size));
                for (uint outputIndex = 0; ; outputIndex++)
                {
                    int hrOutput = enumOutputs(adapter, outputIndex, out nint output);
                    if (hrOutput == DxgiErrorNotFound || hrOutput < 0 || output == 0) break;
                    try
                    {
                        if (Marshal.QueryInterface(output, in output6Id, out nint output6) >= 0 && output6 != 0)
                        {
                            try
                            {
                                var output6Table = Marshal.ReadIntPtr(output6);
                                var getDesc1 = Marshal.GetDelegateForFunctionPointer<GetOutputDesc1Delegate>(Marshal.ReadIntPtr(output6Table, 27 * IntPtr.Size));
                                if (getDesc1(output6, out var desc) >= 0 && desc.AttachedToDesktop != 0 && desc.Monitor == monitor)
                                    return desc.ColorSpace == DxgiColorSpaceRgbFullG2084NoneP2020;
                            }
                            finally { Marshal.Release(output6); }
                        }
                    }
                    finally { Marshal.Release(output); }
                }
            }
            finally { Marshal.Release(adapter); }
        }
        return false;
    }

    private void CreateDevice()
    {
        uint[] levels = [FeatureLevel110];
        int hr = D3D11CreateDevice(0, D3DDriverTypeHardware, 0,
            D3D11CreateDeviceBgraSupport | D3D11CreateDeviceVideoSupport, levels, (uint)levels.Length,
            D3D11SdkVersion, out device, out _, out immediateContext);
        if (hr < 0)
        {
            hr = D3D11CreateDevice(0, D3DDriverTypeHardware, 0,
                D3D11CreateDeviceBgraSupport, levels, (uint)levels.Length,
                D3D11SdkVersion, out device, out _, out immediateContext);
        }
        if (hr < 0)
        {
            hr = D3D11CreateDevice(0, D3DDriverTypeWarp, 0,
                D3D11CreateDeviceBgraSupport, levels, (uint)levels.Length,
                D3D11SdkVersion, out device, out _, out immediateContext);
        }
        Marshal.ThrowExceptionForHR(hr);
        Marshal.ThrowExceptionForHR(Marshal.QueryInterface(immediateContext, in MpvNative.MultithreadIid, out multithread));
        var multiTable = Marshal.ReadIntPtr(multithread);
        var setProtected = Marshal.GetDelegateForFunctionPointer<SetMultithreadDelegate>(Marshal.ReadIntPtr(multiTable, 5 * IntPtr.Size));
        setProtected(multithread, 1);
        var dxgiDeviceId = new Guid("54ec77fa-1377-44e6-8c32-88fd5f44c84c");
        Marshal.ThrowExceptionForHR(Marshal.QueryInterface(device, in dxgiDeviceId, out dxgiDevice));
        var factoryId = new Guid("7b7166ec-21c7-44ae-b21a-c9ae321ae369");
        Marshal.ThrowExceptionForHR(CreateDXGIFactory2(0, in factoryId, out factory));
    }

    private void CreateSwapChain(FilmSurfaceDescription initial, bool hdr)
    {
        CreateConfiguredSwapChain(initial, hdr, out nint newSwapChain, out nint newSwapChain3,
            out nint newBackBuffer, out int resizedWidth, out int resizedHeight);
        lock (swapChainGate)
        {
            swapChain = newSwapChain;
            swapChain3 = newSwapChain3;
            CacheSwapChainFunctions();
        }
        backBuffer = newBackBuffer;
        width = resizedWidth;
        height = resizedHeight;
        lastResizeWidth = resizedWidth;
        lastResizeHeight = resizedHeight;
        lastDipWidth = initial.DipWidth;
        lastDipHeight = initial.DipHeight;
        lastScaleX = initial.ScaleX;
        lastScaleY = initial.ScaleY;
    }

    private void RebuildSwapChain(FilmSurfaceDescription next, bool hdr)
    {
        ReleaseTargets();
        ClearContextState();
        CreateConfiguredSwapChain(next, hdr, out nint newSwapChain, out nint newSwapChain3,
            out nint newBackBuffer, out int resizedWidth, out int resizedHeight);
        nint oldSwapChain3 = 0, oldSwapChain = 0, retained = 0;
        Task? bindTask = null;
        lock (swapChainGate)
        {
            oldSwapChain = swapChain;
            oldSwapChain3 = swapChain3;
            swapChain = newSwapChain;
            swapChain3 = newSwapChain3;
            CacheSwapChainFunctions();
            if (committed && !disposed)
            {
                retained = swapChain;
                Marshal.AddRef(retained);
                bindTask = lastBind = target.BindSwapChainAsync(retained);
            }
        }
        backBuffer = newBackBuffer;
        width = resizedWidth;
        height = resizedHeight;
        lastResizeWidth = resizedWidth;
        lastResizeHeight = resizedHeight;
        lastDipWidth = next.DipWidth;
        lastDipHeight = next.DipHeight;
        lastScaleX = next.ScaleX;
        lastScaleY = next.ScaleY;
        displayHdr = hdr;
        try { bindTask?.GetAwaiter().GetResult(); }
        finally
        {
            if (retained != 0) Marshal.Release(retained);
            if (oldSwapChain3 != 0) Marshal.Release(oldSwapChain3);
            if (oldSwapChain != 0) Marshal.Release(oldSwapChain);
        }
        Interlocked.Exchange(ref renderRequested, 1);
        onDisplayHdrChanged?.Invoke(hdr);
    }

    private void CreateConfiguredSwapChain(FilmSurfaceDescription initial, bool hdr,
        out nint newSwapChain, out nint newSwapChain3, out nint newBackBuffer,
        out int resizedWidth, out int resizedHeight)
    {
        newSwapChain = 0;
        newSwapChain3 = 0;
        newBackBuffer = 0;
        resizedWidth = Math.Max(1, initial.Visible && initial.Width > 0 ? initial.Width : 1);
        resizedHeight = Math.Max(1, initial.Visible && initial.Height > 0 ? initial.Height : 1);
        try
        {
            var description = MakeDescription(hdr);
            Marshal.ThrowExceptionForHR(CreateSwapChainForComposition(factory, device, ref description, out newSwapChain));
            var swapChain3Id = new Guid("94d99bdb-f1f8-4ab0-b236-7da0170edab1");
            Marshal.ThrowExceptionForHR(Marshal.QueryInterface(newSwapChain, in swapChain3Id, out newSwapChain3));
            SetColorSpace(newSwapChain3, hdr ? 1 : 0);
            var table = Marshal.ReadIntPtr(newSwapChain);
            var resize = Marshal.GetDelegateForFunctionPointer<ResizeBuffersDelegate>(Marshal.ReadIntPtr(table, 13 * IntPtr.Size));
            Marshal.ThrowExceptionForHR(resize(newSwapChain, SwapChainBufferCount, (uint)resizedWidth, (uint)resizedHeight, 0, 0));
            ApplyMatrixTransform(newSwapChain3, resizedWidth, resizedHeight, initial.DipWidth, initial.DipHeight);
            var textureId = new Guid("6f15aaf2-d208-4e89-9ab4-489535d34f9c");
            // libmpv's D3D11 FBO takes the ID3D11Texture2D itself, not an RTV.
            Marshal.ThrowExceptionForHR(GetBuffer(newSwapChain, 0, in textureId, out newBackBuffer));
        }
        catch
        {
            if (newBackBuffer != 0) Marshal.Release(newBackBuffer);
            newBackBuffer = 0;
            if (newSwapChain3 != 0) { Marshal.Release(newSwapChain3); newSwapChain3 = 0; }
            if (newSwapChain != 0) { Marshal.Release(newSwapChain); newSwapChain = 0; }
            throw;
        }
    }

    internal async Task CommitToTargetAsync(CancellationToken token, IFilmVideoTarget? expectedTarget = null)
    {
        Task? bindTask = null;
        nint retained = 0;
        lock (swapChainGate)
        {
            if (disposed || swapChain == 0) throw new ObjectDisposedException(nameof(MpvD3D11Renderer));
            if (!targetSubscribed)
            {
                target.TargetChanged += SurfaceChanged;
                targetSubscribed = true;
            }
            SurfaceChanged(null, EventArgs.Empty);
            bool alreadyCommitted = committed && (expectedTarget is null || ReferenceEquals(target, expectedTarget));
            if (!alreadyCommitted)
            {
                committed = true;
                retained = swapChain;
                Marshal.AddRef(retained);
                bindTask = lastBind = target.BindSwapChainAsync(retained);
            }
        }
        if (bindTask is not null)
        {
            try { await bindTask.ConfigureAwait(false); }
            finally { if (retained != 0) Marshal.Release(retained); }
        }
        token.ThrowIfCancellationRequested();
        RequestRedraw();
    }

    internal void SetActivePlayback(bool active)
    {
        if (playbackActive == active) return;
        playbackActive = active;
        WakeupRender();
    }

    internal void DetachTarget()
    {
        bool wasActive = playbackActive;
        playbackActive = false;
        lock (swapChainGate)
        {
            committed = false;
            if (targetSubscribed)
            {
                target.TargetChanged -= SurfaceChanged;
                targetSubscribed = false;
            }
        }
        if (wasActive) WakeupRender();
    }

    internal void ResetFirstPresent()
    {
        Volatile.Write(ref firstPresent, new(TaskCreationOptions.RunContinuationsAsynchronously));
        Interlocked.Exchange(ref lastVideoFrameTimestamp, 0);
        Interlocked.Exchange(ref stutterFrameCount, 0);
        lock (pacingGate)
        {
            frameIntervalCursor = 0;
            frameIntervalCount = 0;
            frameIntervalSumMs = 0;
        }
    }

    private void CacheSwapChainFunctions()
    {
        present = Marshal.GetDelegateForFunctionPointer<PresentDelegate>(Marshal.ReadIntPtr(Marshal.ReadIntPtr(swapChain), 8 * IntPtr.Size));
    }

    private void SurfaceChanged(object? sender, EventArgs args)
    {
        if (disposed) return;
        var next = target.Describe();
        var origin = next.Window != 0 ? WindowOrigin(next.Window) : default;
        lock (targetGate)
        {
            bool pureResize = next.Window == lastHdrWindow && origin == lastHdrOrigin &&
                next.ScaleX == lastScaleX && next.ScaleY == lastScaleY &&
                (next.Width != lastResizeWidth || next.Height != lastResizeHeight ||
                 next.DipWidth != lastDipWidth || next.DipHeight != lastDipHeight);
            pendingTarget = next;
            hasPendingTarget = true;
            if (!pureResize) displayDirty = true;
        }
        WakeupRender();
    }

    private void ApplyPendingTarget()
    {
        FilmSurfaceDescription next;
        bool refreshDisplay;
        lock (targetGate)
        {
            if (!hasPendingTarget) return;
            next = pendingTarget;
            hasPendingTarget = false;
            refreshDisplay = displayDirty;
            displayDirty = false;
        }
        if (!next.Visible || next.Width <= 0 || next.Height <= 0) return;
        var nextOrigin = next.Window != 0 ? WindowOrigin(next.Window) : default;
        bool hdrTargetChanged;
        lock (targetGate)
            hdrTargetChanged = refreshDisplay || next.Window != lastHdrWindow || nextOrigin != lastHdrOrigin;
        bool nextHdr = hdrTargetChanged ? QueryDisplayHdr(factory, next.Window) : displayHdr;
        if (hdrTargetChanged)
        {
            lock (targetGate) { lastHdrWindow = next.Window; lastHdrOrigin = nextOrigin; }
        }
        if (nextHdr != displayHdr)
        {
            RebuildSwapChain(next, nextHdr);
            return;
        }
        if (next.Width != lastResizeWidth || next.Height != lastResizeHeight || backBuffer == 0)
        {
            ResizeTargets(next.Width, next.Height, next.DipWidth, next.DipHeight);
            lastScaleX = next.ScaleX;
            lastScaleY = next.ScaleY;
            Interlocked.Exchange(ref renderRequested, 1);
        }
        else if (next.DipWidth != lastDipWidth || next.DipHeight != lastDipHeight ||
                 next.ScaleX != lastScaleX || next.ScaleY != lastScaleY)
        {
            lastDipWidth = next.DipWidth;
            lastDipHeight = next.DipHeight;
            lastScaleX = next.ScaleX;
            lastScaleY = next.ScaleY;
            ApplyMatrixTransform(swapChain3, width, height, next.DipWidth, next.DipHeight);
            Interlocked.Exchange(ref renderRequested, 1);
        }
    }

    private void ResizeTargets(int targetWidth, int targetHeight, double dipWidth, double dipHeight)
    {
        if (swapChain == 0) return;
        width = Math.Max(1, targetWidth);
        height = Math.Max(1, targetHeight);
        ReleaseTargets();
        ClearContextState();
        var table = Marshal.ReadIntPtr(swapChain);
        var resize = Marshal.GetDelegateForFunctionPointer<ResizeBuffersDelegate>(Marshal.ReadIntPtr(table, 13 * IntPtr.Size));
        Marshal.ThrowExceptionForHR(resize(swapChain, SwapChainBufferCount, (uint)width, (uint)height, 0, 0));
        var textureId = new Guid("6f15aaf2-d208-4e89-9ab4-489535d34f9c");
        // libmpv's D3D11 FBO takes the ID3D11Texture2D itself, not an RTV.
        Marshal.ThrowExceptionForHR(GetBuffer(swapChain, 0, in textureId, out backBuffer));
        lastResizeWidth = width;
        lastResizeHeight = height;
        lastDipWidth = dipWidth;
        lastDipHeight = dipHeight;
        ApplyMatrixTransform(swapChain3, width, height, dipWidth, dipHeight);
    }

    private static void ApplyMatrixTransform(nint targetSwapChain3, int bufferWidth, int bufferHeight,
        double dipWidth, double dipHeight)
    {
        if (targetSwapChain3 == 0 || dipWidth <= 0 || dipHeight <= 0 || bufferWidth <= 0 || bufferHeight <= 0) return;
        var matrix = new DxgiMatrix3x2
        {
            _11 = (float)(dipWidth / bufferWidth),
            _22 = (float)(dipHeight / bufferHeight)
        };
        var table = Marshal.ReadIntPtr(targetSwapChain3);
        var setMatrix = Marshal.GetDelegateForFunctionPointer<SetMatrixTransformDelegate>(
            Marshal.ReadIntPtr(table, 34 * IntPtr.Size));
        Marshal.ThrowExceptionForHR(setMatrix(targetSwapChain3, in matrix));
    }

    private void ClearContextState()
    {
        if (immediateContext == 0) return;
        var table = Marshal.ReadIntPtr(immediateContext);
        var clearState = Marshal.GetDelegateForFunctionPointer<ContextVoidDelegate>(Marshal.ReadIntPtr(table, 110 * IntPtr.Size));
        clearState(immediateContext);
        var flush = Marshal.GetDelegateForFunctionPointer<ContextVoidDelegate>(Marshal.ReadIntPtr(table, 111 * IntPtr.Size));
        flush(immediateContext);
    }

    private static void AcquireHighResTimer()
    {
        lock (highResTimerGate)
        {
            if (highResTimerRefCount++ != 0) return;
            try { timerPeriodActive = MpvNative.timeBeginPeriod(1) == 0; }
            catch (DllNotFoundException) { }
            catch (EntryPointNotFoundException) { }
            try
            {
                var state = new MpvNative.ProcessPowerThrottlingState
                {
                    Version = MpvNative.ProcessPowerThrottlingCurrentVersion,
                    ControlMask = MpvNative.ProcessPowerThrottlingIgnoreTimerResolution,
                    StateMask = 0
                };
                _ = MpvNative.SetProcessInformation(MpvNative.GetCurrentProcess(), MpvNative.ProcessPowerThrottling,
                    ref state, (uint)Marshal.SizeOf<MpvNative.ProcessPowerThrottlingState>());
            }
            catch (DllNotFoundException) { }
            catch (EntryPointNotFoundException) { }
        }
    }

    private static void ReleaseHighResTimer()
    {
        lock (highResTimerGate)
        {
            if (--highResTimerRefCount != 0) return;
            try
            {
                var state = new MpvNative.ProcessPowerThrottlingState
                {
                    Version = MpvNative.ProcessPowerThrottlingCurrentVersion,
                    ControlMask = 0,
                    StateMask = 0
                };
                _ = MpvNative.SetProcessInformation(MpvNative.GetCurrentProcess(), MpvNative.ProcessPowerThrottling,
                    ref state, (uint)Marshal.SizeOf<MpvNative.ProcessPowerThrottlingState>());
            }
            catch (DllNotFoundException) { }
            catch (EntryPointNotFoundException) { }
            if (timerPeriodActive)
            {
                try { _ = MpvNative.timeEndPeriod(1); }
                catch (DllNotFoundException) { }
                catch (EntryPointNotFoundException) { }
                timerPeriodActive = false;
            }
        }
    }

    private void SyncPlaybackBoost(bool wantActive, ref bool highResTimerAcquired, ref nint mmcssHandle)
    {
        if (wantActive)
        {
            if (mmcssHandle == 0)
            {
                uint taskIndex = 0;
                try { mmcssHandle = MpvNative.AvSetMmThreadCharacteristicsW("Playback", ref taskIndex); }
                catch (DllNotFoundException) { }
                catch (EntryPointNotFoundException) { }
            }
            if (!highResTimerAcquired)
            {
                AcquireHighResTimer();
                highResTimerAcquired = true;
            }
            if (renderThread.Priority != ThreadPriority.AboveNormal)
                renderThread.Priority = ThreadPriority.AboveNormal;
        }
        else
        {
            if (mmcssHandle != 0)
            {
                try { MpvNative.AvRevertMmThreadCharacteristics(mmcssHandle); }
                catch (DllNotFoundException) { }
                catch (EntryPointNotFoundException) { }
                mmcssHandle = 0;
            }
            if (highResTimerAcquired)
            {
                ReleaseHighResTimer();
                highResTimerAcquired = false;
            }
            if (renderThread.Priority != ThreadPriority.Normal)
                renderThread.Priority = ThreadPriority.Normal;
        }
    }

    private void RenderLoop()
    {
        nint frameInfoMemory = Marshal.AllocHGlobal(Marshal.SizeOf<MpvNative.RenderFrameInfo>());
        nint fboMemory = Marshal.AllocHGlobal(Marshal.SizeOf<MpvNative.D3D11Fbo>());
        nint blockForTargetTimeMemory = Marshal.AllocHGlobal(sizeof(int));
        nint mmcssHandle = 0;
        Marshal.WriteInt32(blockForTargetTimeMemory, 0);
        MpvNative.RenderParam[] parameters = [
            new() { Type = MpvNative.RenderParamD3D11Fbo, Data = fboMemory },
            new() { Type = MpvNative.RenderParamBlockForTargetTime, Data = blockForTargetTimeMemory },
            new() { Type = MpvNative.RenderParamInvalid }];
        bool highResTimerAcquired = false;
        try
        {
            while (!lifetime.IsCancellationRequested)
            {
                update.WaitOne();
                if (lifetime.IsCancellationRequested) break;
                SyncPlaybackBoost(!disposed && playbackActive && committed, ref highResTimerAcquired, ref mmcssHandle);
                try
                {
                    while (!lifetime.IsCancellationRequested)
                    {
                        SyncPlaybackBoost(!disposed && playbackActive && committed, ref highResTimerAcquired, ref mmcssHandle);
                        ApplyPendingTarget();
                        if (renderContext == 0 || swapChain == 0 || backBuffer == 0)
                        {
                            if (renderContext != 0) MpvNative.mpv_render_context_update(renderContext);
                            break;
                        }
                        bool redraw = Interlocked.Exchange(ref renderRequested, 0) != 0;
                        var updateFlags = MpvNative.mpv_render_context_update(renderContext);
                        bool hasMpvFrame = (updateFlags & 1) != 0;
                        if (!hasMpvFrame && !redraw) break;

                        bool videoFrame = false;
                        if (hasMpvFrame)
                        {
                            Marshal.WriteInt64(frameInfoMemory, 0);
                            Marshal.WriteInt64(frameInfoMemory, 8, 0);
                            MpvNative.Check(MpvNative.mpv_render_context_get_info(renderContext,
                                new MpvNative.RenderParam { Type = MpvNative.RenderParamNextFrameInfo, Data = frameInfoMemory }));
                            ulong frameFlags = unchecked((ulong)Marshal.ReadInt64(frameInfoMemory));
                            videoFrame = hasMpvFrame && (frameFlags & MpvNative.RenderFrameInfoPresent) != 0 &&
                                (frameFlags & MpvNative.RenderFrameInfoRedraw) == 0;
                        }
                        Marshal.WriteIntPtr(fboMemory, backBuffer);
                        MpvNative.Check(MpvNative.mpv_render_context_render(renderContext, parameters));
                        Marshal.ThrowExceptionForHR(present(swapChain, 0, 0));
                        if (hasMpvFrame) MpvNative.mpv_render_context_report_swap(renderContext);
                        if (videoFrame)
                        {
                            long nowTs = Stopwatch.GetTimestamp();
                            long prevTs = Interlocked.Exchange(ref lastVideoFrameTimestamp, nowTs);
                            if (prevTs > 0)
                            {
                                double dtMs = (nowTs - prevTs) * 1000.0 / Stopwatch.Frequency;
                                if (dtMs > 0 && dtMs <= 500.0)
                                {
                                    double stutterThreshold = Math.Max(50.0, 2.2 * Volatile.Read(ref expectedFrameMs));
                                    if (dtMs > stutterThreshold) Interlocked.Increment(ref stutterFrameCount);
                                    lock (pacingGate)
                                    {
                                        if (frameIntervalCount == frameIntervalsMs.Length)
                                            frameIntervalSumMs -= frameIntervalsMs[frameIntervalCursor];
                                        else
                                            frameIntervalCount++;
                                        frameIntervalsMs[frameIntervalCursor] = dtMs;
                                        frameIntervalSumMs += dtMs;
                                        frameIntervalCursor = (frameIntervalCursor + 1) % frameIntervalsMs.Length;
                                    }
                                }
                            }
                            Interlocked.Increment(ref submittedFrames);
                            if (Volatile.Read(ref firstPresent).TrySetResult()) MpvNative.mpv_wakeup(mpv);
                        }
                    }
                }
                catch (Exception error)
                {
                    var classified = ClassifyRenderFailure(error);
                    DebugLog.Error(DebugCategories.FilmPlayback, "mpv.d3d11", "render.failed", error: classified);
                    lock (failureGate) renderFailure = classified;
                    Volatile.Read(ref firstPresent).TrySetException(classified);
                    MpvNative.mpv_wakeup(mpv);
                    lifetime.Cancel();
                }
            }
        }
        finally
        {
            try
            {
                SyncPlaybackBoost(false, ref highResTimerAcquired, ref mmcssHandle);
            }
            finally
            {
                Marshal.FreeHGlobal(blockForTargetTimeMemory);
                Marshal.FreeHGlobal(frameInfoMemory);
                Marshal.FreeHGlobal(fboMemory);
            }
        }
    }

    private static PlaybackException ClassifyRenderFailure(Exception error) => error switch
    {
        PlaybackException existing => existing,
        COMException { HResult: DxgiErrorDeviceRemoved or DxgiErrorDeviceReset } com =>
            new PlaybackException(PlaybackError.FilmDeviceLost, com),
        _ => new PlaybackException(PlaybackError.FilmRenderFailed, error)
    };

    public ValueTask DisposeAsync()
    {
        lock (swapChainGate) return new(disposal ??= Task.Run(ReleaseAsync));
    }

    private async Task ReleaseAsync()
    {
        lock (swapChainGate)
        {
            if (disposed) return;
            disposed = true;
            if (targetSubscribed)
            {
                target.TargetChanged -= SurfaceChanged;
                targetSubscribed = false;
            }
        }
        lifetime.Cancel();
        update.Set();
        if (renderThread.IsAlive && Thread.CurrentThread != renderThread) renderThread.Join();
        if (renderContext != 0)
        {
            MpvNative.mpv_render_context_set_update_callback(renderContext, null, 0);
            MpvNative.mpv_render_context_free(renderContext);
            renderContext = 0;
        }
        nint oldSwapChain3 = 0, oldSwapChain = 0;
        bool clearTarget;
        lock (swapChainGate)
        {

            clearTarget = committed;
            committed = false;
            oldSwapChain3 = swapChain3;
            oldSwapChain = swapChain;
            swapChain3 = 0;
            swapChain = 0;
        }
        try
        {
            try { await lastBind.ConfigureAwait(false); }
            finally { if (clearTarget) await target.BindSwapChainAsync(0).ConfigureAwait(false); }
        }
        finally
        {
        ReleaseTargets();
        ClearContextState();
        foreach (nint value in new[] { oldSwapChain3, oldSwapChain, factory, immediateContext, multithread, dxgiDevice, device })
            if (value != 0) Marshal.Release(value);
        factory = immediateContext = multithread = dxgiDevice = device = 0;
        lock (swapChainGate) update.Dispose();
        lifetime.Dispose();
        }
    }

    private void ReleaseTargets()
    {
        if (backBuffer != 0) Marshal.Release(backBuffer);
        backBuffer = 0;
    }

    private static void SetColorSpace(nint swapChain, int colorSpace)
    {
        var table = Marshal.ReadIntPtr(swapChain);
        var check = Marshal.GetDelegateForFunctionPointer<CheckColorSpaceDelegate>(Marshal.ReadIntPtr(table, 37 * IntPtr.Size));
        var set = Marshal.GetDelegateForFunctionPointer<SetColorSpaceDelegate>(Marshal.ReadIntPtr(table, 38 * IntPtr.Size));
        Marshal.ThrowExceptionForHR(check(swapChain, colorSpace, out uint support));
        if ((support & 1) == 0) throw new PlaybackException(PlaybackError.NativeUnavailable);
        Marshal.ThrowExceptionForHR(set(swapChain, colorSpace));
    }

    private static SwapChainDescription1 MakeDescription(bool hdr) => new()
    {
        Width = 1, Height = 1,
        Format = hdr ? DxgiFormatR16G16B16A16Float : DxgiFormatB8G8R8A8Unorm,
        Stereo = 0, SampleDesc = new SampleDescription { Count = 1, Quality = 0 },
        BufferUsage = DxgiUsageRenderTargetOutput, BufferCount = SwapChainBufferCount,
        Scaling = DxgiScalingStretch, SwapEffect = DxgiSwapEffectFlipDiscard,
        AlphaMode = DxgiAlphaIgnore, Flags = 0
    };

    internal void WakeupRender()
    {
        lock (swapChainGate)
        {
            if (disposed) return;
            update.Set();
        }
    }

    internal void RequestRedraw()
    {
        lock (swapChainGate)
        {
            if (disposed) return;
            Interlocked.Exchange(ref renderRequested, 1);
            update.Set();
        }
    }

    [StructLayout(LayoutKind.Sequential)] private struct SampleDescription { internal uint Count, Quality; }
    [StructLayout(LayoutKind.Sequential)] private struct SwapChainDescription1
    {
        internal uint Width, Height, Format; internal int Stereo; internal SampleDescription SampleDesc;
        internal uint BufferUsage, BufferCount, Scaling, SwapEffect, AlphaMode, Flags;
    }
    [StructLayout(LayoutKind.Sequential)] private struct Rect { internal int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] private struct DxgiMatrix3x2
    {
        internal float _11, _12, _21, _22, _31, _32;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] private struct DxgiOutputDesc1
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] internal string DeviceName;
        internal Rect DesktopCoordinates;
        internal int AttachedToDesktop;
        internal int Rotation;
        internal nint Monitor;
        internal uint BitsPerColor;
        internal int ColorSpace;
        internal float RedPrimaryX, RedPrimaryY;
        internal float GreenPrimaryX, GreenPrimaryY;
        internal float BluePrimaryX, BluePrimaryY;
        internal float WhitePointX, WhitePointY;
        internal float MinLuminance, MaxLuminance, MaxFullFrameLuminance;
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int ResizeBuffersDelegate(nint swapChain, uint count, uint width, uint height, uint format, uint flags);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PresentDelegate(nint swapChain, uint interval, uint flags);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void ContextVoidDelegate(nint context);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int SetMultithreadDelegate(nint multithread, int enabled);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CheckColorSpaceDelegate(nint swapChain, int colorSpace, out uint support);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int SetColorSpaceDelegate(nint swapChain, int colorSpace);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int SetMatrixTransformDelegate(nint swapChain, in DxgiMatrix3x2 matrix);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int EnumAdapters1Delegate(nint factory, uint index, out nint adapter);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int EnumOutputsDelegate(nint adapter, uint index, out nint output);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int GetOutputDesc1Delegate(nint output, out DxgiOutputDesc1 desc);
    private static (int Left, int Top) WindowOrigin(nint hwnd) { GetWindowRect(hwnd, out var rect); return (rect.Left, rect.Top); }
    [StructLayout(LayoutKind.Sequential)] private struct WindowRect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool GetWindowRect(nint hwnd, out WindowRect rect);
    [DllImport("user32.dll")] private static extern nint MonitorFromWindow(nint hwnd, uint dwFlags);
    [DllImport("d3d11.dll")] private static extern int D3D11CreateDevice(nint adapter, uint driverType, nint software, uint flags,
        [In] uint[] featureLevels, uint featureLevelsCount, uint sdkVersion, out nint device, out uint featureLevel, out nint immediateContext);
    [DllImport("dxgi.dll", EntryPoint = "CreateDXGIFactory2")] private static extern int CreateDXGIFactory2(uint flags,
        in Guid iid, out nint factory);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CreateSwapChainDelegate(nint factory, nint device,
        ref SwapChainDescription1 description, nint restrictOutput, out nint swapChain);
    private static int CreateSwapChainForComposition(nint factory, nint device, ref SwapChainDescription1 description,
        out nint swapChain)
    {
        var factory2Id = new Guid("50c83a1c-e072-4c48-87b0-3630fa36a6d0");
        Marshal.ThrowExceptionForHR(Marshal.QueryInterface(factory, in factory2Id, out var factory2));
        try
        {
            var table = Marshal.ReadIntPtr(factory2);
            var create = Marshal.GetDelegateForFunctionPointer<CreateSwapChainDelegate>(Marshal.ReadIntPtr(table, 24 * IntPtr.Size));
            return create(factory2, device, ref description, 0, out swapChain);
        }
        finally { Marshal.Release(factory2); }
    }
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int GetBufferDelegate(nint swapChain, uint index, in Guid iid, out nint buffer);
    private static int GetBuffer(nint swapChain, uint index, in Guid iid, out nint buffer)
    {
        var table = Marshal.ReadIntPtr(swapChain);
        var get = Marshal.GetDelegateForFunctionPointer<GetBufferDelegate>(Marshal.ReadIntPtr(table, 9 * IntPtr.Size));
        return get(swapChain, index, in iid, out buffer);
    }
}
