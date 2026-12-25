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
        if (max - min < 24) return Rgb(147, 197, 253); // #93C5FD
        double scale = 255d / Math.Max(1d, max);
        double r = Math.Clamp(source.R * scale, 0, 255);
        double g = Math.Clamp(source.G * scale, 0, 255);
        double b = Math.Clamp(source.B * scale, 0, 255);
        // Lift with Sky-100 (#E0F2FE) so active lyric highlight always clears WCAG AA on dark blurred cover.
        byte outR = (byte)Math.Clamp(Math.Round(r * 0.56 + 224 * 0.44), 0, 255);
        byte outG = (byte)Math.Clamp(Math.Round(g * 0.56 + 242 * 0.44), 0, 255);
        byte outB = (byte)Math.Clamp(Math.Round(b * 0.56 + 254 * 0.44), 0, 255);
        return Rgb(outR, outG, outB);
    }

    public static Brush LyricHighlight(Brush palette) => new SolidColorBrush(HighlightColor(SourceColor(palette)));
    public static Brush LyricUnsung(Brush _) => new SolidColorBrush(Rgb(232, 238, 247));
    public static Brush LyricNormal(Brush _) => new SolidColorBrush(Rgb(220, 226, 238));
    public static Brush LyricHighlightGlow(Brush palette)
    {
        var c = HighlightColor(SourceColor(palette));
        return new SolidColorBrush(Color.FromArgb(84, c.R, c.G, c.B));
    }

}
