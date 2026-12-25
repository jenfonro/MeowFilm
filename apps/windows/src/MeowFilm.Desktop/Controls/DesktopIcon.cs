using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Desktop;

public enum DesktopIconKind
{
    Play, Pause, Previous, Next, Volume, VolumeMute, Settings, More, Add, Remove, Close, Check,
    ChevronLeft, ChevronRight, ChevronDown, Fullscreen, ExitFullscreen, Refresh, DesktopLyrics, Edit, Delete, PictureInPicture, PopIn, Book, Info, Catalog, Sun, Moon, Popout, Pin, DockBack
}

public sealed class DesktopIcon : UserControl
{
    private sealed record ShapeSpec(string Data, double StrokeWidth = 0);

    public static readonly DependencyProperty KindProperty = DependencyProperty.Register(nameof(Kind), typeof(DesktopIconKind), typeof(DesktopIcon), new PropertyMetadata(DesktopIconKind.Play, OnIconChanged));
    public static readonly DependencyProperty SizeProperty = DependencyProperty.Register(nameof(Size), typeof(double), typeof(DesktopIcon), new PropertyMetadata(16d, OnSizeChanged));
    private readonly Viewbox viewbox;
    private readonly Canvas canvas;
    private readonly List<(Microsoft.UI.Xaml.Shapes.Path Shape, double StrokeWidth)> paths = [];
    private static readonly IReadOnlyDictionary<DesktopIconKind, ShapeSpec[]> Shapes = new Dictionary<DesktopIconKind, ShapeSpec[]>
    {
        [DesktopIconKind.Play] = [new("M 7,4.5 L 19.5,12 L 7,19.5 Z")],
        [DesktopIconKind.Pause] = [new("M 6,5 H 9.5 V 19 H 6 Z M 14.5,5 H 18 V 19 H 14.5 Z")],
        [DesktopIconKind.Previous] = [new("M 5.5,5.5 H 7.5 V 18.5 H 5.5 Z M 18.5,5.5 L 9.5,12 L 18.5,18.5 Z")],
        [DesktopIconKind.Next] = [new("M 16.5,5.5 H 18.5 V 18.5 H 16.5 Z M 5.5,5.5 L 14.5,12 L 5.5,18.5 Z")],
        [DesktopIconKind.Volume] =
        [
            new("M 3.5,9.5 H 7.2 L 12.2,5.2 V 18.8 L 7.2,14.5 H 3.5 Z", 1.65),
            new("M 15.6,9.0 A 4.4,4.4 0 0 1 15.6,15.0 M 18.4,6.4 A 8.0,8.0 0 0 1 18.4,17.6", 1.65)
        ],
        [DesktopIconKind.VolumeMute] =
        [
            new("M 3.5,9.5 H 7.2 L 12.2,5.2 V 18.8 L 7.2,14.5 H 3.5 Z", 1.65),
            new("M 16,9.2 L 21.5,14.8 M 21.5,9.2 L 16,14.8", 1.7)
        ],
        [DesktopIconKind.Settings] =
        [
            new("M 19.4,15 A 1.65,1.65 0 0 0 19.73,16.82 L 19.79,16.88 A 2,2 0 1 1 16.96,19.71 L 16.9,19.65 A 1.65,1.65 0 0 0 15.08,19.32 A 1.65,1.65 0 0 0 14.08,20.83 V 21 A 2,2 0 1 1 10.08,21 V 20.91 A 1.65,1.65 0 0 0 9,19.4 A 1.65,1.65 0 0 0 7.18,19.73 L 7.12,19.79 A 2,2 0 1 1 4.29,16.96 L 4.35,16.9 A 1.65,1.65 0 0 0 4.68,15.08 A 1.65,1.65 0 0 0 3.17,14.08 H 3 A 2,2 0 1 1 3,10.08 H 3.09 A 1.65,1.65 0 0 0 4.6,9 A 1.65,1.65 0 0 0 4.27,7.18 L 4.21,7.12 A 2,2 0 1 1 7.04,4.29 L 7.1,4.35 A 1.65,1.65 0 0 0 8.92,4.68 H 9 A 1.65,1.65 0 0 0 10,3.17 V 3 A 2,2 0 1 1 14,3 V 3.09 A 1.65,1.65 0 0 0 15,4.6 A 1.65,1.65 0 0 0 16.82,4.27 L 16.88,4.21 A 2,2 0 1 1 19.71,7.04 L 19.65,7.1 A 1.65,1.65 0 0 0 19.32,8.92 V 9 A 1.65,1.65 0 0 0 20.83,10 H 21 A 2,2 0 1 1 21,14 H 20.91 A 1.65,1.65 0 0 0 19.4,15 Z", 1.55),
            new("M 15,12 A 3,3 0 1 1 9,12 A 3,3 0 1 1 15,12 Z", 1.55)
        ],
        [DesktopIconKind.More] = [new("M 6.5,12 A 1.5,1.5 0 1 1 3.5,12 A 1.5,1.5 0 1 1 6.5,12 Z M 13.5,12 A 1.5,1.5 0 1 1 10.5,12 A 1.5,1.5 0 1 1 13.5,12 Z M 20.5,12 A 1.5,1.5 0 1 1 17.5,12 A 1.5,1.5 0 1 1 20.5,12 Z")],
        [DesktopIconKind.Add] = [new("M 12,5 V 19 M 5,12 H 19", 1.75)],
        [DesktopIconKind.Remove] = [new("M 5,12 H 19", 1.75)],
        [DesktopIconKind.Close] = [new("M 6,6 L 18,18 M 18,6 L 6,18", 1.75)],
        [DesktopIconKind.Check] = [new("M 4.5,12.5 L 9.5,17.5 L 19.5,6.5", 1.85)],
        [DesktopIconKind.ChevronLeft] = [new("M 15,5 L 8,12 L 15,19", 1.8)],
        [DesktopIconKind.ChevronRight] = [new("M 9,5 L 16,12 L 9,19", 1.8)],
        [DesktopIconKind.ChevronDown] = [new("M 5,9 L 12,16 L 19,9", 1.8)],
        [DesktopIconKind.Fullscreen] = [new("M 4,9 V 4 H 9 M 15,4 H 20 V 9 M 4,15 V 20 H 9 M 15,20 H 20 V 15", 1.75)],
        [DesktopIconKind.ExitFullscreen] = [new("M 9,4 V 9 H 4 M 15,4 V 9 H 20 M 4,15 H 9 V 20 M 20,15 H 15 V 20", 1.75)],
        [DesktopIconKind.Refresh] =
        [
            new("M 17.75,16.82 A 7.5,7.5 0 1 1 18.5,8.25", 1.75),
            new("M 18.8,3.8 V 8.4 H 14.2", 1.75)
        ],
        [DesktopIconKind.DesktopLyrics] = [new("M 4,5 H 20 V 17 H 4 Z M 8,20 H 16",1.5)],
        [DesktopIconKind.Edit] = [new("M 5,19 L 7,14 L 17,4 L 20,7 L 10,17 Z",1.5)],
        [DesktopIconKind.Delete] = [new("M 5,7 H 19 M 9,7 V 4 H 15 V 7 M 7,7 L 8,20 H 16 L 17,7",1.5)],
        [DesktopIconKind.PictureInPicture] = [new("M 3,5 H 21 V 19 H 3 Z M 12,12 H 19 V 17 H 12 Z",1.5)],
        [DesktopIconKind.PopIn] = [new("M 4,4 H 20 V 20 H 4 Z M 8,8 H 16 V 16 H 8 Z",1.5)],
        [DesktopIconKind.Book] = [new("M 4,5 H 11 A 2,2 0 0 1 13,7 V 20 A 2,2 0 0 0 11,18 H 4 Z M 20,5 H 13 A 2,2 0 0 0 11,7 V 20 A 2,2 0 0 1 13,18 H 20 Z",1.5)],
        [DesktopIconKind.Info] = [new("M 12,4 A 8,8 0 1 0 12,20 A 8,8 0 1 0 12,4 Z M 12,10 V 16 M 12,7.5 V 7.5",1.6)],
        [DesktopIconKind.Catalog] = [new("M 5,6 H 19 M 5,12 H 19 M 5,18 H 19",1.7)],
        [DesktopIconKind.Sun] =
        [
            new("M 12,8 A 4,4 0 1 0 12,16 A 4,4 0 1 0 12,8 Z", 1.7),
            new("M 12,2.5 V 5 M 12,19 V 21.5 M 2.5,12 H 5 M 19,12 H 21.5 M 5.3,5.3 L 7.1,7.1 M 16.9,16.9 L 18.7,18.7 M 18.7,5.3 L 16.9,7.1 M 7.1,16.9 L 5.3,18.7", 1.7)
        ],
        [DesktopIconKind.Moon] = [new("M 9.5,4 A 8.38,8.38 0 1 0 20,14.5 A 7.7,7.7 0 0 1 9.5,4 Z", 1.7)],
        [DesktopIconKind.Popout] = [new("M 13,4 H 20 V 11 M 20,4 L 11,13 M 18,13 V 20 H 4 V 6 H 11",1.5)],
        [DesktopIconKind.Pin] = [new("M 8,4 H 16 L 15,10 L 19,14 H 13 V 21 L 11,19 V 14 H 5 L 9,10 Z",1.5)],
        [DesktopIconKind.DockBack] = [new("M 4,5 H 20 V 19 H 4 Z M 9,9 L 6,12 L 9,15 M 6,12 H 15",1.5)]
    };

