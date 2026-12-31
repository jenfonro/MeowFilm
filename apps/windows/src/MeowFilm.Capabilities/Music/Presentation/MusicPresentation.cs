using Microsoft.UI.Xaml;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

internal sealed class MusicPresentation(MusicCapability module)
{
    private MusicView? page;
    private MusicSettingsView? settings;
    private MusicAppearanceView? appearance;
    private MusicCacheSettingsView? cache;
    private MusicPlayerView? player;
    private MusicPlayerDetailView? detail;
    private MusicQueueView? queue;
    private MusicQueueFlyAnimator? queueFly;
    private Microsoft.UI.Xaml.Controls.ContentControl? playerHost;
    private DesktopNavigationGroupAction? createPlaylist;
    internal MusicQueueFlyAnimator QueueFly => queueFly ??= new(() => player);
    internal DesktopNavigationGroupAction CreatePlaylistAction => createPlaylist ??= new("创建歌单", () => Page.OpenCreatePlaylistDialog(), () => module.CanEdit);
    internal MusicView Page => page ??= CreatePage();
    private MusicView CreatePage()
    {
        var view = new MusicView(module.Library, module.Home, module.Explore,
            module.Detail, module.Discovery, module.Application.Catalog, module.OptionalReads, module.Search,
            module.Playback, module.Queue, module.Preferences, CreatePlaylistAction, () => { }, QueueFly.AnimateFrom);
        void Refresh() => module.SetContentVisible(view.IsLoaded && view.Visibility == Visibility.Visible && DesktopPresentation.GetIsVisible(view));
        view.RegisterPropertyChangedCallback(DesktopPresentation.IsVisibleProperty, (_, _) => Refresh());
        view.RegisterPropertyChangedCallback(UIElement.VisibilityProperty, (_, _) => Refresh());
        view.Loaded += (_, _) => Refresh();
        view.Unloaded += (_, _) => { if (!view.IsLoaded) module.SetContentVisible(false); };
        return view;
    }
    internal MusicSettingsView Settings => settings ??= CreateSettings();
    private MusicSettingsView CreateSettings()
    {
        var view = new MusicSettingsView(module.Settings, module.Accounts);
        IDisposable? visibility = null;
        view.RegisterPropertyChangedCallback(DesktopPresentation.IsVisibleProperty, (_, _) =>
        { if (DesktopVisual.IsVisible(view) && DesktopPresentation.GetIsVisible(view)) module.SetContentVisible(false); });
        view.Loaded += (_, _) =>
        {
            visibility?.Dispose();
            visibility = DesktopVisual.ObserveVisibility(view, open =>
            {
                if (open && DesktopPresentation.GetIsVisible(view)) module.SetContentVisible(false);
                ObserveSettings(view.SetActiveAsync(open));
            });
        };
        view.Unloaded += (_, _) => { if (!view.IsLoaded) { visibility?.Dispose(); visibility = null; ObserveSettings(view.SetActiveAsync(false)); } };
        return view;
    }
    private static void ObserveSettings(Task task) => _ = task.ContinueWith(done => { _ = done.Exception; },
        CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
    internal MusicAppearanceView Appearance => appearance ??= new MusicAppearanceView(module.Settings);
    internal MusicCacheSettingsView CacheSettings => cache ??= new MusicCacheSettingsView(module.Settings);
    internal MusicPlayerView Player => player ??= new MusicPlayerView(module.Playback, module.Queue, module.Lyrics, module.Application.Collections);
    internal MusicPlayerDetailView Detail => detail ??= CreateDetail();
    private MusicPlayerDetailView CreateDetail()
    {
        var view = new MusicPlayerDetailView(module.Playback, module.Lyrics, Player);
        view.PlayerReleased += released =>
        {
            if (playerHost is not null) playerHost.Content = released;
        };
        return view;
    }
    internal MusicQueueView Queue => queue ??= new MusicQueueView(module.Queue);
    internal FrameworkElement ResolveModalAnchor(MusicModalAnchor anchor) => anchor switch
    { MusicModalAnchor.Settings => Settings, MusicModalAnchor.Player => Player, _ => settings is { IsLoaded: true } s && DesktopVisual.IsVisible(s) ? s : Player.IsLoaded ? Player : Page };
    internal Task DeactivateSettingsAsync() => settings?.SetActiveAsync(false) ?? Task.CompletedTask;
    internal void PrepareDetail() { if (!Detail.IsHostingPlayer) playerHost = Player.Parent as Microsoft.UI.Xaml.Controls.ContentControl; Detail.OpenSurface(); }
    internal void DeactivateDetail() => detail?.Deactivate();
    internal void Dispose() => queueFly?.Dispose();
}
