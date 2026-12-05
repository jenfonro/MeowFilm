using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Microsoft.Graphics.DirectX;
using Microsoft.UI.Composition;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml.Media;
using SkiaSharp;
using Windows.Graphics;
using Windows.UI;
using WinRT;

namespace MeowFilm.Desktop.Artwork;

/// <summary>
/// Immutable premultiplied BGRA pixels staged in unmanaged memory off the .NET LOH,
/// uploaded once into a GPU CompositionMipmapSurface with full linear mipmap chain.
/// </summary>
public sealed unsafe class ArtworkPixels
{
    private static readonly SKSamplingOptions LinearMipmapSampling = new(SKFilterMode.Linear, SKMipmapMode.Linear);
    private static readonly SKSamplingOptions LinearDownsampleSampling = new(SKFilterMode.Linear, SKMipmapMode.None);

    private IntPtr stagingPtr;
    private readonly int byteCount;
    private CompositionMipmapSurface? mipmap;
    private (Brush Raw, Brush Palette, Brush Top)? paletteBrushes;
    private DispatcherQueue? dispatcher;

    public int PixelWidth { get; }
    public int PixelHeight { get; }
    internal long Cost => byteCount;
    internal (Color Raw, Color Palette, Color Top, bool HasTopPalette) Palettes { get; }

    internal ArtworkPixels(int width, int height, IntPtr ownedNativePixels, int byteCount)
    {
        PixelWidth = width;
        PixelHeight = height;
        this.byteCount = byteCount;
        stagingPtr = ownedNativePixels;
        Palettes = Sample(new ReadOnlySpan<byte>((void*)ownedNativePixels, byteCount));
    }

    internal void ReleaseStaging()
    {
        IntPtr prior = Interlocked.Exchange(ref stagingPtr, IntPtr.Zero);
        if (prior != IntPtr.Zero)
        {
            NativeMemory.Free((void*)prior);
            GC.SuppressFinalize(this);
        }
    }

    ~ArtworkPixels()
    {
        IntPtr prior = Interlocked.Exchange(ref stagingPtr, IntPtr.Zero);
        if (prior != IntPtr.Zero) NativeMemory.Free((void*)prior);
    }

    private void CheckThread(DispatcherQueue uiDispatcher)
    {
        if (!uiDispatcher.HasThreadAccess)
            throw new InvalidOperationException("Artwork presentation requires its UI thread.");
        if (dispatcher is not null && !dispatcher.HasThreadAccess)
            throw new InvalidOperationException("Artwork cannot share a composition surface between UI threads.");
        dispatcher ??= uiDispatcher;
    }

    public CompositionMipmapSurface GetMipmapSurface(Compositor compositor, DispatcherQueue uiDispatcher)
    {
        ArgumentNullException.ThrowIfNull(compositor);
        CheckThread(uiDispatcher);
        if (mipmap is not null) return mipmap;

        IntPtr ptr = Interlocked.Exchange(ref stagingPtr, IntPtr.Zero);
        if (ptr == IntPtr.Zero)
            throw new InvalidOperationException("Artwork pixels are unavailable.");

        try
        {
            var device = CompositionGraphicsHost.ForCompositor(compositor);
            var surface = device.CreateMipmapSurface(
                new SizeInt32(PixelWidth, PixelHeight),
                DirectXPixelFormat.B8G8R8A8UIntNormalized,
                DirectXAlphaMode.Premultiplied);
            UploadMipmapChain(device, surface, (byte*)ptr, PixelWidth, PixelHeight);
            Volatile.Write(ref mipmap, surface);
            return surface;
        }
        finally
        {
            NativeMemory.Free((void*)ptr);
            GC.SuppressFinalize(this);
        }
    }

