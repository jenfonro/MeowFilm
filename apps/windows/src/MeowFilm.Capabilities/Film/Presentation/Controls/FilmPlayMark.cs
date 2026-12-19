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
    public static readonly DependencyProperty IsActiveProperty = DependencyProperty.Register(nameof(IsActive), typeof(bool),
        typeof(FilmPlayMark), new PropertyMetadata(false, (owner, _) => ((FilmPlayMark)owner).Refresh()));
    public static readonly DependencyProperty IsPlayingProperty = DependencyProperty.Register(nameof(IsPlaying), typeof(bool),
        typeof(FilmPlayMark), new PropertyMetadata(false, (owner, _) => ((FilmPlayMark)owner).Refresh()));

    [ThreadStatic] private static SolidColorBrush? activeFillBrush;
    private readonly Ellipse ring;
    private readonly Microsoft.UI.Xaml.Shapes.Path glyph;
    private readonly ScaleTransform scale = new();
    private readonly Geometry playGeometry;
    private readonly Geometry pauseGeometry;
    private bool hovered;

    public bool IsActive { get => (bool)GetValue(IsActiveProperty); set => SetValue(IsActiveProperty, value); }
    public bool IsPlaying { get => (bool)GetValue(IsPlayingProperty); set => SetValue(IsPlayingProperty, value); }

    public FilmPlayMark()
    {
        Width = Height = 50;
        HorizontalAlignment = HorizontalAlignment.Center;
        VerticalAlignment = VerticalAlignment.Center;
        RenderTransform = scale;
        RenderTransformOrigin = new Point(.5, .5);
        var canvas = new Grid { Width = 50, Height = 50 };
        var stroke = DesktopVisual.WhiteBrush;
        ring = new Ellipse { Margin = new Thickness(2), Stroke = stroke, StrokeThickness = .8 };
        playGeometry = DesktopVisual.Geometry("M20,15 L34,25 L20,35 Z");
        pauseGeometry = DesktopVisual.Geometry("M19,15 H24 V35 H19 Z M27,15 H32 V35 H27 Z");
        glyph = new Microsoft.UI.Xaml.Shapes.Path
        {
            Stroke = stroke, StrokeThickness = .8, StrokeLineJoin = PenLineJoin.Round
        };
        canvas.Children.Add(ring); canvas.Children.Add(glyph);
        Children.Add(new Viewbox { Stretch = Stretch.Uniform, Child = canvas });
        PointerEntered += (_, _) => { hovered = true; Refresh(); };
        PointerExited += (_, _) => { hovered = false; Refresh(); };
        Refresh();
    }

    private void Refresh()
    {
        bool active = IsActive;
        bool highlighted = active || hovered;
        ring.Fill = highlighted
            ? activeFillBrush ??= new SolidColorBrush(Color.FromArgb(255, 34, 197, 94))
            : DesktopVisual.TransparentBrush;
        // The glyph always stays white; only the backing disc carries the green highlight.
        glyph.Fill = DesktopVisual.WhiteBrush;
        glyph.Data = active && IsPlaying ? pauseGeometry : playGeometry;
        scale.ScaleX = scale.ScaleY = highlighted ? 1.1 : 1;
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
