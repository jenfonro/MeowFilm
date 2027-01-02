using System.Collections.Specialized;
using System.Collections.ObjectModel;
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
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

/// <summary>Dedicated search surface. Its result sources never depend on the home or catalog route.</summary>
public partial class MusicSearchResultsView : UserControl
{
    public MusicSearchController Search { get; }
    private readonly MusicLibraryController library;
    private readonly MusicPlaybackCoordinator playback;
    private readonly Action<FrameworkElement>? animateQueueAdd;
    private readonly MusicCatalogSectionDisplayCollection overview = new(), playlists = new();
    private readonly MusicCatalogContext context;
    private bool loadingMore;
    private MenuFlyout? menu;
    private MenuFlyoutItem? menuFavoriteItem;
    private SongRow? menuFavoriteSong;
    private string lastTab = "overview";
    private string lastQuery = "";
    private bool initialTabSynced;
    private ListViewItem? hoveredSongItem, activeSongItem, menuSongItem;
    private readonly Dictionary<string, ListViewItem> realizedSongItems = new(StringComparer.Ordinal);
    private readonly Dictionary<ListViewItem, string> realizedSongIds = new();
    private readonly Dictionary<string, ListViewItem> realizedSongKeyItems = new(StringComparer.Ordinal);
    private readonly Dictionary<ListViewItem, string> realizedSongKeys = new();
    private Brush? rowHoverBrush, rowTextBrush, rowAccentBrush;
    private IDisposable? rowThemeObserver;
    internal MusicSearchResultsView(MusicSearchController search, MusicLibraryController library, MusicPlaybackCoordinator playback,
        Action<FrameworkElement>? animateQueueAdd = null)
    {
        Search = search; this.library = library; this.playback = playback; this.animateQueueAdd = animateQueueAdd;
        context = new(library, search.OpenCardAsync, search.PlayCardAsync, search.AppendCardAsync,
            search.ReportUiError, _ => { }, More: section => search.OpenSearchTabAsync(section.Id == "search-playlists" ? "playlists" : "songs"),
            AppendSongs: search.AppendLoadedSongsAsync, PlaybackState: search.CatalogPlayback, AnimateQueueAdd: animateQueueAdd);
        InitializeComponent();
        overview.SetContext(context); overview.Observe(search.OverviewSections); OverviewItems.ItemsSource = overview.Items;
        playlists.SetContext(context); playlists.Observe(search.PlaylistSections);
        PlaylistsList.BeforeMeasureWidth = ApplyPlaylistCardMetrics;
        ArtworkItemsScope.SetItemKeySelector(PlaylistsList, item => ((MusicCatalogCard)item).Key);
        ArtworkItemsScope.SetItemResourcesSelector(PlaylistsList, item => MusicCatalogCardView.ArtworkResources((MusicCatalogCard)item));
        ArtworkItemsScope.SetItemKeySelector(SongsList, item => ((SongRow)item).SelectionKey);
        ArtworkItemsScope.SetItemResourcesSelector(SongsList, item => { var song = (SongRow)item; return [new ArtworkItemResource("cover", song.Cover, song.Id)]; });
        SongsList.ContainerContentChanging += (_, args) =>
        {
            if (args.InRecycleQueue && args.ItemContainer is ListViewItem recycled) PruneSongRow(recycled);
            else if (!args.InRecycleQueue && args.Phase == 0 && args.ItemContainer is ListViewItem item && args.Item is SongRow)
                UpdateSongRow(item);
        };
        Loaded += (_, _) => { Search.PropertyChanged -= Changed; Search.PropertyChanged += Changed; Search.PlaylistSections.CollectionChanged -= PlaylistsChanged; Search.PlaylistSections.CollectionChanged += PlaylistsChanged; playback.PropertyChanged -= PlaybackChanged; playback.PropertyChanged += PlaybackChanged; library.SongFavoritesChanged -= SongFavoritesChanged; library.SongFavoritesChanged += SongFavoritesChanged; rowThemeObserver?.Dispose(); rowThemeObserver = DesktopTheme.Observe(this, RefreshRowPalette); RefreshRowPalette(); Refresh(); };
        Unloaded += (_, _) => { if (IsLoaded) return; Search.PropertyChanged -= Changed; Search.PlaylistSections.CollectionChanged -= PlaylistsChanged; playback.PropertyChanged -= PlaybackChanged; library.SongFavoritesChanged -= SongFavoritesChanged; rowThemeObserver?.Dispose(); rowThemeObserver = null; menu?.Hide(); realizedSongIds.Clear(); realizedSongItems.Clear(); realizedSongKeyItems.Clear(); realizedSongKeys.Clear(); hoveredSongItem = activeSongItem = menuSongItem = null; };
        Refresh();
    }
    private void PlaylistsChanged(object? sender, NotifyCollectionChangedEventArgs args) => RefreshPlaylists();
    private void RefreshPlaylists()
    {
        var playlistCards = playlists.Items.FirstOrDefault()?.Items;
        if (!ReferenceEquals(PlaylistsList.ItemsSource, playlistCards)) PlaylistsList.ItemsSource = playlistCards;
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
            UpdatePlaybackRows();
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
        OverviewScroll.Visibility = Search.IsSearchOverview && !Search.ShowSearchEmpty ? Visibility.Visible : Visibility.Collapsed;
        SongsPage.Visibility = Search.IsSearchSongs ? Visibility.Visible : Visibility.Collapsed;
        PlaylistsList.Visibility = Search.IsSearchPlaylists ? Visibility.Visible : Visibility.Collapsed;
        RefreshPlaylists();
        if (restore) RestoreScroll(Search.ActiveTab);
    }
    private void CaptureScroll(string tab)
    { if (ScrollFor(tab) is { } scroll) Search.SetScrollOffset(tab, scroll.VerticalOffset); }
    private void RestoreScroll(string tab)
    { if (ScrollFor(tab) is { XamlRoot: not null } scroll) scroll.ChangeView(null, Search.GetScrollOffset(tab), null, true); }
    private ScrollViewer? ScrollFor(string tab) => tab switch { "songs" => FindScrollViewer(SongsList), "playlists" => PlaylistsList.ScrollHost, _ => OverviewScroll };
    private static ScrollViewer? FindScrollViewer(DependencyObject root)
    {
        if (root is ScrollViewer viewer) return viewer;
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
            if (FindScrollViewer(VisualTreeHelper.GetChild(root, i)) is { } found) return found;
        return null;
    }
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
    { if (sender is FrameworkElement row && FindRow(row) is { } item) { var previous = hoveredSongItem; hoveredSongItem = item; if (previous is { IsLoaded: true }) UpdateSongRowHighlight(previous); UpdateSongRowHighlight(item); } }
    private void SongRow_PointerExited(object sender, PointerRoutedEventArgs args)
    { if (sender is FrameworkElement row && FindRow(row) is { } item && ReferenceEquals(hoveredSongItem, item)) { hoveredSongItem = null; UpdateSongRowHighlight(item); } }
    private void SongRow_Loaded(object sender, RoutedEventArgs args)
    { if (sender is FrameworkElement row && FindRow(row) is { } item) UpdateSongRow(item); }
    private void SongRow_GotFocus(object sender, RoutedEventArgs args)
    { if (sender is FrameworkElement { DataContext: SongRow song }) Search.SearchSelectedSong = song; }
    private static ListViewItem? FindRow(DependencyObject? node)
    { while (node is not null) { if (node is ListViewItem item) return item; node = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(node); } return null; }
    private void RefreshRowPalette()
    {
        rowHoverBrush = (Brush)DesktopVisual.Resource(this, "MeowFilm.Brush.ItemHover");
        rowTextBrush = (Brush)DesktopVisual.Resource(this, "MeowFilm.Brush.Text");
        rowAccentBrush = (Brush)DesktopVisual.Resource(this, "MeowFilm.Brush.Accent");
        foreach (var item in realizedSongIds.Keys.ToArray())
        {
            if (item.IsLoaded) UpdateSongRow(item);
            else PruneSongRow(item);
        }
    }
    private void PruneSongRow(ListViewItem item)
    {
        if (realizedSongIds.Remove(item, out var songId) && realizedSongItems.TryGetValue(songId, out var registered) && ReferenceEquals(registered, item))
            realizedSongItems.Remove(songId);
        if (ReferenceEquals(hoveredSongItem, item)) hoveredSongItem = null;
        if (ReferenceEquals(activeSongItem, item)) activeSongItem = null;
        if (realizedSongKeys.Remove(item, out var selectionKey) && realizedSongKeyItems.TryGetValue(selectionKey, out var keyed) && ReferenceEquals(keyed, item)) realizedSongKeyItems.Remove(selectionKey);
        if (ReferenceEquals(menuSongItem, item)) menuSongItem = null;
    }
    private void UpdatePlaybackRows()
    {
        var previous = activeSongItem;
        activeSongItem = !string.IsNullOrEmpty(playback.CurrentSongId) && realizedSongItems.TryGetValue(playback.CurrentSongId, out var current) ? current : null;
        if (previous is { IsLoaded: true }) UpdateSongRow(previous);
        if (activeSongItem is { IsLoaded: true } next && !ReferenceEquals(next, previous)) UpdateSongRow(next);
    }
    private void UpdateSongRow(ListViewItem item)
    {
        if (item.Content is not SongRow song || item.ContentTemplateRoot is not FrameworkElement root) return;
        if (realizedSongIds.TryGetValue(item, out var oldId) && oldId != song.Id && realizedSongItems.TryGetValue(oldId, out var oldItem) && ReferenceEquals(oldItem, item)) realizedSongItems.Remove(oldId);
        realizedSongIds[item] = song.Id;
        if (realizedSongKeys.TryGetValue(item, out var oldKey) && oldKey != song.SelectionKey && realizedSongKeyItems.TryGetValue(oldKey, out var oldKeyed) && ReferenceEquals(oldKeyed, item)) realizedSongKeyItems.Remove(oldKey);
        realizedSongKeys[item] = song.SelectionKey;
        if (!string.IsNullOrEmpty(song.SelectionKey)) realizedSongKeyItems[song.SelectionKey] = item;
        if (!string.IsNullOrEmpty(song.Id)) realizedSongItems[song.Id] = item;
        bool current = !string.IsNullOrEmpty(song.Id) && playback.CurrentSongId == song.Id;
        bool playing = current && playback.IsPlaying;
        UpdateSongRowHighlight(item);
        if (root.FindName("SongTitle") is TextBlock title) title.Foreground = current ? rowAccentBrush ?? DesktopVisual.TransparentBrush : rowTextBrush ?? DesktopVisual.TransparentBrush;
        if (root.FindName("SongCoverScrim") is FrameworkElement scrim) scrim.Visibility = current ? Visibility.Visible : Visibility.Collapsed;
        if (root.FindName("SongBars") is MusicEqualizerBars bars) bars.IsPlaying = playing;
        if (current) activeSongItem = item;
        AutomationProperties.SetItemStatus(item, current ? playing ? "正在播放" : "已暂停" : "");
        if (root.FindName("SongFavoriteButton") is FavoriteButton fav) UpdateFavorite(item, song, fav);
    }
    private void UpdateSongRowHighlight(ListViewItem item)
    {
        if (item.ContentTemplateRoot is not Grid row) return;
        bool highlighted = ReferenceEquals(hoveredSongItem, item) || ReferenceEquals(menuSongItem, item);
        row.Background = highlighted ? rowHoverBrush ?? DesktopVisual.TransparentBrush : DesktopVisual.TransparentBrush;
    }
    private void SongFavoritesChanged()
    {
        if (menuFavoriteSong is { } menuSong && menuFavoriteItem is { } menuItem) menuItem.Text = library.IsSongFavorited(menuSong) ? "取消收藏" : "收藏";
        foreach (var pair in realizedSongKeyItems.ToArray())
            if (pair.Value.Content is SongRow song && pair.Value.ContentTemplateRoot is FrameworkElement root && root.FindName("SongFavoriteButton") is FavoriteButton fav)
                UpdateFavorite(pair.Value, song, fav);
    }
    private void UpdateFavorite(ListViewItem item, SongRow song, FavoriteButton fav)
    { bool favorited = library.IsSongFavorited(song); if (item.IsLoaded && ReferenceEquals(item.Content, song) && fav.IsFavorited != favorited) { fav.IsFavorited = favorited; AutomationProperties.SetName(fav, favorited ? "取消收藏" : "收藏"); } }
    private void Favorite_Click(object sender, RoutedEventArgs args)
    { if (sender is FrameworkElement { Tag: SongRow song } host) Run(async () => { await library.ToggleSongFavoriteAsync(song); if (FindRow(host) is { } item && ReferenceEquals(item.Content, song)) UpdateFavorite(item, song, (FavoriteButton)host); }); }
    internal Task InvokeAppendSongAsync(SongRow song)
    {
        FrameworkElement? source = null;
        if (!string.IsNullOrEmpty(song.SelectionKey) && realizedSongKeyItems.TryGetValue(song.SelectionKey, out var item) && item.IsLoaded)
            source = (item.ContentTemplateRoot as FrameworkElement)?.FindName("SongNextButton") as FrameworkElement ?? item;
        else if (SongsList.ContainerFromItem(song) is ListViewItem container && container.IsLoaded)
            source = (container.ContentTemplateRoot as FrameworkElement)?.FindName("SongNextButton") as FrameworkElement ?? container;
        if (source is not null) animateQueueAdd?.Invoke(source);
        return Search.AppendSongAsync(song);
    }
    internal Task InvokeAppendLoadedSongsAsync()
    {
        if (Search.SearchSongsSource.Count == 0) return Task.CompletedTask;
        FrameworkElement? source = Search.IsSearchSongs ? AppendSongsButton : FindOverviewAppendButton();
        if (source is not null) animateQueueAdd?.Invoke(source);
        return Search.AppendLoadedSongsAsync();
    }
    private FrameworkElement? FindOverviewAppendButton()
    {
        for (int index = 0; index < OverviewItems.Items.Count; index++)
        {
            var container = OverviewItems.ContainerFromIndex(index);
            var sectionView = container as MusicCatalogSectionView;
            if (container is ContentPresenter presenter && VisualTreeHelper.GetChildrenCount(presenter) > 0)
                sectionView = VisualTreeHelper.GetChild(presenter, 0) as MusicCatalogSectionView;
            if (sectionView?.BoundSection?.Id == "search-songs")
                return sectionView.AppendButton;
        }
        return null;
    }
    private void AppendSongs_Click(object sender, RoutedEventArgs args)
    {
        if (Search.SearchSongsSource.Count == 0) return;
        animateQueueAdd?.Invoke(sender as FrameworkElement ?? AppendSongsButton);
        Run(Search.AppendLoadedSongsAsync);
    }
    private void NextInQueue_Click(object sender, RoutedEventArgs args)
    {
        if (sender is FrameworkElement { Tag: SongRow song } host)
        {
            animateQueueAdd?.Invoke(host);
            Run(() => Search.AppendSongAsync(song));
        }
    }
    private void SongMore_Click(object sender, RoutedEventArgs args)
    { if (sender is FrameworkElement { Tag: SongRow song } host) OpenSongMenu(host, song); }
    private void OpenSongMenu(FrameworkElement host, SongRow song, Point? position = null)
    {
        menu?.Hide(); menu = new();
        if (FindRow(host) is { } target) { var previous = menuSongItem; menuSongItem = target; if (previous is { IsLoaded: true }) UpdateSongRowHighlight(previous); UpdateSongRowHighlight(target); }
        MenuFlyout activeMenu = menu;
        activeMenu.Closed += (_, _) => { if (!ReferenceEquals(menu, activeMenu)) return; menu = null; menuFavoriteItem = null; menuFavoriteSong = null; var previous = menuSongItem; menuSongItem = null; if (previous is { IsLoaded: true }) UpdateSongRowHighlight(previous); };
        menuFavoriteSong = song;
        menuFavoriteItem = MusicContentMenus.PopulateSongMenu(menu, library, song, () => Search.PlaySongAsync(song),
            () => { animateQueueAdd?.Invoke(host); return Search.AppendSongAsync(song); },
            () => IsLoaded && ReferenceEquals(host.DataContext, song), similar: () => library.PlaySimilarSongsAsync(song), album: () => library.OpenSongAlbumAsync(song));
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
    private void ApplyPlaylistCardMetrics(double width)
    {
        if (PlaylistsList.ItemsPanelRoot is not ItemsWrapGrid panel || width <= 0) return;
        double scale = XamlRoot?.RasterizationScale ?? 1d;
        var layout = MeasuredGridView.MeasureCentered(width, 1490d, 40d, 168d, 16d, scale);
        double itemHeight = layout.CardWidth + 48d + 20d;
        var padding = new Thickness(layout.LeftPadding, 0, layout.RightPadding, 24);
        if (PlaylistsList.Padding != padding) PlaylistsList.Padding = padding;
        if (panel.MaximumRowsOrColumns != layout.Columns) panel.MaximumRowsOrColumns = layout.Columns;
        if (panel.ItemWidth != layout.Pitch) panel.ItemWidth = layout.Pitch;
        if (panel.ItemHeight != itemHeight) panel.ItemHeight = itemHeight;
    }
    private async void End_Visible(FrameworkElement sender, EffectiveViewportChangedEventArgs args)
    {
        Rect visible = args.EffectiveViewport;
        visible.Intersect(new Rect(0, 0, sender.ActualWidth, sender.ActualHeight));
        if (loadingMore || !IsLoaded || !Search.CanSearchMore || visible.IsEmpty || visible.Width <= 0 || visible.Height <= 0) return;
        int resultCount = Search.IsSearchSongs ? Search.SearchSongsSource.Count
            : Search.IsSearchPlaylists ? (Search.PlaylistSections.FirstOrDefault()?.Items.Count ?? 0) : 0;
        if (resultCount == 0) return;
        loadingMore = true;
        try { await Search.LoadMoreAsync(); }
        catch (Exception error) { Search.ReportUiError(error); }
        finally { loadingMore = false; }
    }
}