    private static void UploadMipmapChain(
        CompositionGraphicsHost host,
        CompositionMipmapSurface mipSurface,
        byte* basePixels,
        int width,
        int height)
    {
        uint levelCount = mipSurface.LevelCount;
        using (var level0 = mipSurface.GetDrawingSurfaceForLevel(0))
            host.UploadSurface(level0, basePixels, width, height);

        if (levelCount <= 1) return;

        int maxW = Math.Max(1, width >> 1);
        int maxH = Math.Max(1, height >> 1);
        byte* scratch = (byte*)NativeMemory.Alloc((nuint)checked(maxW * maxH * 4));
        try
        {
            var baseInfo = new SKImageInfo(width, height, SKColorType.Bgra8888, SKAlphaType.Premul);
            using var basePixmap = new SKPixmap(baseInfo, (IntPtr)basePixels, width * 4);
            for (uint level = 1; level < levelCount; level++)
            {
                int lw = Math.Max(1, width >> (int)level);
                int lh = Math.Max(1, height >> (int)level);
                var levelInfo = new SKImageInfo(lw, lh, SKColorType.Bgra8888, SKAlphaType.Premul);
                using var levelPixmap = new SKPixmap(levelInfo, (IntPtr)scratch, lw * 4);
                if (!basePixmap.ScalePixels(levelPixmap, LinearDownsampleSampling))
                    throw new InvalidDataException("MIPMAP_SCALE_FAILED");
                using var drawingSurface = mipSurface.GetDrawingSurfaceForLevel(level);
                host.UploadSurface(drawingSurface, scratch, lw, lh);
            }
        }
        finally
        {
            NativeMemory.Free(scratch);
        }
    }

    internal static IntPtr DecodeToNativeBgra(SKCodec codec, SKSizeI decodeSize, int width, int height, out int byteCount)
    {
        var decodedInfo = new SKImageInfo(decodeSize.Width, decodeSize.Height, SKColorType.Bgra8888, SKAlphaType.Premul);
        var targetInfo = new SKImageInfo(width, height, SKColorType.Bgra8888, SKAlphaType.Premul);
        byteCount = checked(width * height * 4);
        if (decodeSize.Width == width && decodeSize.Height == height)
        {
            byte* staged = (byte*)NativeMemory.Alloc((nuint)byteCount);
            try
            {
                if (codec.GetPixels(targetInfo, (IntPtr)staged) != SKCodecResult.Success)
                    throw new InvalidDataException("IMAGE_DECODE_FAILED");
                IntPtr taken = (IntPtr)staged;
                staged = null;
                return taken;
            }
            finally { if (staged is not null) NativeMemory.Free(staged); }
        }
        int decodedBytes = checked(decodeSize.Width * decodeSize.Height * 4);
        byte* decoded = (byte*)NativeMemory.Alloc((nuint)decodedBytes);
        try
        {
            if (codec.GetPixels(decodedInfo, (IntPtr)decoded) != SKCodecResult.Success)
                throw new InvalidDataException("IMAGE_DECODE_FAILED");
            byte* scaled = (byte*)NativeMemory.Alloc((nuint)byteCount);
            try
            {
                using var srcPixmap = new SKPixmap(decodedInfo, (IntPtr)decoded, decodeSize.Width * 4);
                using var dstPixmap = new SKPixmap(targetInfo, (IntPtr)scaled, width * 4);
                if (!srcPixmap.ScalePixels(dstPixmap, LinearMipmapSampling))
                    throw new InvalidDataException("IMAGE_DECODE_FAILED");
                IntPtr taken = (IntPtr)scaled;
                scaled = null;
                return taken;
            }
            finally { if (scaled is not null) NativeMemory.Free(scaled); }
        }
        finally { if (decoded is not null) NativeMemory.Free(decoded); }
    }

    internal (Brush Raw, Brush Palette, Brush Top) GetPaletteBrushes(DispatcherQueue uiDispatcher)
    {
        CheckThread(uiDispatcher);
        return paletteBrushes ??= (
            new SolidColorBrush(Palettes.Raw),
            new SolidColorBrush(Palettes.Palette),
            new SolidColorBrush(Palettes.Top));
    }

    private (Color Raw, Color Palette, Color Top, bool HasTopPalette) Sample(ReadOnlySpan<byte> data)
    {
        (double Red, double Green, double Blue, long Weight, int Count) Average(ReadOnlySpan<byte> span, int rows)
        {
            long r = 0, g = 0, b = 0, weight = 0; int count = PixelWidth * rows;
            for (int offset = 0; offset < count * 4; offset += 4)
            { b += span[offset]; g += span[offset + 1]; r += span[offset + 2]; weight += span[offset + 3]; }
            return weight == 0 ? (0, 0, 0, 0, count) : (r * 255d / weight, g * 255d / weight, b * 255d / weight, weight, count);
        }
        static Color ColorOf(double red, double green, double blue, double factor = 1, byte alpha = 255) =>
            Color.FromArgb(alpha, (byte)Math.Clamp(red * factor, 0, 255), (byte)Math.Clamp(green * factor, 0, 255), (byte)Math.Clamp(blue * factor, 0, 255));
        var fallback = Color.FromArgb(255, 105, 105, 105);
        var all = Average(data, PixelHeight);
        if (all.Weight == 0) return (fallback, fallback, fallback, false);
        double scale = Math.Min(1, 105 / Math.Max(1, .2126 * all.Red + .7152 * all.Green + .0722 * all.Blue));
        var top = Average(data, Math.Max(1, (int)Math.Ceiling(PixelHeight * .375)));
        byte alpha = (byte)Math.Clamp((int)Math.Round((double)top.Weight / top.Count, MidpointRounding.AwayFromZero), 0, 255);
        return (ColorOf(all.Red, all.Green, all.Blue), ColorOf(all.Red, all.Green, all.Blue, scale),
            top.Weight == 0 ? fallback : ColorOf(top.Red, top.Green, top.Blue, alpha: alpha), top.Weight > 0);
    }
}

