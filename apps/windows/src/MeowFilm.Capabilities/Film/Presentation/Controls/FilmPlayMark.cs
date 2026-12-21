using MeowFilm.Desktop;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;
using Windows.UI;

namespace MeowFilm.Capabilities;

/// <summary>Film card play affordance, in the same composition tree as the artwork.</summary>
public sealed class FilmPlayMark : Grid
{
    public static readonly DependencyProperty IsActiveProperty = DependencyProperty.Register(nameof(IsActive), typeof(bool), typeof(FilmPlayMark), new PropertyMetadata(false, (owner, _) => ((FilmPlayMark)owner).Refresh()));
    public static readonly DependencyProperty IsPlayingProperty = DependencyProperty.Register(nameof(IsPlaying), typeof(bool), typeof(FilmPlayMark), new PropertyMetadata(false, (owner, _) => ((FilmPlayMark)owner).Refresh()));
    [ThreadStatic] private static SolidColorBrush? activeFillBrush;
    [ThreadStatic] private static SolidColorBrush? restingFillBrush;
    [ThreadStatic] private static SolidColorBrush? restingStrokeBrush;
    [ThreadStatic] private static SolidColorBrush? activeStrokeBrush;
    private readonly Ellipse ring;
    private readonly DesktopIcon glyph;
    private bool hovered;
    public bool IsActive { get => (bool)GetValue(IsActiveProperty); set => SetValue(IsActiveProperty, value); }
    public bool IsPlaying { get => (bool)GetValue(IsPlayingProperty); set => SetValue(IsPlayingProperty, value); }
    public FilmPlayMark()
    {
        Width = Height = 50;
        HorizontalAlignment = HorizontalAlignment.Center;
        VerticalAlignment = VerticalAlignment.Center;
        ring = new Ellipse { Margin = new Thickness(2) };
        glyph = new DesktopIcon { Size = 20, Foreground = DesktopVisual.WhiteBrush, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        Children.Add(ring); Children.Add(glyph);
        PointerEntered += (_, _) => { hovered = true; Refresh(); };
        PointerExited += (_, _) => { hovered = false; Refresh(); };
        Unloaded += (_, _) => { hovered = false; Refresh(); };
        SizeChanged += (_, _) => glyph.Size = ActualWidth <= 40 ? 15 : 20;
        Refresh();
    }
    private void Refresh()
    {
        bool highlighted = IsActive || hovered;
        ring.Stroke = highlighted ? activeStrokeBrush ??= new SolidColorBrush(Color.FromArgb(0xA6, 255, 255, 255)) : restingStrokeBrush ??= new SolidColorBrush(Color.FromArgb(0xCC, 255, 255, 255));
        ring.StrokeThickness = 1;
        ring.Fill = highlighted
            ? activeFillBrush ??= new SolidColorBrush(Color.FromArgb(0x52, 255, 255, 255))
            : restingFillBrush ??= new SolidColorBrush(Color.FromArgb(128, 0, 0, 0));
        glyph.Kind = IsActive && IsPlaying ? DesktopIconKind.Pause : DesktopIconKind.Play;
    }
}

public sealed class FilmHoverShade : Grid
{
    [ThreadStatic] private static LinearGradientBrush? shadeBrush;

    public FilmHoverShade()
    {
        IsHitTestVisible = false;
        Background = shadeBrush ??= new LinearGradientBrush
        {
            StartPoint = new Point(.5, 1), EndPoint = new Point(.5, 0),
            GradientStops =
            {
                new GradientStop { Color = Color.FromArgb(0xCC, 0, 0, 0), Offset = 0 },
                new GradientStop { Color = Color.FromArgb(0x38, 0, 0, 0), Offset = .55 },
                new GradientStop { Color = Colors.Transparent, Offset = 1 }
            }
        };
    }
}
