using System.Numerics;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Brushes;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using Windows.UI;

namespace MeowFilm.Capabilities;

public sealed partial class NovelView
{
    private const float TopFadeHeight = 52, BottomFadeHeight = 60, StatusHeight = 28;
    private bool paperScrollMode, paperHighContrast;
    private Color paperBackdropColor;
    private (CanvasBitmap? Bitmap, Color Color, Size Viewport, float Dpi)? drawnBackdrop;

    private static Color OpaquePaperOverStage(Color paper, Color stage)
    {
        byte Blend(byte front, byte behind) => (byte)((front * paper.A + behind * (255 - paper.A) + 127) / 255);
        return Color.FromArgb(255, Blend(paper.R, stage.R), Blend(paper.G, stage.G), Blend(paper.B, stage.B));
    }

    private void UpdatePaperFadeVisibility(double offset, double introHeight)
    {
        TopFadeOverlay.Visibility = paperScrollMode && offset >= introHeight ? Visibility.Visible : Visibility.Collapsed;
        BottomFadeOverlay.Visibility = paperScrollMode ? Visibility.Visible : Visibility.Collapsed;
    }

    private void UpdatePaperBackdrop()
    {
        var bitmap = paperScrollMode && !paperHighContrast ? surface.PaperBackgroundBitmap : null;
        PaperBackdropImage.Source = bitmap is null ? null : surface.PaperBackgroundSource;
        PaperBackdropImage.Visibility = bitmap is null ? Visibility.Collapsed : Visibility.Visible;
        if (!paperScrollMode)
        {
            drawnBackdrop = null;
            TopFadeImage.Source = BottomFadeImage.Source = null;
            TopFadeOverlay.Background = BottomFadeOverlay.Background = null;
            return;
        }

        var size = new Size(PaperViewport.ActualWidth, PaperViewport.ActualHeight);
        float dpi = (float)(96 * (XamlRoot?.RasterizationScale ?? 1));
        var key = (bitmap, paperBackdropColor, bitmap is null ? default : size, bitmap is null ? 0f : dpi);
        if (drawnBackdrop == key) return;
        drawnBackdrop = key;
        if (bitmap is null)
        {
            TopFadeImage.Source = BottomFadeImage.Source = null;
            TopFadeOverlay.Background = CreatePaperFadeBrush(top: true);
            BottomFadeOverlay.Background = CreatePaperFadeBrush(top: false);
        }
        else if (size.Width > 0 && size.Height > 0)
        {
            TopFadeOverlay.Background = BottomFadeOverlay.Background = null;
            TopFadeImage.Source = DrawPaperFadeSlice(bitmap, size, dpi, top: true);
            BottomFadeImage.Source = DrawPaperFadeSlice(bitmap, size, dpi, top: false);
        }
    }

    private LinearGradientBrush CreatePaperFadeBrush(bool top)
    {
        var transparent = Color.FromArgb(0, paperBackdropColor.R, paperBackdropColor.G, paperBackdropColor.B);
        var brush = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(0, 1) };
        brush.GradientStops.Add(new GradientStop { Color = top ? paperBackdropColor : transparent, Offset = 0 });
        brush.GradientStops.Add(new GradientStop { Color = paperBackdropColor, Offset = top ? StatusHeight / TopFadeHeight : 1 - StatusHeight / BottomFadeHeight });
        brush.GradientStops.Add(new GradientStop { Color = top ? transparent : paperBackdropColor, Offset = 1 });
        return brush;
    }

    private CanvasImageSource DrawPaperFadeSlice(CanvasBitmap bitmap, Size viewport, float dpi, bool top)
    {
        float height = top ? TopFadeHeight : BottomFadeHeight;
        double y = top ? 0 : viewport.Height - height;
        var imageSize = bitmap.Size;
        double scale = Math.Max(viewport.Width / imageSize.Width, viewport.Height / imageSize.Height);
        double width = imageSize.Width * scale, scaledHeight = imageSize.Height * scale;
        var croppedBackdrop = new Rect((viewport.Width - width) / 2, (viewport.Height - scaledHeight) / 2 - y, width, scaledHeight);
        var device = CanvasDevice.GetSharedDevice();
        var slice = new CanvasImageSource(device, (float)viewport.Width, height, dpi);
        using var drawing = slice.CreateDrawingSession(Microsoft.UI.Colors.Transparent);
        using var opacity = new CanvasLinearGradientBrush(device, new CanvasGradientStop[]
        {
            new() { Position = 0, Color = top ? Microsoft.UI.Colors.White : Microsoft.UI.Colors.Transparent },
            new() { Position = top ? StatusHeight / height : 1 - StatusHeight / height, Color = Microsoft.UI.Colors.White },
            new() { Position = 1, Color = top ? Microsoft.UI.Colors.Transparent : Microsoft.UI.Colors.White }
        }) { StartPoint = Vector2.Zero, EndPoint = new Vector2(0, height) };
        using (drawing.CreateLayer(opacity))
        {
            drawing.FillRectangle(new Rect(0, 0, viewport.Width, height), paperBackdropColor);
            drawing.DrawImage(bitmap, croppedBackdrop);
        }
        return slice;
    }
}
