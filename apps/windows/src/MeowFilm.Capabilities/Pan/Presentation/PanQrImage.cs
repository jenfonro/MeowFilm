using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Xaml.Media.Imaging;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Capabilities;

internal static class PanQrImage
{
    internal static WriteableBitmap Create(string type, string value)
    {
        if (type == "url") return QrCodeImage.Create(value);
        if (type != "image" || !value.StartsWith("data:image/", StringComparison.Ordinal))
            throw new BridgeException("INVALID_RESPONSE");
        int separator = value.IndexOf(";base64,", StringComparison.Ordinal);
        if (separator < 0) throw new BridgeException("INVALID_RESPONSE");
        byte[] bytes = Convert.FromBase64String(value[(separator + 8)..]);
        var decoded = SafeImageDecoder.Decode(bytes, 1024, 1024);
        var image = new WriteableBitmap(decoded.Width, decoded.Height);
        using (var output = image.PixelBuffer.AsStream()) output.Write(decoded.Pixels);
        image.Invalidate();
        return image;
    }
}
