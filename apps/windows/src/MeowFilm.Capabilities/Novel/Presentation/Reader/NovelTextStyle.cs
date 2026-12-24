using Microsoft.Graphics.Canvas.Text;
using Windows.UI;

namespace MeowFilm.Capabilities;

internal static class NovelTextStyle
{
    internal static string[] FontFamilies() => CanvasTextFormat.GetSystemFontFamilies().Order().ToArray();
    internal static Color BodyColor(NovelAppearance value) => Color(value.Background);
    internal static bool IsDark(NovelAppearance value)
    {
        var bg = BodyColor(value);
        return 0.299 * bg.R + 0.587 * bg.G + 0.114 * bg.B < 128;
    }
    internal static Color PanelColor(NovelAppearance value)
    {
        var color = BodyColor(value);
        double amount = IsDark(value) ? .14 : .65;
        byte Mix(byte channel) => (byte)Math.Round(channel + (255 - channel) * amount);
        return Windows.UI.Color.FromArgb(242, Mix(color.R), Mix(color.G), Mix(color.B));
    }
    internal static Color PanelForeground(NovelAppearance value)
    {
        var panel = PanelColor(value);
        return 0.299 * panel.R + 0.587 * panel.G + 0.114 * panel.B < 128
            ? Microsoft.UI.Colors.White
            : Microsoft.UI.Colors.Black;
    }
    internal static Color Color(string value) => NovelAppearance.TryParseColor(value, out byte a, out byte r, out byte g, out byte b)
        ? Windows.UI.Color.FromArgb(a, r, g, b)
        : throw new FormatException("INVALID_COLOR");
}
