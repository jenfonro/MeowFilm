using System.Runtime.InteropServices;
using SkiaSharp;

namespace MeowFilm.Capabilities;

internal sealed record SafeImagePixels(int Width, int Height, byte[] Pixels);

internal static class SafeImageDecoder
{
    private const int MaxDimension = 16384, MaxPixels = 32 * 1024 * 1024;
    private static readonly SemaphoreSlim DecodeSlots = new(2, 2);
    internal static SafeImagePixels Decode(byte[] bytes, int maximumWidth, int maximumHeight)
    {
        DecodeSlots.Wait();
        try
        {
            var handle = GCHandle.Alloc(bytes, GCHandleType.Pinned);
            try
            {
                using var data = SKData.Create(handle.AddrOfPinnedObject(), bytes.Length);
                using var codec = SKCodec.Create(data) ?? throw new InvalidDataException("IMAGE_DECODE_FAILED");
                Check(codec.Info.Width, codec.Info.Height);
                int maxW = maximumWidth > 0 ? Math.Min(MaxDimension, maximumWidth) : MaxDimension;
                int maxH = maximumHeight > 0 ? Math.Min(MaxDimension, maximumHeight) : MaxDimension;
                double scale = Math.Min(1d, Math.Min((double)maxW / codec.Info.Width, (double)maxH / codec.Info.Height));
                var size = codec.GetScaledDimensions((float)scale);
                Check(size.Width, size.Height);
                using var decoded = new SKBitmap(new SKImageInfo(size.Width, size.Height, SKColorType.Bgra8888, SKAlphaType.Premul));
                if (codec.GetPixels(decoded.Info, decoded.GetPixels()) != SKCodecResult.Success) throw new InvalidDataException("IMAGE_DECODE_FAILED");
                var pixels = new byte[checked(decoded.Width * decoded.Height * 4)];
                if (decoded.RowBytes == decoded.Width * 4) Marshal.Copy(decoded.GetPixels(), pixels, 0, pixels.Length);
                else for (int y=0;y<decoded.Height;y++) Marshal.Copy(decoded.GetPixels()+y*decoded.RowBytes,pixels,y*decoded.Width*4,decoded.Width*4);
                return new(decoded.Width, decoded.Height, pixels);
            }
            finally { handle.Free(); }
        }
        finally { DecodeSlots.Release(); }
    }
    private static void Check(int width, int height)
    { if (width <= 0 || height <= 0 || width > MaxDimension || height > MaxDimension || (long)width * height > MaxPixels) throw new InvalidDataException("IMAGE_LIMIT"); }
}
