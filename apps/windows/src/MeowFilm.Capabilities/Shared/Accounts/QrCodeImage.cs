using Microsoft.UI.Xaml.Media.Imaging;
using System.Runtime.InteropServices.WindowsRuntime;
using Net.Codecrete.QrCodeGenerator;
using SkiaSharp;

namespace MeowFilm.Capabilities;

/// <summary>Encodes text supplied by the owning login protocol into local pixels.</summary>
internal static class QrCodeImage
{
    internal static WriteableBitmap Create(string text)
    {
        var (width, pixels) = CreatePixels(text);
        var bitmap = new WriteableBitmap(width, width);
        using (var stream = bitmap.PixelBuffer.AsStream()) stream.Write(pixels);
        bitmap.Invalidate();
        return bitmap;
    }

    internal static byte[] CreatePngBytes(string text)
    {
        var (width, pixels) = CreatePixels(text);
        using var bitmap = new SKBitmap(width, width, SKColorType.Bgra8888, SKAlphaType.Opaque);
        System.Runtime.InteropServices.Marshal.Copy(pixels, 0, bitmap.GetPixels(), pixels.Length);
        using var image = SKImage.FromBitmap(bitmap)
            ?? throw new InvalidOperationException("Unable to create QR image.");
        using var png = image.Encode(SKEncodedImageFormat.Png, 100)
            ?? throw new InvalidOperationException("Unable to encode QR image.");
        return png.ToArray();
    }

    private static (int Width, byte[] Pixels) CreatePixels(string text)
    {
        var qr = QrCode.EncodeText(text, QrCode.Ecc.Medium);
        const int border = 4, scale = 4;
        int width = checked((qr.Size + border * 2) * scale);
        var pixels = new byte[width * width * 4];
        Array.Fill(pixels, (byte)255);
        for (int y = 0; y < qr.Size; y++)
            for (int x = 0; x < qr.Size; x++)
                if (qr.GetModule(x, y))
                    for (int dy = 0; dy < scale; dy++)
                        Array.Fill(pixels, (byte)0, (((y + border) * scale + dy) * width + (x + border) * scale) * 4, scale * 4);
        for (int i = 3; i < pixels.Length; i += 4) pixels[i] = 255;
        return (width, pixels);
    }
}
