using System.Runtime.InteropServices;
using System.Threading;

namespace MeowFilm.Media;

internal sealed class MpvD3D11Renderer : IDisposable
{
    private const uint D3D11CreateDeviceBgraSupport = 0x20;
    private const uint D3D11SdkVersion = 7;
    private const uint DxgiUsageRenderTargetOutput = 0x20;
    private const uint DxgiSwapEffectFlipSequential = 3;
    private const uint DxgiScalingStretch = 0;
    private const uint DxgiAlphaIgnore = 3;
    private const uint DxgiFormatB8G8R8A8Unorm = 87;
    private const uint DxgiFormatR16G16B16A16Float = 10;
    private const uint FeatureLevel110 = 0xb000;
    private const uint D3DDriverTypeHardware = 1;

    private readonly MpvNative.RenderUpdateCallback updateCallback;
    private readonly AutoResetEvent update = new(false);
    private readonly CancellationTokenSource lifetime = new();
    private readonly Thread renderThread;
    private readonly FilmVideoSurface surface;
    private readonly object renderGate = new();
    private nint mpv;
    private nint renderContext;
    private nint device;
    private nint immediateContext;
    private nint dxgiDevice;
    private nint factory;
    private nint swapChain;
    private nint swapChain3;
    private readonly nint[] backBuffers = new nint[2];
    private nint multithread;
    private readonly string backend;
    private readonly TaskCompletionSource firstPresent = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private int renderRequested;
    private int width, height;
    private int lastResizeWidth, lastResizeHeight;
    private bool disposed;
    private long submittedFrames;
    private Exception? renderFailure;
    private readonly object failureGate = new();

