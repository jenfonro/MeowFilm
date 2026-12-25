using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace MeowFilm.Capabilities;

internal static class MusicPlayerArtwork
{
    private static Color Rgb(byte r, byte g, byte b) => Color.FromArgb(255, r, g, b);
    public static Brush Backdrop(Brush palette)
    {
        var color = (palette as SolidColorBrush)?.Color ?? Rgb(80, 77, 76);
        static Color Mix(Color a, byte gray, double weight) => Rgb(
            (byte)(a.R * weight + gray * (1 - weight)),
            (byte)(a.G * weight + gray * (1 - weight)),
            (byte)(a.B * weight + gray * (1 - weight)));
        var brush = new RadialGradientBrush
        {
            Center = new(.54, .39), GradientOrigin = new(.48, .37), RadiusX = .78, RadiusY = .85,
            GradientStops =
            {
                new GradientStop { Color = Mix(color, 48, .58), Offset = 0 },
                new GradientStop { Color = Mix(color, 66, .30), Offset = .55 },
                new GradientStop { Color = Mix(color, 109, .16), Offset = 1 }
            }
        };
        return brush;
    }
    public static Brush Progress(Brush palette)
    {
        var color = (palette as SolidColorBrush)?.Color ?? Rgb(80, 77, 76);
        // Same cover-derived hue as the player, with a subdued lighter value.
        // This is a local visual policy, not a claim about the reference app's algorithm.
        var brush = new SolidColorBrush(Color.FromArgb(255,
            (byte)(color.R * .55 + 180 * .45),
            (byte)(color.G * .55 + 180 * .45),
            (byte)(color.B * .55 + 180 * .45)));
        return brush;
    }
    private static Color Accent(Color source)
    {
        double max = Math.Max(source.R, Math.Max(source.G, source.B));
        double min = Math.Min(source.R, Math.Min(source.G, source.B));
        if (max - min < 24) return Rgb(37, 99, 235);
        double scale = 255d / Math.Max(1d, max);
        return Rgb((byte)Math.Clamp(source.R * scale, 0, 255), (byte)Math.Clamp(source.G * scale, 0, 255), (byte)Math.Clamp(source.B * scale, 0, 255));
    }
    private static Brush AccentBrush(Brush palette, double mix, byte alpha = 255)
    {
        var source = (palette as SolidColorBrush)?.Color ?? Rgb(80, 77, 76);
        var accent = Accent(source);
        var color = Rgb((byte)(accent.R * mix + source.R * (1 - mix)), (byte)(accent.G * mix + source.G * (1 - mix)), (byte)(accent.B * mix + source.B * (1 - mix)));
        color.A = alpha;
        return new SolidColorBrush(color);
    }
    public static Brush LyricHighlight(Brush palette) => AccentBrush(palette, 1);
    public static Brush LyricUnsung(Brush palette) => AccentBrush(palette, .72);
    public static Brush LyricNormal(Brush palette) => AccentBrush(palette, .32);
    public static Brush LyricHighlightGlow(Brush palette) => AccentBrush(palette, .9, 72);

}
