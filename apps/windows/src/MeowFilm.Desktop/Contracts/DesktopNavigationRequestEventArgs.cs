namespace MeowFilm.Desktop;

public sealed class DesktopNavigationRequestEventArgs : EventArgs
{
    public DesktopNavigationRequestEventArgs(string route, bool fromPlayer = false, bool activateModule = false)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(route);
        Route = route;
        FromPlayer = fromPlayer;
        ActivateModule = activateModule;
    }

    public bool FromPlayer { get; }
    public bool IsBack { get; }
    public bool ActivateModule { get; }

    private DesktopNavigationRequestEventArgs(string route, bool fromPlayer, bool isBack, bool activateModule)
    { Route = route; FromPlayer = fromPlayer; IsBack = isBack; ActivateModule = activateModule; }

    public static DesktopNavigationRequestEventArgs Back(string fallbackRoute)
    { ArgumentException.ThrowIfNullOrWhiteSpace(fallbackRoute); return new(fallbackRoute, false, true, false); }
    public string Route { get; }
}
