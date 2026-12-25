using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Windows.Foundation;
using Microsoft.UI;

namespace MeowFilm.Capabilities;

internal sealed class NovelPageRaster
{
    private readonly CanvasImageSource?[] sources = new CanvasImageSource?[3];
    private int current;
    internal double Scale { get; private set; } = 1;
    private int pixelWidth, pixelHeight;
    internal int PixelWidth => pixelWidth;
    internal int PixelHeight => pixelHeight;
    internal CanvasImageSource Render(Size size, double scale, Action<CanvasDrawingSession> draw)
    {
        int width = Math.Max(1, (int)Math.Ceiling(size.Width * scale));
        int height = Math.Max(1, (int)Math.Ceiling(size.Height * scale));
        if (sources[current] is null || PixelWidth != width || PixelHeight != height || Math.Abs(Scale - scale) > .001)
        {
            Clear(); Scale = scale; pixelWidth = width; pixelHeight = height;
            var device = CanvasDevice.GetSharedDevice();
            for (int i = 0; i < 3; i++)
                sources[i] = new(device, (float)(width / scale), (float)(height / scale), (float)(96 * scale));
        }
        current = (current + 1) % 3;
        using (var drawing = sources[current]!.CreateDrawingSession(Colors.Transparent)) draw(drawing);
        return sources[current]!;
    }
    internal CanvasImageSource? Snapshot() => sources[current];
    internal void Clear() { for (int i=0;i<3;i++) sources[i] = null; pixelWidth = pixelHeight = 0; }
}