/// <summary>
/// Device-level shared CompositionGraphicsDevice + D3D11/D2D1 upload bridge with deterministic TDR recovery.
/// </summary>
internal sealed unsafe class CompositionGraphicsHost
{
    private const uint D3D11CreateDeviceBgraSupport = 0x20;
    private const uint D3D11SdkVersion = 7;
    private const uint D3DDriverTypeHardware = 1;
    private const uint D3DDriverTypeWarp = 5;

    private static readonly Guid IidCompositorInterop = new("fab19398-6d19-4d8a-b752-8f096c396069");
    private static readonly Guid IidCompositionGraphicsDeviceInterop = new("4afa8030-bc70-4b0c-b1c7-6e69f933dc83");
    private static readonly Guid IidCompositionDrawingSurfaceInterop = new("2d6355c2-ad57-4eae-92e4-4c3eff65d578");
    private static readonly Guid IidDxgiDevice = new("54ec77fa-1377-44e6-8c32-88fd5f44c84c");
    private static readonly Guid IidDxgiSurface = new("cafcb56c-6ac3-4889-bf47-9e23bbd260ec");
    private static readonly Guid IidDxgiSurface2 = new("aba496dd-b617-4cb8-a866-bc44d7eb1fa2");
    private static readonly Guid IidD3D11Texture2D = new("6f15aaf2-d208-4e89-9ab4-489535d34f9c");
    private static readonly Guid IidD2D1Factory1 = new("bb12d362-daee-4b9a-aa1d-14ba401cfa1f");

    private static readonly ConditionalWeakTable<Compositor, CompositionGraphicsHost> Hosts = new();

    private readonly CompositionGraphicsDevice graphicsDevice;
    private readonly List<WeakReference<ArtworkImage>> mountedImages = [];
    private IntPtr d3dDevice;
    private IntPtr d3dContext;
    private IntPtr d2dFactory;
    private IntPtr d2dDevice;

    private CompositionGraphicsHost(Compositor compositor)
    {
        CreateNativeDevices(out d3dDevice, out d3dContext, out d2dFactory, out d2dDevice);
        graphicsDevice = CreateCompositionGraphicsDevice(compositor, d2dDevice);
        graphicsDevice.RenderingDeviceReplaced += OnRenderingDeviceReplaced;
    }

    internal static CompositionGraphicsHost ForCompositor(Compositor compositor) =>
        Hosts.GetValue(compositor, static c => new CompositionGraphicsHost(c));

    internal static void RegisterMounted(Compositor compositor, ArtworkImage image)
    {
        var host = ForCompositor(compositor);
        for (int i = host.mountedImages.Count - 1; i >= 0; i--)
        {
            if (!host.mountedImages[i].TryGetTarget(out var target))
                host.mountedImages.RemoveAt(i);
            else if (ReferenceEquals(target, image))
                return;
        }
        host.mountedImages.Add(new WeakReference<ArtworkImage>(image));
    }

    internal static void UnregisterMounted(Compositor compositor, ArtworkImage image)
    {
        if (!Hosts.TryGetValue(compositor, out var host)) return;
        for (int i = host.mountedImages.Count - 1; i >= 0; i--)
        {
            if (!host.mountedImages[i].TryGetTarget(out var target) || ReferenceEquals(target, image))
                host.mountedImages.RemoveAt(i);
        }
    }

    internal CompositionMipmapSurface CreateMipmapSurface(SizeInt32 size, DirectXPixelFormat pixelFormat, DirectXAlphaMode alphaMode) =>
        graphicsDevice.CreateMipmapSurface(size, pixelFormat, alphaMode);

