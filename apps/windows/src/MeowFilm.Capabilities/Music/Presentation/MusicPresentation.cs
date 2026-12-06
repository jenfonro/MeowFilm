using Microsoft.UI.Xaml;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;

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
    private Microsoft.UI.Xaml.Controls.ContentControl? playerHost;
    private DesktopNavigationGroupAction? createPlaylist;
    private IDisposable? pageVisibility, settingsVisibility;
    private T WithArtwork<T>(T view) where T : FrameworkElement { ArtworkScope.SetLoader(view, module.ArtworkLoader); return view; }
    internal DesktopNavigationGroupAction CreatePlaylistAction => createPlaylist ??= new("创建歌单", () => Page.OpenCreatePlaylistDialog(), () => module.CanEdit);
    internal MusicView Page => page ??= CreatePage();
    private MusicView CreatePage()
    {
        var view = WithArtwork(new MusicView(module.Library, module.Home, module.Explore,
            module.Detail, module.Discovery, module.Application.Catalog, module.OptionalReads, CreatePlaylistAction, () => { }));
        view.Loaded += (_, _) => pageVisibility ??= DesktopVisual.ObserveVisibility(view, module.SetContentVisible);
        view.Unloaded += (_, _) => { if (!view.IsLoaded) { pageVisibility?.Dispose(); pageVisibility = null; module.SetContentVisible(false); } };
        return view;
    }
    internal MusicSettingsView Settings => settings ??= CreateSettings();
    private MusicSettingsView CreateSettings()
    {
        var view = WithArtwork(new MusicSettingsView(module.Settings, module.Accounts));
        view.Loaded += (_, _) => settingsVisibility ??= DesktopVisual.ObserveVisibility(view, visible =>
        { if (visible) module.SetContentVisible(false); ObserveSettings(view.SetActiveAsync(visible)); });
        view.Unloaded += (_, _) => { if (!view.IsLoaded) { settingsVisibility?.Dispose(); settingsVisibility = null; } };
        return view;
    }
    private static void ObserveSettings(Task task) => _ = task.ContinueWith(done => { _ = done.Exception; },
        CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
    internal MusicAppearanceView Appearance => appearance ??= WithArtwork(new MusicAppearanceView(module.Settings));
    internal MusicCacheSettingsView CacheSettings => cache ??= WithArtwork(new MusicCacheSettingsView(module.Settings));
    internal MusicPlayerView Player => player ??= WithArtwork(new MusicPlayerView(module.Playback, module.Queue, module.Lyrics, module.Application.Collections));
    internal MusicPlayerDetailView Detail => detail ??= CreateDetail();
    private MusicPlayerDetailView CreateDetail()
    {
        var view = WithArtwork(new MusicPlayerDetailView(module.Playback, module.Lyrics, Player));
        view.PlayerReleased += released =>
        {
            if (playerHost is not null) playerHost.Content = released;
        };
        return view;
    }
    internal MusicQueueView Queue => queue ??= WithArtwork(new MusicQueueView(module.Queue));
    internal FrameworkElement ResolveModalAnchor(MusicModalAnchor anchor) => anchor switch
    { MusicModalAnchor.Settings => Settings, MusicModalAnchor.Player => Player, _ => settings is { IsLoaded: true } s && DesktopVisual.IsVisible(s) ? s : Player.IsLoaded ? Player : Page };
    internal Task DeactivateSettingsAsync() => settings?.SetActiveAsync(false) ?? Task.CompletedTask;
    internal void PrepareDetail() => playerHost = Player.Parent as Microsoft.UI.Xaml.Controls.ContentControl;
    internal void DeactivateDetail() => detail?.Deactivate();
}
