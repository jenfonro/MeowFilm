using System.IO;
using System.Runtime.InteropServices.WindowsRuntime;
using SkiaSharp;
using Microsoft.UI.Xaml.Media.Imaging;
using MeowFilm.Capabilities.Accounts;

namespace MeowFilm.Capabilities;

/// <summary>Local pixels only. No image URL, process, browser or disk cache.</summary>
public static class MusicAccountQrImage
{
    public static WriteableBitmap DecodePng(string base64)
    {
        try
        {
            byte[] bytes = Convert.FromBase64String(base64);
            using var decoded = SKBitmap.Decode(bytes);
            if (decoded is null) throw new MusicOperationException("INVALID_RESPONSE");
            if (decoded.Width is < 1 or > 1024 || decoded.Height is < 1 or > 1024)
                throw new MusicOperationException("LIMIT");
            using var pixels = decoded.Copy(SKColorType.Bgra8888);
            var bitmap = new WriteableBitmap(pixels.Width, pixels.Height);
            using (var output = bitmap.PixelBuffer.AsStream()) output.Write(pixels.Bytes);
            bitmap.Invalidate();
            return bitmap;
        }
        catch (MusicOperationException) { throw; }
        catch (MusicAccountException e) { throw new MusicOperationException(e.Code); }
        catch { throw new MusicOperationException("INVALID_RESPONSE"); }
    }

    public static WriteableBitmap Create(string address)
    {
        var bitmap = QrCodeImage.Create(address);
        if (bitmap.PixelWidth > 1024) throw new MusicOperationException("LIMIT");
        return bitmap;
    }
}
