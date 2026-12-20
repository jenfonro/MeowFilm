using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Desktop;

public enum DesktopIconKind
{
    Play, Pause, Previous, Next, Volume, VolumeMute, Settings, More, Add, Remove, Close, Check,
    ChevronLeft, ChevronRight, ChevronDown, Fullscreen, ExitFullscreen
}

public sealed class DesktopIcon : UserControl
{
    public static readonly DependencyProperty KindProperty = DependencyProperty.Register(nameof(Kind), typeof(DesktopIconKind), typeof(DesktopIcon), new PropertyMetadata(DesktopIconKind.Play, OnIconChanged));
    public static readonly DependencyProperty SizeProperty = DependencyProperty.Register(nameof(Size), typeof(double), typeof(DesktopIcon), new PropertyMetadata(16d, OnIconChanged));
    private readonly Viewbox viewbox;
    private readonly Microsoft.UI.Xaml.Shapes.Path path;
    private static readonly IReadOnlyDictionary<DesktopIconKind, string> Paths = new Dictionary<DesktopIconKind, string>
    {
        [DesktopIconKind.Play] = "M 6,3 L 20,12 L 6,21 Z", [DesktopIconKind.Pause] = "M 5,4 H 10 V 20 H 5 Z M 14,4 H 19 V 20 H 14 Z",
        [DesktopIconKind.Previous] = "M 5,4 H 8 V 20 H 5 Z M 19,4 L 9,12 L 19,20 Z", [DesktopIconKind.Next] = "M 16,4 H 19 V 20 H 16 Z M 5,4 L 15,12 L 5,20 Z",
        [DesktopIconKind.Volume] = "M 3,9 H 7 L 13,4 V 20 L 7,15 H 3 Z M 16,8 Q 20,12 16,16 Z", [DesktopIconKind.VolumeMute] = "M 3,9 H 7 L 13,4 V 20 L 7,15 H 3 Z M 16,8 L 19,11 L 22,8 L 23,9 L 20,12 L 23,15 L 22,16 L 19,13 L 16,16 L 15,15 L 18,12 L 15,9 Z",
        [DesktopIconKind.Settings] = "M 19.43,12.98 C 19.47,12.66 19.5,12.34 19.5,12 C 19.5,11.66 19.47,11.34 19.43,11.02 L 21.54,9.37 C 21.73,9.22 21.78,8.95 21.66,8.73 L 19.66,5.27 C 19.54,5.05 19.27,4.97 19.05,5.05 L 16.56,6.05 C 16.04,5.65 15.48,5.32 14.87,5.07 L 14.49,2.42 C 14.46,2.18 14.25,2 14,2 H 10 C 9.75,2 9.54,2.18 9.51,2.42 L 9.13,5.07 C 8.52,5.32 7.96,5.66 7.44,6.05 L 4.95,5.05 C 4.72,4.96 4.46,5.05 4.34,5.27 L 2.34,8.73 C 2.21,8.95 2.27,9.22 2.46,9.37 L 4.57,11.02 C 4.53,11.34 4.5,11.67 4.5,12 C 4.5,12.33 4.53,12.66 4.57,12.98 L 2.46,14.63 C 2.27,14.78 2.22,15.05 2.34,15.27 L 4.34,18.73 C 4.46,18.95 4.73,19.03 4.95,18.95 L 7.44,17.95 C 7.96,18.35 8.52,18.68 9.13,18.93 L 9.51,21.58 C 9.54,21.82 9.75,22 10,22 H 14 C 14.25,22 14.46,21.82 14.49,21.58 L 14.87,18.93 C 15.48,18.68 16.04,18.34 16.56,17.95 L 19.05,18.95 C 19.28,19.04 19.54,18.95 19.66,18.73 L 21.66,15.27 C 21.78,15.05 21.73,14.78 21.54,14.63 Z M 12,15.5 A 3.5,3.5 0 1 1 12,8.5 A 3.5,3.5 0 1 1 12,15.5 Z",
        [DesktopIconKind.More] = "M 7,12 A 2,2 0 1 1 3,12 A 2,2 0 1 1 7,12 Z M 14,12 A 2,2 0 1 1 10,12 A 2,2 0 1 1 14,12 Z M 21,12 A 2,2 0 1 1 17,12 A 2,2 0 1 1 21,12 Z",
        [DesktopIconKind.Add] = "M 10,3 H 14 V 10 H 21 V 14 H 14 V 21 H 10 V 14 H 3 V 10 H 10 Z", [DesktopIconKind.Remove] = "M 3,10 H 21 V 14 H 3 Z",
        [DesktopIconKind.Close] = "M 5,3 L 12,10 L 19,3 L 21,5 L 14,12 L 21,19 L 19,21 L 12,14 L 5,21 L 3,19 L 10,12 L 3,5 Z", [DesktopIconKind.Check] = "M 3,12 L 9,18 L 21,5 L 18,3 L 9,13 L 5,9 Z",
        [DesktopIconKind.ChevronLeft] = "M 16,3 L 7,12 L 16,21 L 19,18 L 13,12 L 19,6 Z", [DesktopIconKind.ChevronRight] = "M 8,3 L 17,12 L 8,21 L 5,18 L 11,12 L 5,6 Z", [DesktopIconKind.ChevronDown] = "M 3,8 L 6,5 L 12,11 L 18,5 L 21,8 L 12,17 Z",
        [DesktopIconKind.Fullscreen] = "M 3,3 H 10 V 6 H 6 V 10 H 3 Z M 14,3 H 21 V 10 H 18 V 6 H 14 Z M 3,14 H 6 V 18 H 10 V 21 H 3 Z M 18,14 H 21 V 21 H 14 V 18 H 18 Z",
        [DesktopIconKind.ExitFullscreen] = "M 8,3 H 11 V 11 H 3 V 8 H 8 Z M 13,3 H 16 V 8 H 21 V 11 H 13 Z M 3,13 H 11 V 21 H 8 V 16 H 3 Z M 13,13 H 21 V 16 H 16 V 21 H 13 Z"
    };
    public DesktopIconKind Kind { get => (DesktopIconKind)GetValue(KindProperty); set => SetValue(KindProperty, value); }
    public double Size { get => (double)GetValue(SizeProperty); set => SetValue(SizeProperty, value); }

    public DesktopIcon()
    {
        path = new Microsoft.UI.Xaml.Shapes.Path();
        var canvas = new Canvas { Width = 24, Height = 24, IsHitTestVisible = false };
        canvas.Children.Add(path);
        viewbox = new Viewbox { Stretch = Stretch.Uniform, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, IsHitTestVisible = false, Child = canvas };
        Content = viewbox;
        RegisterPropertyChangedCallback(ForegroundProperty, (_, _) => path.Fill = Foreground);
        path.Fill = Foreground;
        UpdateIcon();
    }
    private static void OnIconChanged(DependencyObject owner, DependencyPropertyChangedEventArgs _) => ((DesktopIcon)owner).UpdateIcon();
    private void UpdateIcon()
    {
        viewbox.Width = Size; viewbox.Height = Size;
        path.Data = DesktopVisual.Geometry(Paths[Kind]);
    }
}
