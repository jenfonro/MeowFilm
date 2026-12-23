namespace MeowFilm.Desktop;

public sealed class DesktopNavigationRequestEventArgs : EventArgs
{
    public DesktopNavigationRequestEventArgs(string route, bool fromPlayer = false)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(route);
        Route = route;
        FromPlayer = fromPlayer;
    }

    public bool FromPlayer { get; }
    public bool IsBack { get; }

    private DesktopNavigationRequestEventArgs(string route, bool fromPlayer, bool isBack)
    { Route = route; FromPlayer = fromPlayer; IsBack = isBack; }

    public static DesktopNavigationRequestEventArgs Back(string fallbackRoute)
    { ArgumentException.ThrowIfNullOrWhiteSpace(fallbackRoute); return new(fallbackRoute, false, true); }
    public string Route { get; }
}