    internal void UploadSurface(CompositionDrawingSurface surface, byte* pixels, int width, int height)
    {
        if (surface is not IWinRTObject { NativeObject.ThisPtr: var surfacePtr } || surfacePtr == IntPtr.Zero)
            throw new InvalidOperationException("CompositionDrawingSurface native pointer is unavailable.");

        Guid interopIid = IidCompositionDrawingSurfaceInterop;
        Marshal.ThrowExceptionForHR(Marshal.QueryInterface(surfacePtr, in interopIid, out IntPtr interop));
        try
        {
            Guid dxgiSurfaceIid = IidDxgiSurface;
            Point offset;
            IntPtr dxgiSurface = IntPtr.Zero;
            int hr = ((delegate* unmanaged[Stdcall]<IntPtr, IntPtr, Guid*, IntPtr*, Point*, int>)(*(IntPtr**)interop)[3])(
                interop, IntPtr.Zero, &dxgiSurfaceIid, &dxgiSurface, &offset);
            Marshal.ThrowExceptionForHR(hr);
            try
            {
                UploadDxgiSurface(dxgiSurface, offset.X, offset.Y, pixels, width, height);
            }
            finally
            {
                if (dxgiSurface != IntPtr.Zero) Marshal.Release(dxgiSurface);
                Marshal.ThrowExceptionForHR(((delegate* unmanaged[Stdcall]<IntPtr, int>)(*(IntPtr**)interop)[4])(interop));
            }
        }
        finally
        {
            Marshal.Release(interop);
        }
    }

    private void UploadDxgiSurface(IntPtr dxgiSurface, int offsetX, int offsetY, byte* pixels, int width, int height)
    {
        IntPtr texture = IntPtr.Zero;
        uint subresource = 0;
        Guid texIid = IidD3D11Texture2D;
        int hr = Marshal.QueryInterface(dxgiSurface, in texIid, out texture);
        if (hr != 0)
        {
            Guid surf2Iid = IidDxgiSurface2;
            Marshal.ThrowExceptionForHR(Marshal.QueryInterface(dxgiSurface, in surf2Iid, out IntPtr dxgiSurface2));
            try
            {
                Marshal.ThrowExceptionForHR(
                    ((delegate* unmanaged[Stdcall]<IntPtr, Guid*, IntPtr*, uint*, int>)(*(IntPtr**)dxgiSurface2)[13])(
                        dxgiSurface2, &texIid, &texture, &subresource));
            }
            finally { Marshal.Release(dxgiSurface2); }
        }
        try
        {
            var box = new D3D11Box
            {
                Left = (uint)offsetX,
                Top = (uint)offsetY,
                Front = 0,
                Right = (uint)(offsetX + width),
                Bottom = (uint)(offsetY + height),
                Back = 1
            };
            uint rowPitch = checked((uint)(width * 4));
            ((delegate* unmanaged[Stdcall]<IntPtr, IntPtr, uint, D3D11Box*, void*, uint, uint, void>)(*(IntPtr**)d3dContext)[48])(
                d3dContext, texture, subresource, &box, pixels, rowPitch, 0);
        }
        finally
        {
            if (texture != IntPtr.Zero) Marshal.Release(texture);
        }
    }

    private void OnRenderingDeviceReplaced(CompositionGraphicsDevice sender, RenderingDeviceReplacedEventArgs args)
    {
        ReleaseNativeDevices();
        CreateNativeDevices(out d3dDevice, out d3dContext, out d2dFactory, out d2dDevice);

        if (sender is IWinRTObject { NativeObject.ThisPtr: var gdPtr } && gdPtr != IntPtr.Zero)
        {
            Guid gdInteropIid = IidCompositionGraphicsDeviceInterop;
            if (Marshal.QueryInterface(gdPtr, in gdInteropIid, out IntPtr gdInterop) == 0)
            {
                try
                {
                    Marshal.ThrowExceptionForHR(
                        ((delegate* unmanaged[Stdcall]<IntPtr, IntPtr, int>)(*(IntPtr**)gdInterop)[4])(gdInterop, d2dDevice));
                }
                finally { Marshal.Release(gdInterop); }
            }
        }

        var services = new HashSet<ArtworkService>();
        var activeImages = new List<ArtworkImage>(mountedImages.Count);
        for (int i = mountedImages.Count - 1; i >= 0; i--)
        {
            if (!mountedImages[i].TryGetTarget(out var img))
            {
                mountedImages.RemoveAt(i);
                continue;
            }
            activeImages.Add(img);
            if (img.ResolveLoader() is { } svc)
                services.Add(svc);
        }
        foreach (var svc in services)
        {
            try { svc.ClearMemory(); }
            catch (ArtworkException) { }
        }
        foreach (var img in activeImages)
            img.Restart();
    }