    public DesktopIconKind Kind { get => (DesktopIconKind)GetValue(KindProperty); set => SetValue(KindProperty, value); }
    public double Size { get => (double)GetValue(SizeProperty); set => SetValue(SizeProperty, value); }

    public DesktopIcon()
    {
        canvas = new Canvas { Width = 24, Height = 24, IsHitTestVisible = false };
        viewbox = new Viewbox { Stretch = Stretch.Uniform, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, IsHitTestVisible = false, Child = canvas };
        Content = viewbox;
        RegisterPropertyChangedCallback(ForegroundProperty, (_, _) => UpdateForeground());
        Loaded += (_, _) => UpdateForeground();
        ActualThemeChanged += (_, _) => UpdateForeground();
        UpdateIcon();
    }

    private static void OnIconChanged(DependencyObject owner, DependencyPropertyChangedEventArgs _) => ((DesktopIcon)owner).UpdateIcon();
    private static void OnSizeChanged(DependencyObject owner, DependencyPropertyChangedEventArgs _) => ((DesktopIcon)owner).UpdateSize();

    private void UpdateForeground()
    {
        foreach (var (shape, strokeWidth) in paths)
        {
            shape.Fill = strokeWidth == 0 ? Foreground : null;
            shape.Stroke = strokeWidth > 0 ? Foreground : null;
        }
    }

    private void UpdateSize()
    {
        viewbox.Width = Size;
        viewbox.Height = Size;
    }

    private void UpdateIcon()
    {
        UpdateSize();
        canvas.Children.Clear();
        paths.Clear();
        foreach (var spec in Shapes[Kind])
        {
            var shape = new Microsoft.UI.Xaml.Shapes.Path { Data = DesktopVisual.Geometry(spec.Data) };
            if (spec.StrokeWidth > 0)
            {
                shape.Fill = null;
                shape.StrokeThickness = spec.StrokeWidth;
                shape.StrokeStartLineCap = PenLineCap.Round;
                shape.StrokeEndLineCap = PenLineCap.Round;
                shape.StrokeLineJoin = PenLineJoin.Round;
            }
            paths.Add((shape, spec.StrokeWidth));
            canvas.Children.Add(shape);
        }
        UpdateForeground();
    }
}
