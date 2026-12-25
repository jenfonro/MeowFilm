using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.Graphics.Canvas;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Graphics.DirectX;

namespace MeowFilm.Capabilities;

internal sealed record ReaderImagePixels(int PixelWidth, int PixelHeight, byte[] Pixels)
{
    internal static ReaderImagePixels Decode(byte[] bytes, int width)
    {
        var result = SafeImageDecoder.Decode(bytes, width > 0 ? width : 16384, 16384);
        return new(result.Width, result.Height, result.Pixels);
    }
    internal CanvasBitmap CreateBitmap(CanvasDevice device) => CanvasBitmap.CreateFromBytes(device, Pixels, PixelWidth, PixelHeight, DirectXPixelFormat.B8G8R8A8UIntNormalized, 96, CanvasAlphaMode.Premultiplied);
    internal WriteableBitmap CreateSource()
    {
        var bitmap = new WriteableBitmap(PixelWidth, PixelHeight);
        using (var stream = bitmap.PixelBuffer.AsStream()) stream.Write(Pixels);
        bitmap.Invalidate(); return bitmap;
    }
}
