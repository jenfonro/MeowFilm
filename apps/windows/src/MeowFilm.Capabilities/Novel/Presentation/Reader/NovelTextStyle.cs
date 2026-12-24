using Microsoft.Graphics.Canvas.Text;
using Windows.UI;

namespace MeowFilm.Capabilities;

internal static class NovelTextStyle
{
    internal static string[] FontFamilies() => CanvasTextFormat.GetSystemFontFamilies().Order().ToArray();

    internal static Color Color(string value) => NovelAppearance.TryParseColor(value, out byte a, out byte r, out byte g, out byte b)
        ? Windows.UI.Color.FromArgb(a, r, g, b)
        : throw new FormatException("INVALID_COLOR");

    internal static Color StageColor(NovelAppearance value) => Color(value.ResolvedStageColor);
    internal static Color BodyColor(NovelAppearance value) => Color(value.ResolvedPaperColor);
    internal static Color PopupColor(NovelAppearance value) => Color(value.ResolvedPopupColor);
    internal static Color TextColor(NovelAppearance value) => Color(value.Foreground);

    internal static bool IsDark(NovelAppearance value)
    {
        var bg = BodyColor(value);
        return 0.299 * bg.R + 0.587 * bg.G + 0.114 * bg.B < 128;
    }

    internal static Color PaperBorderColor(NovelAppearance value) =>
        IsDark(value)
            ? Windows.UI.Color.FromArgb(255, 0x34, 0x37, 0x3C)
            : Windows.UI.Color.FromArgb(255, 0xD8, 0xD4, 0xCA);

    internal static Color PanelColor(NovelAppearance value)
    {
        var popup = PopupColor(value);
        return Windows.UI.Color.FromArgb(248, popup.R, popup.G, popup.B);
    }

    internal static Color PanelForeground(NovelAppearance value) =>
        IsDark(value)
            ? Windows.UI.Color.FromArgb(255, 0xD8, 0xDC, 0xE2)
            : Windows.UI.Color.FromArgb(255, 0x2E, 0x26, 0x1D);

    internal static Color PanelMutedForeground(NovelAppearance value) =>
        IsDark(value)
            ? Windows.UI.Color.FromArgb(0xA8, 0xD8, 0xDC, 0xE2)
            : Windows.UI.Color.FromArgb(0xA0, 0x2E, 0x26, 0x1D);

    internal static Color PanelCellColor(NovelAppearance value)
    {
        if (IsDark(value))
            return Windows.UI.Color.FromArgb(255, 0x2C, 0x2F, 0x34);
        var popup = PopupColor(value);
        byte Mix(byte src, byte dst) => (byte)Math.Round(src + (dst - src) * 0.11);
        return Windows.UI.Color.FromArgb(255, Mix(popup.R, 0x78), Mix(popup.G, 0x68), Mix(popup.B, 0x4B));
    }

    internal static Color PanelSelectedCellColor(NovelAppearance value) =>
        IsDark(value)
            ? Windows.UI.Color.FromArgb(255, 0xD0, 0xC9, 0xB8)
            : Windows.UI.Color.FromArgb(255, 0xFF, 0xFF, 0xFF);

    internal static Color PanelSelectedForeground(NovelAppearance value) =>
        Windows.UI.Color.FromArgb(255, 0x26, 0x22, 0x1B);

    internal static Color PanelBorderColor(NovelAppearance value) =>
        IsDark(value)
            ? Windows.UI.Color.FromArgb(0x2E, 0xFF, 0xFF, 0xFF)
            : Windows.UI.Color.FromArgb(0x2E, 0x78, 0x68, 0x4B);

    internal static Color AccentColor(NovelAppearance value) =>
        IsDark(value)
            ? Windows.UI.Color.FromArgb(255, 0x64, 0xD2, 0xFF)
            : Windows.UI.Color.FromArgb(255, 0x00, 0x7A, 0xFF);

    internal static Color AccentSoftColor(NovelAppearance value) =>
        IsDark(value)
            ? Windows.UI.Color.FromArgb(0x2A, 0x64, 0xD2, 0xFF)
            : Windows.UI.Color.FromArgb(0x1A, 0x00, 0x7A, 0xFF);

    internal static Color DangerColor => Windows.UI.Color.FromArgb(255, 255, 59, 48);

    internal static Color DangerSoftColor(NovelAppearance value) =>
        Windows.UI.Color.FromArgb((byte)(IsDark(value) ? 52 : 32), 255, 59, 48);
}
