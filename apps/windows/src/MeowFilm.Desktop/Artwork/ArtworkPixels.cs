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
    private CompositionDrawingSurface[]? mipLevels;
    private (Brush Raw, Brush Palette, Brush Top)? paletteBrushes;
    private DispatcherQueue? dispatcher;

    public int PixelWidth { get; }
    public int PixelHeight { get; }
    public double AspectRatio => PixelHeight > 0 ? (double)PixelWidth / PixelHeight : 1d;
    /// <summary>Vertical focus center (0 top..1 bottom) of the salient content, clamped to a portrait-friendly range.</summary>
    public float FocalY { get; }
    internal long Cost => byteCount;
    public Color PaletteColor => Palettes.Palette;
    internal (Color Raw, Color Palette, Color Top, bool HasTopPalette) Palettes { get; }

    internal ArtworkPixels(int width, int height, IntPtr ownedNativePixels, int byteCount)
    {
        PixelWidth = width;
        PixelHeight = height;
        this.byteCount = byteCount;
        stagingPtr = ownedNativePixels;
        Palettes = Sample(new ReadOnlySpan<byte>((void*)ownedNativePixels, byteCount));
        FocalY = ComputeFocalY(new ReadOnlySpan<byte>((void*)ownedNativePixels, byteCount), width, height);
    }

    private static float ComputeFocalY(ReadOnlySpan<byte> data, int width, int height)
    {
        if (width < 2 || height < 2) return 0.5f;
        int cols = Math.Min(width, 64);
        int rows = Math.Min(height, 96);
        var lum = new float[cols * rows];
        var chroma = new float[cols * rows];
        double totalLum = 0;
        for (int r = 0; r < rows; r++)
        {
            int sy = Math.Min(height - 1, (int)((r + 0.5f) * height / rows));
            int rowStart = sy * width;
            for (int c = 0; c < cols; c++)
            {
                int sx = Math.Min(width - 1, (int)((c + 0.5f) * width / cols));
                int offset = (rowStart + sx) * 4;
                byte b = data[offset], g = data[offset + 1], rr = data[offset + 2], a = data[offset + 3];
                float l = (0.2126f * rr + 0.7152f * g + 0.0722f * b) * (a / 255f) / 255f;
                byte max = Math.Max(rr, Math.Max(g, b)), min = Math.Min(rr, Math.Min(g, b));
                int index = r * cols + c;
                lum[index] = l;
                chroma[index] = max == 0 ? 0f : (max - min) / (float)max * (a / 255f);
                totalLum += l;
            }
        }
        float mean = (float)(totalLum / (cols * rows));
        float totalWeight = 0f, weightedRow = 0f;
        for (int r = 0; r < rows; r++)
        {
            float rowWeight = 0f;
            int above = Math.Max(0, r - 1) * cols, below = Math.Min(rows - 1, r + 1) * cols, row = r * cols;
            for (int c = 0; c < cols; c++)
            {
                int left = row + Math.Max(0, c - 1), right = row + Math.Min(cols - 1, c + 1);
                float gradient = MathF.Abs(lum[right] - lum[left]) + MathF.Abs(lum[below + c] - lum[above + c]);
                float contrast = MathF.Abs(lum[row + c] - mean);
                rowWeight += gradient * 1.4f + contrast * 0.8f + chroma[row + c] * 0.6f;
            }
            float y = (r + 0.5f) / rows;
            float prior = 1f - 0.55f * y;
            if (y > 0.85f) prior *= 0.05f;
            totalWeight += rowWeight * prior;
            weightedRow += rowWeight * prior * y;
        }
        if (totalWeight <= 1e-6f) return 0.5f;
        return Math.Clamp(weightedRow / totalWeight, 0.12f, 0.55f);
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

        IntPtr ptr = Volatile.Read(ref stagingPtr);
        if (ptr == IntPtr.Zero)
            throw new InvalidOperationException("Artwork pixels are unavailable.");

        var device = CompositionGraphicsHost.ForCompositor(compositor);
        var surface = device.CreateMipmapSurface(
            new SizeInt32(PixelWidth, PixelHeight),
            DirectXPixelFormat.B8G8R8A8UIntNormalized,
            DirectXAlphaMode.Premultiplied);
        var levels = UploadMipmapChain(device, surface, (byte*)ptr, PixelWidth, PixelHeight);
        mipLevels = levels;
        Volatile.Write(ref mipmap, surface);
        ReleaseStaging();
        return surface;
    }

    public CompositionDrawingSurface GetMipLevelSurface(
        Compositor compositor,
        DispatcherQueue uiDispatcher,
        double targetDipWidth,
        double targetDipHeight,
        double rasterizationScale)
    {
        GetMipmapSurface(compositor, uiDispatcher);
        var levels = mipLevels!;
        double scale = rasterizationScale > 0 ? rasterizationScale : 1d;
        double targetW = targetDipWidth * scale;
        double targetH = targetDipHeight * scale;
        if (targetW <= 0 || targetH <= 0 || levels.Length <= 1)
            return levels[0];

        int level = 0;
        while (level + 1 < levels.Length &&
               Math.Max(1, PixelWidth >> (level + 1)) >= targetW &&
               Math.Max(1, PixelHeight >> (level + 1)) >= targetH)
        {
            level++;
        }
        return levels[level];
    }

    private static CompositionDrawingSurface[] UploadMipmapChain(
        CompositionGraphicsHost host,
        CompositionMipmapSurface mipSurface,
        byte* basePixels,
        int width,
        int height)
    {
        uint levelCount = mipSurface.LevelCount;
        var levels = new CompositionDrawingSurface[levelCount];
        levels[0] = mipSurface.GetDrawingSurfaceForLevel(0);
        host.UploadSurface(levels[0], basePixels, width, height);

        if (levelCount <= 1) return levels;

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
                var drawingSurface = mipSurface.GetDrawingSurfaceForLevel(level);
                levels[level] = drawingSurface;
                host.UploadSurface(drawingSurface, scratch, lw, lh);
            }
        }
        finally
        {
            NativeMemory.Free(scratch);
        }
        return levels;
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
    private static readonly Guid IidDxgiSurface = new("cafcb56c-6ac3-4889-bf47-9e23bbd260ec");
    private static readonly Guid IidDxgiSurface2 = new("aba496dd-b617-4cb8-a866-bc44d7eb1fa2");
    private static readonly Guid IidD3D11Texture2D = new("6f15aaf2-d208-4e89-9ab4-489535d34f9c");

    private static readonly ConditionalWeakTable<Compositor, CompositionGraphicsHost> Hosts = new();

    private readonly CompositionGraphicsDevice graphicsDevice;
    private readonly List<WeakReference<ArtworkImage>> mountedImages = [];
    private IntPtr d3dDevice;
    private IntPtr d3dContext;

    private CompositionGraphicsHost(Compositor compositor)
    {
        CreateNativeDevices(out d3dDevice, out d3dContext);
        graphicsDevice = CreateCompositionGraphicsDevice(compositor, d3dDevice);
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
        CreateNativeDevices(out d3dDevice, out d3dContext);

        if (sender is IWinRTObject { NativeObject.ThisPtr: var gdPtr } && gdPtr != IntPtr.Zero)
        {
            Guid gdInteropIid = IidCompositionGraphicsDeviceInterop;
            if (Marshal.QueryInterface(gdPtr, in gdInteropIid, out IntPtr gdInterop) == 0)
            {
                try
                {
                    Marshal.ThrowExceptionForHR(
                        ((delegate* unmanaged[Stdcall]<IntPtr, IntPtr, int>)(*(IntPtr**)gdInterop)[4])(gdInterop, d3dDevice));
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
            img.Restart(force: true);
    }

    private void ReleaseNativeDevices()
    {
        if (d3dContext != IntPtr.Zero) { Marshal.Release(d3dContext); d3dContext = IntPtr.Zero; }
        if (d3dDevice != IntPtr.Zero) { Marshal.Release(d3dDevice); d3dDevice = IntPtr.Zero; }
    }

    private static CompositionGraphicsDevice CreateCompositionGraphicsDevice(Compositor compositor, IntPtr d3dDevicePtr)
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
                    interop, d3dDevicePtr, &gdPtr));
            try
            {
                return MarshalInspectable<CompositionGraphicsDevice>.FromAbi(gdPtr);
            }
            finally { Marshal.Release(gdPtr); }
        }
        finally { Marshal.Release(interop); }
    }

    private static void CreateNativeDevices(out IntPtr d3dDev, out IntPtr d3dCtx)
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
}