    internal MpvD3D11Renderer(nint handle, FilmVideoSurface surface, string backend)
    {
        mpv = handle;
        this.surface = surface;
        this.backend = backend;
        updateCallback = _ => { Interlocked.Exchange(ref renderRequested, 1); update.Set(); };
        surface.TargetChanged += SurfaceChanged;
        renderThread = new Thread(RenderLoop) { IsBackground = true, Name = "meowfilm-mpv-d3d11" };
        renderThread.SetApartmentState(ApartmentState.MTA);
        try
        {
            surface.VerifyAccess();
            CreateDevice();
            CreateSwapChain(surface, backend);
            var init = new MpvNative.D3D11InitParams { Device = device };
            var api = Marshal.StringToCoTaskMemUTF8("d3d11");
            var initMemory = Marshal.AllocHGlobal(Marshal.SizeOf<MpvNative.D3D11InitParams>());
            try
            {
                Marshal.StructureToPtr(init, initMemory, false);
                var parameters = new[]
                {
                    new MpvNative.RenderParam { Type = MpvNative.RenderParamApiType, Data = api },
                    new MpvNative.RenderParam { Type = MpvNative.RenderParamD3D11Init, Data = initMemory },
                    new MpvNative.RenderParam { Type = MpvNative.RenderParamInvalid }
                };
                MpvNative.Check(MpvNative.mpv_render_context_create(out renderContext, mpv, parameters));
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
            Dispose();
            throw;
        }
    }

    internal Exception? RenderFailure { get { lock (failureGate) return renderFailure; } }
    internal ulong SubmittedFrames => (ulong)Math.Max(0, Interlocked.Read(ref submittedFrames));
    internal Task FirstPresent => firstPresent.Task;

    private void CreateDevice()
    {
        uint[] levels = [FeatureLevel110];
        int hr = D3D11CreateDevice(0, D3DDriverTypeHardware, 0,
            D3D11CreateDeviceBgraSupport, levels, (uint)levels.Length,
            D3D11SdkVersion, out device, out _, out immediateContext);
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

    private void CreateSwapChain(FilmVideoSurface surface, string backend)
    {
        var description = MakeDescription(backend);
        Marshal.ThrowExceptionForHR(CreateSwapChainForComposition(factory, device, ref description, out swapChain));
        surface.BindSwapchain(swapChain);
        var swapChain3Id = new Guid("94d99bdb-f1f8-4ab0-b236-7da0170edab1");
        Marshal.ThrowExceptionForHR(Marshal.QueryInterface(swapChain, in swapChain3Id, out swapChain3));
        SetColorSpace(swapChain3, backend == "hdr" ? 1 : 0);
        var target = surface.Describe();
        width = Math.Max(1, target.Width);
        height = Math.Max(1, target.Height);
        Resize(surface);
    }

    private void SurfaceChanged(object? sender, EventArgs args)
    {
        if (disposed) return;
        if (surface.Queue.HasThreadAccess) { try { Resize(surface); } catch (Exception error) { lock (failureGate) renderFailure = error; } }
        else _ = surface.ResizeAsync(() => Resize(surface)).ContinueWith(task =>
        {
            if (task.Exception is { } error) lock (failureGate) renderFailure = error.GetBaseException();
        }, TaskScheduler.Default);
    }

    internal void Resize(FilmVideoSurface surface)
    {
        if (swapChain == 0) return;
        var target = surface.Describe();
        if (!target.Visible || target.Width == 0 || target.Height == 0) return;
        if (target.Width == lastResizeWidth && target.Height == lastResizeHeight && backBuffers[0] != 0 && backBuffers[1] != 0) return;
        lock (renderGate)
        {
            width = target.Width; height = target.Height;
            ReleaseTargets();
            var table = Marshal.ReadIntPtr(swapChain);
            var resize = Marshal.GetDelegateForFunctionPointer<ResizeBuffersDelegate>(Marshal.ReadIntPtr(table, 13 * IntPtr.Size));
            Marshal.ThrowExceptionForHR(resize(swapChain, 0, (uint)width, (uint)height, 0, 0));
            var textureId = new Guid("6f15aaf2-d208-4e89-9ab4-489535d34f9c");
            // libmpv's D3D11 FBO takes the ID3D11Texture2D itself, not an RTV.
            for (uint index = 0; index < backBuffers.Length; index++)
            {
                Marshal.ThrowExceptionForHR(GetBuffer(swapChain, index, in textureId, out backBuffers[index]));
            }
            lastResizeWidth = width; lastResizeHeight = height;
        }
        NotifyUpdate();
    }

    private void RenderLoop()
    {
        while (!lifetime.IsCancellationRequested)
        {
            update.WaitOne(32);
            if (lifetime.IsCancellationRequested || renderContext == 0 || swapChain == 0) continue;
            try
            {
                lock (renderGate)
                {
                    if (backBuffers[0] == 0 || backBuffers[1] == 0) continue;
                    bool redraw = Interlocked.Exchange(ref renderRequested, 0) != 0;
                    var updateFlags = MpvNative.mpv_render_context_update(renderContext);
                    if ((updateFlags & 1) == 0 && !redraw) continue;
                    var frameInfoMemory = Marshal.AllocHGlobal(Marshal.SizeOf<MpvNative.RenderFrameInfo>());
                    MpvNative.RenderFrameInfo frameInfo;
                    try
                    {
                        Marshal.StructureToPtr(new MpvNative.RenderFrameInfo(), frameInfoMemory, false);
                        MpvNative.Check(MpvNative.mpv_render_context_get_info(renderContext,
                            new MpvNative.RenderParam { Type = MpvNative.RenderParamNextFrameInfo, Data = frameInfoMemory }));
                        frameInfo = Marshal.PtrToStructure<MpvNative.RenderFrameInfo>(frameInfoMemory);
                    }
                    finally { Marshal.FreeHGlobal(frameInfoMemory); }
                    bool videoFrame = (frameInfo.Flags & MpvNative.RenderFrameInfoPresent) != 0 &&
                        (frameInfo.Flags & MpvNative.RenderFrameInfoRedraw) == 0;
                    var swapChainTable = Marshal.ReadIntPtr(swapChain3);
                    var getIndex = Marshal.GetDelegateForFunctionPointer<GetCurrentBackBufferIndexDelegate>(Marshal.ReadIntPtr(swapChainTable, 36 * IntPtr.Size));
                    uint backBufferIndex = getIndex(swapChain3);
                    var fbo = new MpvNative.D3D11Fbo
                    {
                        Texture = backBuffers[(int)backBufferIndex]
                    };
                    var fboMemory = Marshal.AllocHGlobal(Marshal.SizeOf<MpvNative.D3D11Fbo>());
                    try
                    {
                        Marshal.StructureToPtr(fbo, fboMemory, false);
                        var parameters = new[]
                        {
                            new MpvNative.RenderParam { Type = MpvNative.RenderParamD3D11Fbo, Data = fboMemory },
                            new MpvNative.RenderParam { Type = MpvNative.RenderParamInvalid }
                        };
                        MpvNative.Check(MpvNative.mpv_render_context_render(renderContext, parameters));
                        var table = Marshal.ReadIntPtr(swapChain);
                        var present = Marshal.GetDelegateForFunctionPointer<PresentDelegate>(Marshal.ReadIntPtr(table, 8 * IntPtr.Size));
                        Marshal.ThrowExceptionForHR(present(swapChain, 1, 0));
                        MpvNative.mpv_render_context_report_swap(renderContext);
                        if (videoFrame)
                        {
                            Interlocked.Increment(ref submittedFrames);
                            firstPresent.TrySetResult();
                        }
                    }
                    finally { Marshal.FreeHGlobal(fboMemory); }
                }
            }
            catch (Exception error)
            {
                lock (failureGate) renderFailure = error;
                lifetime.Cancel();
            }
        }
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        lifetime.Cancel(); update.Set();
        if (renderThread.IsAlive && Thread.CurrentThread != renderThread) renderThread.Join();
        if (renderContext != 0) { MpvNative.mpv_render_context_set_update_callback(renderContext, null, 0); MpvNative.mpv_render_context_free(renderContext); renderContext = 0; }
        surface.BindSwapchainAsync(0).GetAwaiter().GetResult();
        surface.TargetChanged -= SurfaceChanged;
        lock (renderGate) ReleaseTargets();
        foreach (nint value in new[] { swapChain3, swapChain, factory, immediateContext, multithread, dxgiDevice, device }) if (value != 0) Marshal.Release(value);
        swapChain3 = swapChain = factory = immediateContext = multithread = dxgiDevice = device = 0;
        update.Dispose(); lifetime.Dispose();
    }

    private void ReleaseTargets()
    {
        for (int i = 0; i < backBuffers.Length; i++)
        {
            if (backBuffers[i] != 0) Marshal.Release(backBuffers[i]);
            backBuffers[i] = 0;
        }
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

    private static SwapChainDescription1 MakeDescription(string backend) => new()
    {
        Width = 1, Height = 1,
        Format = backend == "sdr" ? DxgiFormatB8G8R8A8Unorm : DxgiFormatR16G16B16A16Float,
        Stereo = 0, SampleDesc = new SampleDescription { Count = 1, Quality = 0 },
        BufferUsage = DxgiUsageRenderTargetOutput, BufferCount = 2,
        Scaling = DxgiScalingStretch, SwapEffect = DxgiSwapEffectFlipSequential,
        AlphaMode = DxgiAlphaIgnore, Flags = 0
    };

    internal void NotifyUpdate() { Interlocked.Exchange(ref renderRequested, 1); update.Set(); }


    [StructLayout(LayoutKind.Sequential)] private struct SampleDescription { internal uint Count, Quality; }
    [StructLayout(LayoutKind.Sequential)] private struct SwapChainDescription1
    {
        internal uint Width, Height, Format; internal int Stereo; internal SampleDescription SampleDesc;
        internal uint BufferUsage, BufferCount, Scaling, SwapEffect, AlphaMode, Flags;
    }
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int ResizeBuffersDelegate(nint swapChain, uint count, uint width, uint height, uint format, uint flags);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PresentDelegate(nint swapChain, uint interval, uint flags);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int SetMultithreadDelegate(nint multithread, int enabled);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CheckColorSpaceDelegate(nint swapChain, int colorSpace, out uint support);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int SetColorSpaceDelegate(nint swapChain, int colorSpace);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int GetColorSpaceDelegate(nint swapChain, out int colorSpace);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate uint GetCurrentBackBufferIndexDelegate(nint swapChain);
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
