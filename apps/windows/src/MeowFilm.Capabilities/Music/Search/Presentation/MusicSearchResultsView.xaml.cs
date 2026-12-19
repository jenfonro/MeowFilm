using System.Collections.Specialized;
using System.ComponentModel;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Input;
using Windows.Foundation;
using Windows.System;

namespace MeowFilm.Capabilities;

/// <summary>Dedicated search surface. Its result sources never depend on the home or catalog route.</summary>
public partial class MusicSearchResultsView : UserControl
{
    public MusicSearchController Search { get; }
    private readonly MusicLibraryController library;
    private readonly MusicPlaybackCoordinator playback;
    private readonly MusicCatalogSectionDisplayCollection overview = new(), playlists = new();
    private readonly MusicCatalogContext context;
    private bool loadingMore;
    private MenuFlyout? menu;
    private string lastTab = "overview";
    private string lastQuery = "";
    private bool initialTabSynced;
    private FrameworkElement? hoveredSongRow;
    internal MusicSearchResultsView(MusicSearchController search, MusicLibraryController library, MusicPlaybackCoordinator playback)
    {
        Search = search; this.library = library; this.playback = playback;
        context = new(library, search.OpenCardAsync, search.PlayCardAsync, search.AppendCardAsync,
            search.ReportUiError, _ => { }, More: section => search.OpenSearchTabAsync(section.Id == "search-playlists" ? "playlists" : "songs"),
            PlaybackState: search.CatalogPlayback);
        InitializeComponent();
        overview.SetContext(context); overview.Observe(search.OverviewSections); OverviewItems.ItemsSource = overview.Items;
        playlists.SetContext(context); playlists.Observe(search.PlaylistSections);
        ArtworkItemsScope.SetItemKeySelector(SongsList, item => ((SongRow)item).SelectionKey);
        ArtworkItemsScope.SetItemResourcesSelector(SongsList, item => { var song = (SongRow)item; return [new ArtworkItemResource("cover", song.Cover, song.Id)]; });
        Loaded += (_, _) => { Search.PropertyChanged -= Changed; Search.PropertyChanged += Changed; Search.PlaylistSections.CollectionChanged -= PlaylistsChanged; Search.PlaylistSections.CollectionChanged += PlaylistsChanged; playback.PropertyChanged -= PlaybackChanged; playback.PropertyChanged += PlaybackChanged; Refresh(); };
        Unloaded += (_, _) => { if (IsLoaded) return; Search.PropertyChanged -= Changed; Search.PlaylistSections.CollectionChanged -= PlaylistsChanged; playback.PropertyChanged -= PlaybackChanged; menu?.Hide(); };
        Refresh();
    }
    private void PlaylistsChanged(object? sender, NotifyCollectionChangedEventArgs args) => RefreshPlaylists();
    private void RefreshPlaylists()
    {
        if (playlists.Items.FirstOrDefault() is not { } display) return;
        foreach (var card in display.Cards) card.Presentation = MusicCatalogCardLayout.Playlist;
        if (!ReferenceEquals(PlaylistsList.ItemsSource, display.Cards)) PlaylistsList.ItemsSource = display.Cards;
    }
    private void Changed(object? sender, PropertyChangedEventArgs args)
    {
        if (args.PropertyName == nameof(MusicContentController.Status)) NoticeOutlet.Post(this, Search.Status, Search);
        if (string.IsNullOrEmpty(args.PropertyName) || args.PropertyName == nameof(MusicSearchController.ActiveTab)) Refresh();
    }
    private void PlaybackChanged(object? sender, PropertyChangedEventArgs args)
    {
        if (string.IsNullOrEmpty(args.PropertyName) ||
            args.PropertyName is nameof(MusicPlaybackCoordinator.CurrentSongId) or nameof(MusicPlaybackCoordinator.PlaybackPresentationKey) or
                nameof(MusicPlaybackCoordinator.IsPlaying) or nameof(MusicPlaybackCoordinator.IsPlaybackBusy))
            RefreshSongRows();
    }
    private void Refresh()
    {
        bool tabChanged = lastTab != Search.ActiveTab;
        bool queryChanged = lastQuery != Search.ActiveQuery;
        bool restore = IsLoaded && (!initialTabSynced || tabChanged || queryChanged);
        if (restore)
        {
            if (initialTabSynced && tabChanged && !queryChanged) CaptureScroll(lastTab);
            lastTab = Search.ActiveTab;
            lastQuery = Search.ActiveQuery;
            initialTabSynced = true;
        }
        else if (!IsLoaded)
        {
            lastTab = Search.ActiveTab;
            lastQuery = Search.ActiveQuery;
        }
        OverviewScroll.Visibility = Search.IsSearchOverview && !Search.ShowSearchLoading ? Visibility.Visible : Visibility.Collapsed;
        SongsPage.Visibility = Search.IsSearchSongs ? Visibility.Visible : Visibility.Collapsed;
        PlaylistsList.Visibility = Search.IsSearchPlaylists ? Visibility.Visible : Visibility.Collapsed;
        RefreshPlaylists();
        if (restore) RestoreScroll(Search.ActiveTab);
    }
    private void CaptureScroll(string tab)
    { if (ScrollFor(tab) is { } scroll) Search.SetScrollOffset(tab, scroll.VerticalOffset); }
    private void RestoreScroll(string tab)
    { if (ScrollFor(tab) is { XamlRoot: not null } scroll) scroll.ChangeView(null, Search.GetScrollOffset(tab), null, true); }
    private static ScrollViewer? FindScrollViewer(DependencyObject root)
    {
        if (root is ScrollViewer scroll) return scroll;
        for (int index = 0; index < Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(root); index++)
            if (FindScrollViewer(Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(root, index)) is { } found) return found;
        return null;
    }
    private ScrollViewer? ScrollFor(string tab) => tab switch { "songs" => FindScrollViewer(SongsList), "playlists" => FindScrollViewer(PlaylistsList), _ => OverviewScroll };
    private async void Run(Func<Task> action)
    { try { await action(); } catch (Exception error) { Search.ReportUiError(error); } }
    private void Song_DoubleTapped(object sender, DoubleTappedRoutedEventArgs args)
    {
        if (args.OriginalSource is DependencyObject d) { while (d is not null && d is not ButtonBase) d = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(d); if (d is ButtonBase) return; }
        if (sender is not FrameworkElement { DataContext: SongRow song }) return;
        Search.SearchSelectedSong = song; args.Handled = true;
        if (!string.IsNullOrEmpty(song.Id) && playback.CurrentSongId == song.Id) Run(playback.TogglePlaybackAsync);
        else Run(() => Search.PlaySongAsync(song));
    }
    private void SongRow_PointerEntered(object sender, PointerRoutedEventArgs args)
    { if (sender is FrameworkElement row) { hoveredSongRow = row; RefreshSongRows(); } }
    private void SongRow_PointerExited(object sender, PointerRoutedEventArgs args)
    { if (sender is FrameworkElement row && ReferenceEquals(hoveredSongRow, row)) { hoveredSongRow = null; RefreshSongRows(); } }
    private void SongRow_Loaded(object sender, RoutedEventArgs args)
    { if (sender is FrameworkElement row && FindRow(row) is { } item) RefreshSongRows(); }
    private void SongRow_GotFocus(object sender, RoutedEventArgs args) => RefreshSongRows();
    private void SongRow_LostFocus(object sender, RoutedEventArgs args) => DispatcherQueue.TryEnqueue(RefreshSongRows);
    private void SongsList_GotFocus(object sender, RoutedEventArgs args) => RefreshSongRows();
    private void SongsList_LostFocus(object sender, RoutedEventArgs args) => DispatcherQueue.TryEnqueue(RefreshSongRows);
    private static ListViewItem? FindRow(DependencyObject? node)
    { while (node is not null) { if (node is ListViewItem item) return item; node = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(node); } return null; }
    private void RefreshSongRows()
    {
        for (int index = 0; index < SongsList.Items.Count; index++)
            if (SongsList.ContainerFromIndex(index) is ListViewItem item && item.ContentTemplateRoot is FrameworkElement root)
            {
                var song = item.Content as SongRow;
                bool current = song is not null && !string.IsNullOrEmpty(song.Id) && playback.CurrentSongId == song.Id;
                bool playing = current && playback.IsPlaying;
                bool hovered = ReferenceEquals(hoveredSongRow, root);
                if (root is Grid row)
                    row.Background = hovered ? (Microsoft.UI.Xaml.Media.Brush)DesktopVisual.Resource(root, "MeowFilm.Brush.ItemHover") : DesktopVisual.TransparentBrush;
                if (root.FindName("SongTitle") is TextBlock title) title.Foreground = (Microsoft.UI.Xaml.Media.Brush)DesktopVisual.Resource(root, current ? "MeowFilm.Brush.Accent" : "MeowFilm.Brush.Text");
                if (root.FindName("SongBars") is MusicEqualizerBars bars)
                {
                    bars.Visibility = current ? Visibility.Visible : Visibility.Collapsed;
                    bars.BarBrush = (Microsoft.UI.Xaml.Media.Brush)DesktopVisual.Resource(root, "MeowFilm.Brush.Accent");
                    bars.IsPlaying = playing;
                }
                AutomationProperties.SetItemStatus(item, current ? playing ? "正在播放" : "已暂停" : "");
                bool visible = hovered || root.FocusState == FocusState.Keyboard;
                if (root.FindName("SongActions") is StackPanel actions) { actions.Opacity = visible ? 1 : 0; actions.IsHitTestVisible = visible; }
                if (visible && song is not null && root.FindName("SongFavoriteButton") is FavoriteButton fav) _ = UpdateFavoriteAsync(item, song, fav);
            }
    }
    private async Task UpdateFavoriteAsync(ListViewItem item, SongRow song, FavoriteButton fav)
    { try { bool favorited = await library.IsSongFavoritedAsync(song); if (item.IsLoaded && ReferenceEquals(item.Content, song)) { fav.IsFavorited = favorited; AutomationProperties.SetName(fav, favorited ? "取消收藏" : "收藏"); } } catch (Exception error) { Search.ReportUiError(error); } }
    private void Favorite_Click(object sender, RoutedEventArgs args)
    { if (sender is FrameworkElement { Tag: SongRow song }) Run(async () => { await library.ToggleSongFavoriteAsync(song); RefreshSongRows(); }); }
    private void NextInQueue_Click(object sender, RoutedEventArgs args)
    { if (sender is FrameworkElement { Tag: SongRow song }) Run(() => Search.AppendSongAsync(song)); }
    private void SongMore_Click(object sender, RoutedEventArgs args)
    { if (sender is FrameworkElement { Tag: SongRow song } host) OpenSongMenu(host, song); }
    private void OpenSongMenu(FrameworkElement host, SongRow song, Point? position = null)
    {
        menu?.Hide(); menu = new();
        MusicContentMenus.PopulateSongMenu(menu, library, song, () => Search.PlaySongAsync(song), () => Search.AppendSongAsync(song), () => IsLoaded && ReferenceEquals(host.DataContext, song), similar: () => library.PlaySimilarSongsAsync(song), album: () => library.OpenSongAlbumAsync(song));
        MusicContentMenus.ApplyStyles(host, menu);
        if (position is { } point) menu.ShowAt(host, new FlyoutShowOptions { Position = point });
        else menu.ShowAt(host);
    }
    private void Song_KeyDown(object sender, KeyRoutedEventArgs args)
    { if (args.Key == VirtualKey.Enter && Search.SearchSelectedSong is { } song) { args.Handled = true; Run(() => Search.PlaySongAsync(song)); } }
    private void Song_RightTapped(object sender, RightTappedRoutedEventArgs args)
    {
        if (sender is not FrameworkElement { DataContext: SongRow song } host) return;
        OpenSongMenu(host, song, args.GetPosition(host)); args.Handled = true;
    }
    private void Playlists_SizeChanged(object sender, SizeChangedEventArgs args) => ApplyPlaylistCardMetrics();
    private void PlaylistPanel_Loaded(object sender, RoutedEventArgs args) => ApplyPlaylistCardMetrics();
    private void ApplyPlaylistCardMetrics()
    {
        if (PlaylistsList.ItemsPanelRoot is not ItemsWrapGrid panel || PlaylistsList.ActualWidth <= 0) return;
        double sidePad = Math.Max(40, (PlaylistsList.ActualWidth - 1490) / 2);
        PlaylistsList.Padding = new Thickness(sidePad, 0, Math.Max(0, sidePad - 16), 24);
        double availableWidth = Math.Max(0, PlaylistsList.ActualWidth - sidePad * 2);
        int columns = Math.Max(1, (int)Math.Ceiling((availableWidth + 16) / (168 + 16)));
        double scale = XamlRoot?.RasterizationScale ?? 1;
        double pitch = Math.Floor(((availableWidth + 16) / columns) * scale) / scale;
        double cardWidth = Math.Max(0, pitch - 16);
        double itemHeight = cardWidth + 48 + 20;
        if (panel.ItemWidth == pitch && panel.ItemHeight == itemHeight) return;
        panel.ItemWidth = pitch;
        panel.ItemHeight = itemHeight;
    }
    private async void End_Visible(FrameworkElement sender, EffectiveViewportChangedEventArgs args)
    {
        if (loadingMore || !IsLoaded || !Search.CanSearchMore || args.EffectiveViewport.Width <= 0 || args.EffectiveViewport.Height <= 0) return;
        int resultCount = Search.IsSearchSongs ? Search.SearchSongsSource.Count
            : Search.IsSearchPlaylists ? (Search.PlaylistSections.FirstOrDefault()?.Items.Count ?? 0) : 0;
        if (resultCount == 0) return;
        loadingMore = true;
        try { await Search.LoadMoreAsync(); }
        catch (Exception error) { Search.ReportUiError(error); }
        finally { loadingMore = false; }
    }
}
