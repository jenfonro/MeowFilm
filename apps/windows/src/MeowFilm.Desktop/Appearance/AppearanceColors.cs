using System.Globalization;
using Microsoft.UI;
using Windows.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Desktop;

public static class AppearanceColors
{
    public const string DefaultColor = "#E6F3FB";
    public const string DefaultAccent = "#2563EB";
    private static readonly string[] Stops = ["#E4F2FC", "#EBF5FC", "#F5F8FB", "#F7F9FC"];
    private static readonly double[] Offsets = [0, .24, .58, 1];
    private static readonly double[] Tint = [.18, .12, .06, .025];
    [ThreadStatic] private static Brush? defaultBackground;
    public static Brush DefaultBackground => defaultBackground ??= Background(DefaultColor);
    // Independent view dictionaries share the mutable palette on their UI thread.
    [ThreadStatic] private static PaletteColor? floatingSurface;
    [ThreadStatic] private static PaletteColor? itemHover;
    [ThreadStatic] private static PaletteColor? itemSelected;
    [ThreadStatic] private static PaletteColor? inputSurface;
    private static PaletteColor Floating => floatingSurface ??= new(TintColor(DefaultColor, .10, 255));
    private static PaletteColor Hover => itemHover ??= new(ThemeHighlight(DefaultColor, .78, .10, .12));
    private static PaletteColor Selected => itemSelected ??= new(ThemeHighlight(DefaultColor, .64, .14, .22));
    private static PaletteColor Input => inputSurface ??= new(TintColor(DefaultColor, .12, 250));
    public static SolidColorBrush FloatingSurface => Floating.Brush;
    public static SolidColorBrush ItemHover => Hover.Brush;
    public static SolidColorBrush ItemSelected => Selected.Brush;
    public static SolidColorBrush InputSurface => Input.Brush;

    internal static void ApplyFloatingPalette(string color)
    {
        Floating.Color = TintColor(color, .10, 255);
        Hover.Color = ThemeHighlight(color, .78, .10, .12);
        Selected.Color = ThemeHighlight(color, .64, .14, .22);
        Input.Color = TintColor(color, .12, 250);
    }

    private static Color ThemeHighlight(string value, double white, double theme, double accent)
    {
        if (!TryParse(value, out var color)) throw new ArgumentException("Invalid color.", nameof(value));
        TryParse(DefaultAccent, out var green);
        byte Mix(byte themeChannel, byte accentChannel) => (byte)Math.Round(255 * white + themeChannel * theme + accentChannel * accent);
        return Color.FromArgb(255, Mix(color.R, green.R), Mix(color.G, green.G), Mix(color.B, green.B));
    }

    private static Color TintColor(string value, double amount, byte neutral)
    {
        if (!TryParse(value, out var color)) throw new ArgumentException("Invalid color.", nameof(value));
        byte Mix(byte channel) => (byte)Math.Round(neutral * (1 - amount) + channel * amount);
        return Color.FromArgb(255, Mix(color.R), Mix(color.G), Mix(color.B));
    }

    private sealed class PaletteColor(Color color)
    {
        public SolidColorBrush Brush { get; } = new(color);
        public Color Color { get => Brush.Color; set => Brush.Color = value; }
    }

    public static bool TryParse(string? value, out Color color)
    {
        color = default;
        if (value is not { Length: 7 } || value[0] != '#' ||
            !uint.TryParse(value.AsSpan(1), NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out uint rgb))
            return false;
        color = Color.FromArgb(255, (byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb);
        return true;
    }

    public static string Hex(Color color) => $"#{color.R:X2}{color.G:X2}{color.B:X2}";

    public static IReadOnlyDictionary<string, Color> LightAccentResources(string accent = DefaultAccent) => AccentResources(accent, false);
    public static IReadOnlyDictionary<string, Color> DarkAccentResources(string accent = DefaultAccent) => AccentResources(accent, true);
    private static IReadOnlyDictionary<string, Color> AccentResources(string accent, bool dark)
    {
        if (!TryParse(accent, out var color)) throw new ArgumentException("Invalid color.", nameof(accent));
        var foreground = dark ? Color.FromArgb(255, 255, 255, 255) : Color.FromArgb(255, 255, 255, 255);
        var surface = dark ? Color.FromArgb(255, 15, 23, 42) : Color.FromArgb(255, 255, 255, 255);
        return new Dictionary<string, Color> { ["MeowFilm.Accent"] = color, ["MeowFilm.AccentForeground"] = foreground, ["MeowFilm.AccentSurface"] = surface };
    }

    public static Brush Background(string value)
    {
        if (!TryParse(value, out var chosen)) throw new ArgumentException("Invalid color.", nameof(value));
        TryParse(DefaultColor, out var original);
        var brush = new LinearGradientBrush { StartPoint = new(0, 0), EndPoint = new(0, 1) };
        for (int i = 0; i < Stops.Length; i++)
        {
            TryParse(Stops[i], out var stop);
            // Keep the reference's light canvas and neutral middle, tinting its
            // existing layers rather than laying a saturated color over the page.
            byte Channel(byte source, byte picked, byte baseline) =>
                (byte)Math.Clamp(Math.Round(source + (picked - baseline) * Tint[i]), 0, 255);
            brush.GradientStops.Add(new GradientStop { Color = Color.FromArgb(255, Channel(stop.R, chosen.R, original.R),
                Channel(stop.G, chosen.G, original.G), Channel(stop.B, chosen.B, original.B)), Offset = Offsets[i] });
        }
        return brush;
    }
}

public sealed class AppearanceResources : ResourceDictionary
{
    public AppearanceResources()
    {
        this["MeowFilm.Brush.AppBackground"] = AppearanceColors.DefaultBackground;
    }
}

public sealed class LightAppearancePaletteResources : ResourceDictionary
{
    public LightAppearancePaletteResources()
    {
        this["MeowFilm.Brush.FloatingSurface"] = AppearanceColors.FloatingSurface;
        this["MeowFilm.Brush.ItemHover"] = AppearanceColors.ItemHover;
        this["MeowFilm.Brush.ItemSelected"] = AppearanceColors.ItemSelected;
        this["MeowFilm.Brush.InputSurface"] = AppearanceColors.InputSurface;
    }
}


public sealed class LightAccentResources : ResourceDictionary
{
    public LightAccentResources()
    {
        var accent = AppearanceColors.DefaultAccent;
        this["MeowFilm.Brush.Accent"] = new SolidColorBrush(AppearanceColors.TryParse(accent, out var c) ? c : Colors.Blue);
        this["MeowFilm.Brush.AccentHover"] = new SolidColorBrush(Color.FromArgb(255, 29, 78, 216));
        this["MeowFilm.Brush.AccentText"] = new SolidColorBrush(Color.FromArgb(255, 27, 71, 169));
        this["MeowFilm.Brush.AccentSurface"] = new SolidColorBrush(Color.FromArgb(255, 234, 241, 255));
    }
}

public sealed class DarkAccentResources : ResourceDictionary
{
    public DarkAccentResources()
    {
        this["MeowFilm.Brush.Accent"] = new SolidColorBrush(Color.FromArgb(255, 37, 99, 235));
        this["MeowFilm.Brush.AccentHover"] = new SolidColorBrush(Color.FromArgb(255, 29, 78, 216));
        this["MeowFilm.Brush.AccentText"] = new SolidColorBrush(Color.FromArgb(255, 135, 169, 244));
        this["MeowFilm.Brush.AccentSurface"] = new SolidColorBrush(Color.FromArgb(255, 21, 42, 69));
    }
}
