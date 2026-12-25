namespace MeowFilm.Desktop;

internal readonly record struct ShellWindowStartupSize(
    double Width, double Height, double MinWidth, double MinHeight)
{
    internal static ShellWindowStartupSize Calculate(int screenPixelWidth, int screenPixelHeight, uint dpi)
    {
        double scale = dpi / 96d;
        double width = screenPixelWidth / scale, height = screenPixelHeight / scale;
        return new(Math.Min(1240, width * .88), Math.Min(800, height * .88),
            Math.Min(900, width), Math.Min(580, height));
    }

    internal static void ApplyToPrimaryScreen(DesktopWindow window, nint handle)
    {
        var area = Microsoft.UI.Windowing.DisplayArea.GetFromWindowId(window.AppWindow.Id, Microsoft.UI.Windowing.DisplayAreaFallback.Nearest).WorkArea;
        var size = Calculate(area.Width, area.Height, NativeWin32.GetDpiForWindow(handle));
        window.MinWidth = size.MinWidth;
        window.MinHeight = size.MinHeight;
        window.Resize(size.Width, size.Height);
        window.AppWindow.Move(new Windows.Graphics.PointInt32(area.X + (area.Width - window.AppWindow.Size.Width) / 2, area.Y + (area.Height - window.AppWindow.Size.Height) / 2));
    }

}
