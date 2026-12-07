using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

internal static class MusicContentMenus
{
    internal static void ApplyStyles(FrameworkElement host, MenuFlyout menu)
    {
        menu.Placement = Microsoft.UI.Xaml.Controls.Primitives.FlyoutPlacementMode.BottomEdgeAlignedLeft;
        menu.XamlRoot = host.XamlRoot;
        menu.MenuFlyoutPresenterStyle = (Style)DesktopVisual.Resource(host, "MeowFilm.ContextMenu");
        var itemStyle = (Style)DesktopVisual.Resource(host, "MeowFilm.MenuItem");
        var text = (Brush)DesktopVisual.Resource(host, "MeowFilm.Brush.Text");
        var font = DesktopTypography.AutoFontFamily;
        foreach (var item in menu.Items) Apply(item);
        void Apply(MenuFlyoutItemBase item)
        {
            if (item is MenuFlyoutItem action) action.Style = itemStyle;
            item.FontWeight = Microsoft.UI.Text.FontWeights.Normal;
            item.FontFamily = font;
            item.Foreground = text;
            if (item is MenuFlyoutSubItem submenu)
                foreach (var child in submenu.Items) Apply(child);
        }
    }

    private static MenuFlyoutItemBase AddItem(ICollection<MenuFlyoutItemBase> items, string title, bool enabled,
        Func<Task>? action = null, Action<Exception>? onError = null)
    {
        if (action is null)
        {
            var submenu = new MenuFlyoutSubItem { Text = title, IsEnabled = enabled };
            items.Add(submenu);
            return submenu;
        }
        var item = new MenuFlyoutItem { Text = title, IsEnabled = enabled };
        item.Click += async (_, _) =>
        {
            try { await action(); }
            catch (OperationCanceledException) { }
            catch (Exception error) { onError?.Invoke(error); }
        };
        items.Add(item);
        return item;
    }

    internal static void PopulatePlaylistMenu(MenuFlyout menu, MusicLibraryController library, MusicCatalogCard card,
        Func<Task> open, Func<Task> play, Func<Task> append, Func<bool> current)
    {
        AddItem(menu.Items, "查看歌单", current() && card.CanOpen, () => current() ? open() : Task.CompletedTask, library.ReportUiError);
        AddItem(menu.Items, "播放", current() && card.CanPlay, () => current() ? play() : Task.CompletedTask, library.ReportUiError);
        AddItem(menu.Items, "下一首播放", current() && card.CanPlay, () => current() ? append() : Task.CompletedTask, library.ReportUiError);
    }
    internal static void PopulateSongMenu(MenuFlyout menu, MusicLibraryController library, SongRow song,
        Func<Task> play, Func<Task> append, Func<bool> current, Func<Task>? remove = null)
    {
        Task Run(Func<Task> action) => current() ? action() : Task.CompletedTask;
        AddItem(menu.Items, "播放", current(), () => Run(play), library.ReportUiError);
        AddItem(menu.Items, "下一首播放", current(), () => Run(append), library.ReportUiError);
        AddItem(menu.Items, "收藏", current(), () => Run(() => library.ToggleSongFavoriteAsync(song)), library.ReportUiError);
        var playlists = (MenuFlyoutSubItem)AddItem(menu.Items, "添加到歌单", current());
        foreach (var playlist in library.Playlists)
            AddItem(playlists.Items, playlist.Name, current(), () => Run(() => library.AddSongToPlaylistAsync(song, playlist.Id)), library.ReportUiError);
        if (remove is not null) AddItem(menu.Items, "移除", current(), () => Run(remove), library.ReportUiError);
    }
}