    private void ReleaseNativeDevices()
    {
        if (d2dDevice != IntPtr.Zero) { Marshal.Release(d2dDevice); d2dDevice = IntPtr.Zero; }
        if (d2dFactory != IntPtr.Zero) { Marshal.Release(d2dFactory); d2dFactory = IntPtr.Zero; }
        if (d3dContext != IntPtr.Zero) { Marshal.Release(d3dContext); d3dContext = IntPtr.Zero; }
        if (d3dDevice != IntPtr.Zero) { Marshal.Release(d3dDevice); d3dDevice = IntPtr.Zero; }
    }

    private static CompositionGraphicsDevice CreateCompositionGraphicsDevice(Compositor compositor, IntPtr d2dDevicePtr)
    {
        if (compositor is not IWinRTObject { NativeObject.ThisPtr: var compPtr } || compPtr == IntPtr.Zero)
            throw new InvalidOperationException("Compositor native pointer is unavailable.");

        Guid interopIid = IidCompositorInterop;
        Marshal.ThrowExceptionForHR(Marshal.QueryInterface(compPtr, in interopIid, out IntPtr interop));
        try
        {
            IntPtr gdPtr = IntPtr.Zero;
            Marshal.ThrowExceptionForHR(
                ((delegate* unmanaged[Stdcall]<IntPtr, IntPtr, IntPtr*, int>)(*(IntPtr**)interop)[3])(
                    interop, d2dDevicePtr, &gdPtr));
            try
            {
                return MarshalInspectable<CompositionGraphicsDevice>.FromAbi(gdPtr);
            }
            finally { Marshal.Release(gdPtr); }
        }
        finally { Marshal.Release(interop); }
    }

    private static void CreateNativeDevices(out IntPtr d3dDev, out IntPtr d3dCtx, out IntPtr factory, out IntPtr d2dDev)
    {
        uint[] levels = [0xb100, 0xb000, 0xa100, 0xa000];
        int hr = D3D11CreateDevice(0, D3DDriverTypeHardware, 0, D3D11CreateDeviceBgraSupport,
            levels, (uint)levels.Length, D3D11SdkVersion, out d3dDev, out _, out d3dCtx);
        if (hr != 0)
        {
            hr = D3D11CreateDevice(0, D3DDriverTypeWarp, 0, D3D11CreateDeviceBgraSupport,
                levels, (uint)levels.Length, D3D11SdkVersion, out d3dDev, out _, out d3dCtx);
        }
        Marshal.ThrowExceptionForHR(hr);

        try
        {
            Guid dxgiIid = IidDxgiDevice;
            Marshal.ThrowExceptionForHR(Marshal.QueryInterface(d3dDev, in dxgiIid, out IntPtr dxgiDev));
            try
            {
                Guid d2dFactoryIid = IidD2D1Factory1;
                Marshal.ThrowExceptionForHR(D2D1CreateFactory(0, in d2dFactoryIid, IntPtr.Zero, out factory));
                try
                {
                    IntPtr localD2dDev = IntPtr.Zero;
                    Marshal.ThrowExceptionForHR(
                        ((delegate* unmanaged[Stdcall]<IntPtr, IntPtr, IntPtr*, int>)(*(IntPtr**)factory)[17])(
                            factory, dxgiDev, &localD2dDev));
                    d2dDev = localD2dDev;
                }
                catch
                {
                    Marshal.Release(factory);
                    throw;
                }
            }
            finally { Marshal.Release(dxgiDev); }
        }
        catch
        {
            Marshal.Release(d3dCtx);
            Marshal.Release(d3dDev);
            throw;
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Point
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct D3D11Box
    {
        public uint Left, Top, Front, Right, Bottom, Back;
    }

    [DllImport("d3d11.dll")]
    private static extern int D3D11CreateDevice(
        nint adapter, uint driverType, nint software, uint flags,
        uint[] featureLevels, uint featureLevelsCount, uint sdkVersion,
        out IntPtr device, out uint featureLevel, out IntPtr immediateContext);

    [DllImport("d2d1.dll")]
    private static extern int D2D1CreateFactory(
        uint factoryType, in Guid riid, IntPtr pFactoryOptions, out IntPtr ppIFactory);
}
