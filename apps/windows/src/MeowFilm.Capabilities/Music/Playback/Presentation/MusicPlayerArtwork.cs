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
    private static Color SourceColor(Brush palette) =>
        palette is SolidColorBrush solid ? solid.Color :
        palette is RadialGradientBrush { GradientStops.Count: > 0 } radial ? radial.GradientStops[0].Color :
        Rgb(80, 77, 76);

    private static Color HighlightColor(Color source)
    {
        double max = Math.Max(source.R, Math.Max(source.G, source.B));
        double min = Math.Min(source.R, Math.Min(source.G, source.B));
        if (max - min < 24 || source.R >= source.B && source.G >= source.B) return Rgb(62, 227, 255);
        if (source.G == max) return Rgb(78, 255, 198);
        if (source.B == max && source.G > source.R) return Rgb(80, 218, 255);
        return Rgb(255, 153, 237);
    }

    public static Brush LyricHighlight(Brush palette) => new SolidColorBrush(HighlightColor(SourceColor(palette)));
    public static Brush LyricUnsung(Brush _) => new SolidColorBrush(Rgb(165, 172, 184));
    public static Brush LyricNormal(Brush _) => new SolidColorBrush(Rgb(198, 204, 216));
    public static Brush LyricHighlightGlow(Brush palette)
    {
        var c = HighlightColor(SourceColor(palette));
        return new SolidColorBrush(Color.FromArgb(84, c.R, c.G, c.B));
    }

}
