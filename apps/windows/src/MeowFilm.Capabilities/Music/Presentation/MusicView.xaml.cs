using System.ComponentModel;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Windows.ApplicationModel.DataTransfer;
using Windows.Foundation;
using Windows.System;

namespace MeowFilm.Capabilities;

/// <summary>Music browsing and library surface. Search has a separate native view.</summary>
public partial class MusicView : UserControl, IDesktopHeaderSource
{
    public MusicLibraryController Library { get; }
    public MusicHomeController Home { get; }
    public MusicExploreController Explore { get; }
    public MusicPlaylistDetailController Detail { get; }
    public MusicDiscoveryController Discovery { get; }
    public MusicSearchController Search { get; }
    public MusicPlaybackCoordinator Playback { get; }
    public MusicQueueProjection Queue { get; }
    public MusicPreferencesService Preferences { get; }
    private readonly MusicCatalogOptionalReadService optionalReads;
    public string DetailIdentity => detailPage ? Detail.Target?.Params.Id ?? "" : Library.CurrentCollection?.Id ?? "";
    private readonly MusicCatalogSectionDisplayCollection detailDisplay = new();
    private readonly Action onPageLoaded;
    private readonly Action<FrameworkElement>? animateQueueAdd;
    private void OptionalReadError(Exception error) => (route == "catalog-home" ? (MusicContentController)Home : Explore).ReportUiError(error);
    private readonly DesktopHeaderAction refreshAction;
    private bool refreshing;
    private bool descriptionOpen;
    private string descriptionIdentity = "";
    private bool playlistDialogOpen, playlistDialogSubmitting, loadingMore, detailPage;
    private string route = "catalog-home";
    private MenuFlyout? menu;
    private MenuFlyoutItem? menuFavoriteItem;
    private SongRow? menuFavoriteSong;
    private ListViewItem? menuSongItem;
    private SongRow? draggingSong;
    private ListViewItem? insertionRow;
    private bool insertAfter;
    internal bool IsPlaylistDialogOpen => playlistDialogOpen;
    internal MusicCatalogView CatalogViewControl => CatalogView;
    internal DesktopNavigationGroupAction CreatePlaylistAction { get; }
    public event EventHandler? HeaderChanged;
    public DesktopHeaderContribution Header => new("", "", SearchVisible: true, SearchEnabled: true,
        Actions: route.StartsWith("catalog-", StringComparison.Ordinal) ? [refreshAction] : []) { SearchTargetId = "music" };

    internal MusicView(MusicLibraryController library, MusicHomeController home, MusicExploreController explore,
        MusicPlaylistDetailController detail, MusicDiscoveryController discovery, MusicNativeCatalogOwner catalog,
        MusicCatalogOptionalReadService optionalReads, MusicSearchController search, MusicPlaybackCoordinator playback,
        MusicQueueProjection queue, MusicPreferencesService preferences, DesktopNavigationGroupAction createPlaylistAction, Action onPageLoaded,
        Action<FrameworkElement>? animateQueueAdd = null)
    {
        (Library, Home, Explore, Detail, Discovery, Search, Playback, Queue, Preferences, this.optionalReads, CreatePlaylistAction, this.onPageLoaded, this.animateQueueAdd) =
            (library, home, explore, detail, discovery, search, playback, queue, preferences, optionalReads, createPlaylistAction, onPageLoaded, animateQueueAdd);
        refreshAction = new("music.refresh", "刷新", _ => RefreshAsync(), automationName: "刷新首页", glyph: "\uE72C");
        InitializeComponent();
        detailDisplay.SetContext(new(library, detail.OpenCardAsync, detail.PlayCardAsync, detail.AppendCardAsync,
            detail.ReportUiError, detail.SelectSectionTab, PlaybackState: detail.CatalogPlayback, AnimateQueueAdd: animateQueueAdd));
        detailDisplay.Observe(detail.CatalogSections); DetailCards.ItemsSource = detailDisplay.Items;
        CatalogView.Bind(home, explore, library, catalog, optionalReads, animateQueueAdd: animateQueueAdd); DiscoveryView.Bind(discovery, playback, animateQueueAdd);
        ArtworkItemsScope.SetItemKeySelector(SongsList, item => ((SongRow)item).SelectionKey);
        ArtworkItemsScope.SetItemResourcesSelector(SongsList, item => { var song = (SongRow)item; return [new ArtworkItemResource("cover", song.Cover, song.Id)]; });
        SongsList.ContainerContentChanging += (_, args) =>
        {
            if (args.InRecycleQueue && args.ItemContainer is ListViewItem recycled) PruneSongRow(recycled);
            else if (!args.InRecycleQueue && args.Phase == 0 && args.ItemContainer is ListViewItem item && args.Item is SongRow song) UpdateSongRow(item, song);
        };
        Loaded += (_, _) => { Detail.SelectionChanged -= SelectionChanged; Detail.SelectionChanged += SelectionChanged; Library.SongFavoritesChanged -= SongFavoritesChanged; Library.SongFavoritesChanged += SongFavoritesChanged; Observe(true); rowThemeObserver?.Dispose(); rowThemeObserver = DesktopTheme.Observe(this, RefreshRowPalette); RefreshRowPalette(); Playback.PropertyChanged -= PlaybackChanged; Playback.PropertyChanged += PlaybackChanged; UpdateResourceVisibility(); Refresh(); this.onPageLoaded(); };
        Unloaded += (_, _) => { if (!IsLoaded) { Detail.SelectionChanged -= SelectionChanged; Library.SongFavoritesChanged -= SongFavoritesChanged; Playback.PropertyChanged -= PlaybackChanged; Observe(false); rowThemeObserver?.Dispose(); rowThemeObserver = null; optionalReads.IsActive = false; menu?.Hide(); realizedSongIds.Clear(); realizedSongItems.Clear(); realizedSongKeyItems.Clear(); realizedSongKeys.Clear(); hoveredSongItem = activeSongItem = menuSongItem = null; } };
        Refresh();
    }
    private void Observe(bool attach)
    {
        optionalReads.Error -= OptionalReadError; if (attach) optionalReads.Error += OptionalReadError;
        foreach (var controller in new MusicContentController[] { Library, Home, Explore, Detail, Discovery })
        { controller.PropertyChanged -= Changed; if (attach) controller.PropertyChanged += Changed; }
    }
    private void Changed(object? sender, PropertyChangedEventArgs args)
    {
        if (sender is MusicContentController controller && args.PropertyName == nameof(MusicContentController.Status)) NoticeOutlet.Post(this, controller.Status, controller);
        if (ReferenceEquals(sender, Detail) && args.PropertyName is (nameof(MusicPlaylistDetailController.IsBatchMode) or nameof(MusicPlaylistDetailController.HasBatchSelection) or nameof(MusicPlaylistDetailController.IsAllSelected))) return;
        UpdateResourceVisibility(); Refresh(); HeaderChanged?.Invoke(this, EventArgs.Empty);
    }
    private void PlaybackChanged(object? sender, PropertyChangedEventArgs args)
    {
        if (string.IsNullOrEmpty(args.PropertyName) ||
            args.PropertyName is nameof(MusicPlaybackCoordinator.CurrentSongId) or nameof(MusicPlaybackCoordinator.PlaybackPresentationKey) or
                nameof(MusicPlaybackCoordinator.IsPlaying) or nameof(MusicPlaybackCoordinator.IsPlaybackBusy) or
                nameof(MusicPlaybackCoordinator.DesiredPlaying) or nameof(MusicPlaybackCoordinator.CurrentQueueSource))
        {
            var previous = activeSongItem;
            activeSongItem = !string.IsNullOrEmpty(Playback.CurrentSongId) && realizedSongItems.TryGetValue(Playback.CurrentSongId, out var current) ? current : null;
            if (previous is { IsLoaded: true }) UpdateSongRow(previous);
            if (activeSongItem is { IsLoaded: true } next && !ReferenceEquals(next, previous)) UpdateSongRow(next);
            RefreshPlayAllButton();
        }
    }
    private ListViewItem? hoveredSongItem, activeSongItem;
    private readonly Dictionary<string, ListViewItem> realizedSongItems = new(StringComparer.Ordinal);
    private readonly Dictionary<ListViewItem, string> realizedSongIds = new();
    private readonly Dictionary<ListViewItem, string> realizedSongKeys = new();
    private readonly Dictionary<string, ListViewItem> realizedSongKeyItems = new(StringComparer.Ordinal);
    private Brush? rowHoverBrush, rowTextBrush, rowAccentBrush;
    private IDisposable? rowThemeObserver;
    private void RefreshAllRealizedSongRows()
    {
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
        if (realizedSongKeys.Remove(item, out var selectionKey) && realizedSongKeyItems.TryGetValue(selectionKey, out var keyed) && ReferenceEquals(keyed, item)) realizedSongKeyItems.Remove(selectionKey);
        if (ReferenceEquals(hoveredSongItem, item)) hoveredSongItem = null;
        if (ReferenceEquals(activeSongItem, item)) activeSongItem = null;
        if (ReferenceEquals(menuSongItem, item)) menuSongItem = null;
    }
    private void RefreshRowPalette()
    {
        rowHoverBrush = (Brush)DesktopVisual.Resource(this, "MeowFilm.Brush.ItemHover");
        rowTextBrush = (Brush)DesktopVisual.Resource(this, "MeowFilm.Brush.Text");
        rowAccentBrush = (Brush)DesktopVisual.Resource(this, "MeowFilm.Brush.Accent");
        RefreshAllRealizedSongRows();
    }
    private void UpdateSongRow(ListViewItem item, SongRow? itemSong = null)
    {
        if ((itemSong ?? item.Content as SongRow) is not { } song || item.ContentTemplateRoot is not FrameworkElement root) return;
        if (realizedSongIds.TryGetValue(item, out var oldId) && oldId != song.Id && realizedSongItems.TryGetValue(oldId, out var oldItem) && ReferenceEquals(oldItem, item)) realizedSongItems.Remove(oldId);
        realizedSongIds[item] = song.Id;
        if (realizedSongKeys.TryGetValue(item, out var oldKey) && oldKey != song.SelectionKey && realizedSongKeyItems.TryGetValue(oldKey, out var oldKeyed) && ReferenceEquals(oldKeyed, item)) realizedSongKeyItems.Remove(oldKey);
        realizedSongKeys[item] = song.SelectionKey;
        if (!string.IsNullOrEmpty(song.SelectionKey)) realizedSongKeyItems[song.SelectionKey] = item;
        if (!string.IsNullOrEmpty(song.Id)) realizedSongItems[song.Id] = item;
        bool batch = detailPage && Detail.IsBatchMode;

        if (root.FindName("RowSelectCheck") is CheckBox check)
        {
            check.Visibility = batch ? Visibility.Visible : Visibility.Collapsed;
            check.IsChecked = batch && Detail.IsSongSelected(song);
            check.IsHitTestVisible = batch; check.IsTabStop = batch;
        }
        bool current = !string.IsNullOrEmpty(song.Id) && song.Id == Playback.CurrentSongId;
        bool playing = current && Playback.IsPlaying;
        UpdateSongRowHighlight(item);
        if (root.FindName("SongTitle") is TextBlock title)
            title.Foreground = current ? rowAccentBrush ?? DesktopVisual.TransparentBrush : rowTextBrush ?? DesktopVisual.TransparentBrush;
        if (root.FindName("SongBars") is MusicEqualizerBars bars)
        {
            if (root.FindName("SongCoverScrim") is FrameworkElement scrim) scrim.Visibility = current ? Visibility.Visible : Visibility.Collapsed;
            bars.IsPlaying = playing;
        }
        if (current) activeSongItem = item;
        AutomationProperties.SetItemStatus(item, current ? playing ? "正在播放" : "已暂停" : "");
        if (root.FindName("SongFavoriteButton") is FavoriteButton fav) UpdateFavorite(item, song, fav);
    }
    private void UpdateSongRowHighlight(ListViewItem item)
    {
        if (item.Content is not SongRow song || item.ContentTemplateRoot is not Grid row) return;
        bool highlighted = ReferenceEquals(hoveredSongItem, item) || ReferenceEquals(menuSongItem, item) || detailPage && Detail.IsBatchMode && Detail.IsSongSelected(song);
        row.Background = highlighted ? rowHoverBrush ?? DesktopVisual.TransparentBrush : DesktopVisual.TransparentBrush;
    }
    private void RefreshSongHeader()
    {
        if (SongHeaders.ContentTemplateRoot is not Grid header) return;
        bool batch = detailPage && Detail.IsBatchMode;
        if (header.FindName("HeaderSelectAllCheck") is CheckBox check)
        {
            check.Visibility = batch ? Visibility.Visible : Visibility.Collapsed;
            check.IsChecked = batch && Detail.IsAllSelected;
            check.IsHitTestVisible = batch; check.IsTabStop = batch;
        }
    }
    private void SongHeaders_Loaded(object sender, RoutedEventArgs args) => RefreshSongHeader();
    private void DescriptionPreview_SizeChanged(object sender, SizeChangedEventArgs args) => UpdateDescriptionDetailsVisibility();
    private void DescriptionPreview_IsTextTrimmedChanged(TextBlock sender, IsTextTrimmedChangedEventArgs args) => UpdateDescriptionDetailsVisibility();
    private void UpdateDescriptionDetailsVisibility()
    {
        var visibility = !descriptionOpen && DescriptionPreviewHost.Visibility == Visibility.Visible && DescriptionPreview.IsTextTrimmed ? Visibility.Visible : Visibility.Collapsed;
        if (DescriptionDetailsButton.Visibility != visibility) DescriptionDetailsButton.Visibility = visibility;
    }
    private void DescriptionDetails_Click(object sender, RoutedEventArgs args)
    {
        if (!DescriptionPreview.IsTextTrimmed) return;
        descriptionOpen = true;
        DescriptionPanel.Visibility = Visibility.Visible;
        DetailActions.Visibility = Visibility.Collapsed;
        DescriptionDetailsButton.Visibility = Visibility.Collapsed;
    }
    private void DescriptionClose_Click(object sender, RoutedEventArgs args)
    {
        descriptionOpen = false;
        DescriptionPanel.Visibility = Visibility.Collapsed;
        DetailActions.Visibility = Visibility.Visible;
        UpdateDescriptionDetailsVisibility();
    }
    private void SelectionChanged(string? selectionKey)
    {
        RefreshSongHeader();
        if (selectionKey is null) RefreshAllRealizedSongRows();
        else if (realizedSongKeyItems.TryGetValue(selectionKey, out var item) && item.IsLoaded) UpdateSongRow(item);
        BatchToolbar.Visibility = detailPage && Detail.IsSongDetail && Detail.IsBatchMode ? Visibility.Visible : Visibility.Collapsed;
        AppendSelectedButton.IsEnabled = Detail.HasBatchSelection;
        AddSelectedButton.IsEnabled = Detail.HasBatchSelection && Library.Playlists.Count > 0;
        BatchButton.IsChecked = Detail.IsBatchMode;
    }
    private void SongFavoritesChanged()
    {
        if (menuFavoriteSong is { } menuSong && menuFavoriteItem is { } menuItem) menuItem.Text = Library.IsSongFavorited(menuSong) ? "取消收藏" : "收藏";
        foreach (var pair in realizedSongKeyItems.ToArray())
            if (pair.Value.Content is SongRow song && pair.Value.ContentTemplateRoot is FrameworkElement root && root.FindName("SongFavoriteButton") is FavoriteButton fav)
                UpdateFavorite(pair.Value, song, fav);
    }
    private void UpdateFavorite(ListViewItem item, SongRow song, FavoriteButton fav)
    { bool favorited = Library.IsSongFavorited(song); if (item.IsLoaded && ReferenceEquals(item.Content, song) && fav.IsFavorited != favorited) { fav.IsFavorited = favorited; AutomationProperties.SetName(fav, favorited ? "取消收藏" : "收藏"); } }
    private void Favorite_Click(object sender, RoutedEventArgs e) { if (sender is FrameworkElement { Tag: SongRow song } host) RunUiAction(async () => { await Library.ToggleSongFavoriteAsync(song); if (FindRow(host) is { } item && ReferenceEquals(item.Content, song)) UpdateFavorite(item, song, (FavoriteButton)host); }); }
    private void NextInQueue_Click(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: SongRow song } host)
        {
            animateQueueAdd?.Invoke(host);
            RunUiAction(() => Library.AppendSongNextAsync(song));
        }
    }
    private void SongMore_Click(object sender, RoutedEventArgs e) { if (sender is FrameworkElement { Tag: SongRow song } host) OpenSongMenu(host, song); }
    private void Song_DoubleTapped(object sender, DoubleTappedRoutedEventArgs args)
    {
        if (detailPage && Detail.IsBatchMode) return;
        if (IsInsideButton(args.OriginalSource)) return;
        if (sender is not FrameworkElement { DataContext: SongRow song }) return;
        SetSelectedSong(song); args.Handled = true;
        if (!string.IsNullOrEmpty(song.Id) && song.Id == Playback.CurrentSongId) RunUiAction(Playback.TogglePlaybackAsync);
        else RunUiAction(() => PlayAsync(song));
    }
    private void SongRow_PointerEntered(object sender, PointerRoutedEventArgs args)
    { if (sender is FrameworkElement row && FindRow(row) is { } item) { var previous = hoveredSongItem; hoveredSongItem = item; if (previous is { IsLoaded: true }) UpdateSongRowHighlight(previous); UpdateSongRowHighlight(item); } }
    private void SongRow_PointerExited(object sender, PointerRoutedEventArgs args)
    { if (sender is FrameworkElement row && FindRow(row) is { } item && ReferenceEquals(hoveredSongItem, item)) { hoveredSongItem = null; UpdateSongRowHighlight(item); } }
    private void SongRow_Loaded(object sender, RoutedEventArgs args)
    { if (sender is FrameworkElement row && FindRow(row) is { } item) UpdateSongRow(item); }
    private void SongRow_GotFocus(object sender, RoutedEventArgs args)
    { if (sender is FrameworkElement { DataContext: SongRow song }) SetSelectedSong(song); }
    internal void ShowRoute(string value)
    {
        if (route != value)
        {
            if (Detail.IsBatchMode) Detail.ToggleBatchMode();
            else Detail.ClearSelection();
        }
        route = value; detailPage = value.StartsWith("catalog-", StringComparison.Ordinal) &&
            value is not ("catalog-home" or "catalog-channels" or "catalog-discovery") && !value.StartsWith("catalog-channel/", StringComparison.Ordinal);
        UpdateResourceVisibility();
        Refresh();
    }
    private void UpdateResourceVisibility() => optionalReads.IsActive = IsLoaded && DesktopVisual.IsVisible(this) && (Home.IsActive || Explore.IsActive) && (route == "catalog-home" || route == "catalog-channels" || route.StartsWith("catalog-channel/", StringComparison.Ordinal));
    private void Refresh()
    {
        refreshing = true;
        try
        {
        bool catalog = route == "catalog-home" || route == "catalog-channels" || route.StartsWith("catalog-channel/", StringComparison.Ordinal);
        CatalogView.Visibility = catalog ? Visibility.Visible : Visibility.Collapsed; CatalogView.ShowHome(route == "catalog-home");
        DiscoveryView.Visibility = route == "catalog-discovery" ? Visibility.Visible : Visibility.Collapsed;
        ArchiveList.Visibility = route == "archives" ? Visibility.Visible : Visibility.Collapsed;
        DetailCardsScroll.Visibility = detailPage && !Detail.IsSongDetail ? Visibility.Visible : Visibility.Collapsed;
        SongsPage.Visibility = !(detailPage && !Detail.IsSongDetail) && !catalog && route is not ("catalog-discovery" or "archives") ? Visibility.Visible : Visibility.Collapsed;
        SongHeaders.Visibility = SongsPage.Visibility;
        var source = detailPage ? Detail.CatalogSongsSource : Library.LibrarySongsSource;
        if (!ReferenceEquals(SongsList.ItemsSource, source)) SongsList.ItemsSource = source;
        DetailHeader.Visibility = detailPage || !catalog && route != "catalog-discovery" && Library.IsCollectionPage ? Visibility.Visible : Visibility.Collapsed;
        bool shouldScrollHeader = SongsPage.Visibility == Visibility.Visible && DetailHeader.Visibility == Visibility.Visible;
        bool headerIsInList = ReferenceEquals(SongsList.Header, SongsHeaderContent);
        if (shouldScrollHeader != headerIsInList)
        {
            if (shouldScrollHeader) { FixedSongHeaderHost.Content = null; SongsList.Header = SongsHeaderContent; }
            else { SongsList.Header = null; FixedSongHeaderHost.Content = SongsHeaderContent; }
            DetailHeader.Margin = shouldScrollHeader ? new Thickness(36, 16, 0, 24) : new Thickness(40, 16, 40, 24);
            DetailSectionHeader.Margin = shouldScrollHeader ? new Thickness(36, 0, 0, 10) : new Thickness(40, 0, 40, 10);
            SongHeaders.Margin = shouldScrollHeader ? new Thickness(0) : new Thickness(4, 0, 40, 0);
        }
        DetailTitle.Text = detailPage ? Detail.CatalogHeading : Library.Heading;
        DetailSubtitle.Text = detailPage ? Detail.DetailSubtitle : Library.CountText;
        string nextDescriptionIdentity = detailPage && Detail.Target is { } descriptionTarget
            ? $"{descriptionTarget.Operation}/{descriptionTarget.Platform}/{descriptionTarget.Params.CanonicalKey()}"
            : Library.CurrentCollection?.Id ?? "";
        if (descriptionIdentity != nextDescriptionIdentity || !detailPage || Detail.Target?.Operation != "playlist") descriptionOpen = false;
        descriptionIdentity = nextDescriptionIdentity;
        string description = detailPage && Detail.Target?.Operation == "playlist" ? Detail.PlaylistDescription : "";
        string normalizedDescription = string.Join(" ", description.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        if (normalizedDescription.Length == 0) descriptionOpen = false;
        DescriptionPreview.Text = normalizedDescription;
        DescriptionFullText.Text = normalizedDescription;
        DescriptionPreviewHost.Visibility = normalizedDescription.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        DescriptionPanel.Visibility = descriptionOpen ? Visibility.Visible : Visibility.Collapsed;
        DetailActions.Visibility = descriptionOpen ? Visibility.Collapsed : Visibility.Visible;
        UpdateDescriptionDetailsVisibility();
        DetailArtworkImage.Address = detailPage ? Detail.CatalogDetailArtwork : Library.CollectionArtwork;
        DetailArtworkImage.DisplayIdentity = DetailIdentity;
        double radius = detailPage && Detail.Target?.Operation == "artist" ? 76 : 18; DetailArtwork.CornerRadius = new CornerRadius(radius); CardClip.SetRadius(DetailArtwork, radius);
        HistoryPicker.Visibility = route == "history" ? Visibility.Visible : Visibility.Collapsed;
        SaveNetworkButton.Visibility = detailPage && Detail.CanSaveNetworkPlaylist ? Visibility.Visible : Visibility.Collapsed;
        ImportButton.Visibility = !catalog && !detailPage && Library.IsCollectionPage ? Visibility.Visible : Visibility.Collapsed;
        var playlistActionsVisible = !catalog && !detailPage && Library.IsCollectionPage && Library.CanDeleteCollection;
        RenamePlaylistIconButton.Visibility = playlistActionsVisible ? Visibility.Visible : Visibility.Collapsed;
        DeletePlaylistIconButton.Visibility = playlistActionsVisible ? Visibility.Visible : Visibility.Collapsed;
        DailyBranchButton.Visibility = detailPage && Detail.Target?.Operation == "daily" ? Visibility.Visible : Visibility.Collapsed;
        DailyStyleButton.Visibility = detailPage && Detail.IsDailyStyle ? Visibility.Visible : Visibility.Collapsed;
        BatchButton.Visibility = detailPage && Detail.IsSongDetail ? Visibility.Visible : Visibility.Collapsed;
        BatchButton.IsChecked = Detail.IsBatchMode;
        BatchToolbar.Visibility = detailPage && Detail.IsSongDetail && Detail.IsBatchMode ? Visibility.Visible : Visibility.Collapsed;
        AppendSelectedButton.IsEnabled = Detail.SelectedSongs.Count > 0;
        AddSelectedButton.IsEnabled = Detail.SelectedSongs.Count > 0 && Library.Playlists.Count > 0;
        Pager.Visibility = !detailPage && Library.ShowSongPager && SongsPage.Visibility == Visibility.Visible ? Visibility.Visible : Visibility.Collapsed;
        SongsList.CanDragItems = !detailPage && Library.CanReorderPlaylist;
        ChartFilters.Visibility = detailPage && Detail.IsSalesChart ? Visibility.Visible : Visibility.Collapsed;
        ChartKindPicker.SelectedValue = Detail.ChartKind; ChartPeriodPicker.SelectedValue = Detail.ChartPeriod;
        HistoryPicker.SelectedItem = Library.HistoryDate;
        if (ChartYearPicker.FocusState == FocusState.Unfocused && ChartYearPicker.Text != Detail.ChartYear.ToString()) ChartYearPicker.Text = Detail.ChartYear.ToString();
        ChartPeriodPicker.Visibility = Detail.ChartKind == "song-sales" ? Visibility.Collapsed : Visibility.Visible;
        ChartYearPicker.Visibility = Detail.ChartPeriod == "yearly" && Detail.ChartKind != "song-sales" ? Visibility.Visible : Visibility.Collapsed;
        DetailLoadingRing.Visibility = Detail.IsLoading ? Visibility.Visible : Visibility.Collapsed;
        DetailLoadingRing.IsActive = Detail.IsLoading;
        DetailSectionHeader.Visibility = detailPage && Detail.IsSongDetail ? Visibility.Visible : Visibility.Collapsed;
        DetailSectionTitleText.Text = "歌曲";
        DetailCountTextBlock.Text = Detail.CatalogTotal.ToString();
        if (route == "history") DetailHeader.Visibility = Visibility.Collapsed;
        SaveNetworkButton.Content = Detail.Target is { } networkTarget && Library.NetworkPlaylists.Any(item => item.Platform == networkTarget.Platform && item.RemoteId == networkTarget.Params.Id) ? "取消收藏" : "收藏歌单";
        DailyBranchButton.Content = Detail.IsDailyStyle ? "每日推荐" : "风格推荐";
        DailyStyleButton.Content = Detail.IsDailyStyle ? "选择风格" : "";
        DailyMoreButton.Visibility = DailyBranchButton.Visibility;
        RefreshPlayAllButton();
        RefreshSongHeader();
        }
        finally { refreshing = false; }
    }
    private Task RefreshAsync() => route == "catalog-home" ? Home.RefreshAsync() : route == "catalog-discovery" ? Discovery.RefreshDiscoveryAsync()
        : detailPage ? Detail.RefreshAsync() : route == "catalog-channels" || route.StartsWith("catalog-channel/", StringComparison.Ordinal) ? Explore.RefreshAsync() : Library.RefreshAsync();
    private void RenamePlaylistIcon_Click(object sender, RoutedEventArgs args) => RunUiAction(() => RenamePlaylistNameAsync(CancellationToken.None));
    private void DeletePlaylistIcon_Click(object sender, RoutedEventArgs args) => RunUiAction(() => DeletePlaylistAsync(CancellationToken.None));
    private async Task DeletePlaylistAsync(CancellationToken token)
    {
        var request = new DesktopDialogRequest { Title = "删除歌单", Message = "删除此歌单？", PrimaryButtonText = "删除", CloseButtonText = "取消" };
        if (await DesktopModalHost.ShowDialogAsync(this, request, token) == DesktopDialogResult.Primary) await Library.DeletePlaylistAsync();
    }
    private async Task RenamePlaylistNameAsync(CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        var dialogView = new MusicPlaylistNameDialogView(initialName: Library.Heading);
        var request = new DesktopDialogRequest
        {
            Title = "重命名歌单",
            Content = dialogView,
            PrimaryButtonText = "重命名",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary,
            IsPrimaryEnabled = dialogView.PlaylistName.Trim().Length > 0,
            OnOpened = () => dialogView.FocusInput(selectAll: true)
        };
        dialogView.NameChanged += (_, _) => request.IsPrimaryEnabled = dialogView.PlaylistName.Trim().Length > 0;
        if (await DesktopModalHost.ShowDialogAsync(this, request, token) != DesktopDialogResult.Primary) return;
        token.ThrowIfCancellationRequested();
        await Library.RenamePlaylistAsync(dialogView.PlaylistName);
    }

    internal async void OpenCreatePlaylistDialog()
    {
        if (playlistDialogOpen || !Library.CanEdit) return;
        var dialogView = new MusicPlaylistNameDialogView(placeholderText: "歌单名称", showCharacterCount: true);
        DesktopDialogRequest request = null!;
        request = new DesktopDialogRequest
        {
            Title = "创建歌单",
            Content = dialogView,
            PrimaryButtonText = "创建",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary,
            IsPrimaryEnabled = false,
            OnOpened = () => dialogView.FocusInput(selectAll: false),
            OnPrimaryAsync = async () =>
            {
                playlistDialogSubmitting = true;
                dialogView.IsInputEnabled = request.IsPrimaryEnabled = false;
                try { return Library.CanEdit && await Library.TryCreatePlaylistAsync(dialogView.PlaylistName); }
                finally
                {
                    playlistDialogSubmitting = false;
                    dialogView.IsInputEnabled = true;
                    request.IsPrimaryEnabled = dialogView.PlaylistName.Trim().Length > 0 && Library.CanEdit;
                }
            }
        };
        playlistDialogOpen = true;
        CreatePlaylistAction.Refresh();
        dialogView.NameChanged += (_, _) =>
            request.IsPrimaryEnabled = dialogView.PlaylistName.Trim().Length > 0 && Library.CanEdit && !playlistDialogSubmitting;
        try { await DesktopModalHost.ShowDialogAsync(this, request); }
        catch (OperationCanceledException) { }
        catch (Exception error) { Library.ReportUiError(error); }
        finally { playlistDialogOpen = false; playlistDialogSubmitting = false; CreatePlaylistAction.Refresh(); }
    }

    private async void RunUiAction(Func<Task> action)
    { try { await action(); } catch (Exception error) { Library.ReportUiError(error); } }
    internal double CaptureScroll() => ReferenceEquals(SongsList.Header, SongsHeaderContent) ? SongsList.ScrollHost?.VerticalOffset ?? 0
        : detailPage && !Detail.IsSongDetail ? DetailCardsScroll.VerticalOffset
        : route.StartsWith("catalog-", StringComparison.Ordinal) ? CatalogView.ActiveScroll.VerticalOffset : 0;
    internal void RestoreScroll(double offset)
    {
        if (ReferenceEquals(SongsList.Header, SongsHeaderContent)) SongsList.ScrollHost?.ChangeView(null, offset, null, true);
        else if (detailPage && !Detail.IsSongDetail) DetailCardsScroll.ChangeView(null, offset, null, true);
        else if (route.StartsWith("catalog-", StringComparison.Ordinal)) CatalogView.ActiveScroll.ChangeView(null, offset, null, true);
    }
    private void PlayAll_Click(object sender, RoutedEventArgs args) => RunUiAction(PlayAllAsync);
    private Task PlayAllAsync()
    {
        if (PlayAllMatchesCurrent()) return Playback.TogglePlaybackAsync();
        return detailPage ? Detail.PlayAsync() : Library.PlayCollectionAsync();
    }
    private bool PlayAllMatchesCurrent()
    {
        if (Playback.CurrentQueueSource is not { } source) return false;
        if (detailPage) return Detail.Target is { } target &&
            source.Id == (target.Operation == "daily" ? (target.Params.Branch == "style" ? "daily:style" : "daily") : target.Params.Id) &&
            source.Platform == target.Platform && source.Kind == target.Operation;
        return Library.CurrentCollection is { } collection && source.Id == collection.Id && source.Kind == collection.Kind;
    }
    private void RefreshPlayAllButton()
    {
        bool matches = PlayAllMatchesCurrent();
        bool playing = matches && Playback.DesiredPlaying;
        PlayAllText.Text = !matches ? "播放全部" : playing ? "暂停播放" : "继续播放";
        AutomationProperties.SetName(PlayAllButton, PlayAllText.Text);
        PlayAllGlyph.Kind = playing ? DesktopIconKind.Pause : DesktopIconKind.Play;
    }
    private void Chart_Changed(object sender, SelectionChangedEventArgs args)
    {
        if (refreshing || !detailPage || !Detail.IsSalesChart || ChartKindPicker.SelectedValue is not string kind || ChartPeriodPicker.SelectedValue is not string period) return;
        RunUiAction(() => Detail.ChangeChartAsync(kind, kind == "song-sales" ? "daily" : period, period == "yearly" ? Detail.ChartYear : null));
    }
    private void ChartYear_Changed(object sender, TextChangedEventArgs args) { }
    private void ChartYearPicker_KeyDown(object sender, KeyRoutedEventArgs args)
    { if (args.Key == VirtualKey.Enter) { args.Handled = true; CommitChartYear(); } }
    private void ChartYearPicker_LostFocus(object sender, RoutedEventArgs args) => CommitChartYear();
    private void CommitChartYear()
    { if (!refreshing && detailPage && Detail.IsSalesChart && ChartYearPicker.Text.Length == 4 && ChartYearPicker.Text.All(char.IsAsciiDigit) && int.TryParse(ChartYearPicker.Text, out int year)) RunUiAction(() => Detail.ChangeChartAsync(Detail.ChartKind, Detail.ChartPeriod, year)); }
    private void DailyBranch_Click(object sender, RoutedEventArgs args) => RunUiAction(Detail.ChangeDailyBranchAsync);
    private MusicDailyStyleEditor? dailyStyleEditor;
    private readonly HashSet<string> dailyStyleSelection = new(StringComparer.Ordinal);
    private void DailyStyle_Click(object sender, RoutedEventArgs args) => RunUiAction(async () =>
    {
        dailyStyleEditor = await Detail.OpenDailyStyleEditorAsync(); dailyStyleSelection.Clear();
        DailyStyleCategoryPicker.ItemsSource = dailyStyleEditor.Categories; DailyStyleCategoryPicker.SelectedIndex = 0;
        RefreshDailyStyleTags(); DailyStylePopup.ShowAt(DailyStyleButton);
    });
    private void DailyStyleCategory_Changed(object sender, SelectionChangedEventArgs args) => RefreshDailyStyleTags();
    private void RefreshDailyStyleTags()
    {
        DailyStyleTags.Children.Clear();
        if (DailyStyleCategoryPicker.SelectedItem is not MusicDailyStyleCategory category) return;
        foreach (var tag in category.Tags)
        {
            var button = new ToggleButton { Content = tag.Name, Tag = tag, IsChecked = dailyStyleSelection.Contains(tag.Id), MinWidth = 68, Height = 31, Margin = new Thickness(0, 0, 12, 14), CornerRadius = new CornerRadius(16), FontWeight = Microsoft.UI.Text.FontWeights.Normal };
            button.Click += DailyStyleTag_Click; DailyStyleTags.Children.Add(button);
        }
    }
    private void DailyStyleTag_Click(object sender, RoutedEventArgs args)
    {
        if (sender is ToggleButton { Tag: MusicDailyStyleTag tag } button)
        { if (button.IsChecked == true) dailyStyleSelection.Add(tag.Id); else dailyStyleSelection.Remove(tag.Id); }
    }
    private void DailyStyleCancel_Click(object sender, RoutedEventArgs args) { DailyStylePopup.Hide(); dailyStyleEditor = null; dailyStyleSelection.Clear(); }
    private void DailyStyleConfirm_Click(object sender, RoutedEventArgs args) => RunUiAction(async () =>
    {
        if (dailyStyleEditor is not { } editor || DailyStyleCategoryPicker.SelectedItem is not MusicDailyStyleCategory category) return;
        await Detail.SaveDailyStyleAsync(editor, new(category.Id, dailyStyleSelection.ToArray()));
        DailyStylePopup.Hide(); dailyStyleEditor = null; dailyStyleSelection.Clear();
    });
    private void Import_Click(object sender, RoutedEventArgs args) => RunUiAction(Library.ImportFilesAsync);
    private void SaveNetwork_Click(object sender, RoutedEventArgs args) => RunUiAction(async () =>
    {
        if (Detail.Target is not { } target) return;
        await Library.ToggleNetworkPlaylistAsync(target.Platform, target.Params.Id!, Detail.CatalogHeading, Detail.CatalogDetailArtwork, Detail.CatalogTotal);
        Refresh();
    });
    private void DailyMore_Click(object sender, RoutedEventArgs args)
    {
        var flyout = new MenuFlyout();
        var other = new MenuFlyoutItem { Text = Detail.IsDailyStyle ? "每日推荐" : "风格推荐", FontWeight = Microsoft.UI.Text.FontWeights.Normal };
        other.Click += (_, _) => RunUiAction(Detail.ChangeDailyBranchAsync); flyout.Items.Add(other);
        MusicContentMenus.ApplyStyles((FrameworkElement)sender, flyout); flyout.ShowAt((FrameworkElement)sender);
    }
    private void Batch_Click(object sender, RoutedEventArgs args) => Detail.ToggleBatchMode();
    private void SelectAll_Click(object sender, RoutedEventArgs args)
    {
        if (sender is CheckBox check) Detail.SetAllSelected(check.IsChecked == true);
    }
    private void RowSelect_Click(object sender, RoutedEventArgs args)
    {
        if (sender is FrameworkElement { Tag: SongRow song }) Detail.ToggleSongSelection(song);
    }
    private void AppendSelected_Click(object sender, RoutedEventArgs args)
    {
        if (!Detail.HasBatchSelection) return;
        animateQueueAdd?.Invoke(sender as FrameworkElement ?? AppendSelectedButton);
        RunUiAction(Detail.AppendSelectedAsync);
    }
    private void AddSelected_Click(object sender, RoutedEventArgs args)
    {
        if (Detail.SelectedSongs.Count == 0 || Library.Playlists.Count == 0) return;
        var flyout = new MenuFlyout();
        foreach (var playlist in Library.Playlists)
        {
            var item = new MenuFlyoutItem { Text = playlist.Name, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
            item.Click += (_, _) => RunUiAction(() => Detail.AddSelectedToPlaylistAsync(playlist.Id, playlist.Revision)); flyout.Items.Add(item);
        }
        MusicContentMenus.ApplyStyles((FrameworkElement)sender, flyout); flyout.ShowAt((FrameworkElement)sender);
    }
    private Task PlayAsync(SongRow song)
    { if (detailPage) return Detail.PlayAsync(song); Library.SelectedSong = song; return Library.PlaySelectionAsync(); }
    private void SetSelectedSong(SongRow song)
    { if (detailPage) Detail.CatalogSelectedSong = song; else Library.SelectedSong = song; }
    private static bool IsInsideButton(object? originalSource)
    {
        if (originalSource is not DependencyObject node) return false;
        while (node is not null && node is not ButtonBase) node = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(node);
        return node is ButtonBase;
    }
    private void SongRow_PointerPressed(object sender, PointerRoutedEventArgs args)
    {
        if (sender is not FrameworkElement { DataContext: SongRow song }) return;
        SetSelectedSong(song);
        if (detailPage && Detail.IsBatchMode && args.GetCurrentPoint(null).Properties.IsLeftButtonPressed && !IsInsideButton(args.OriginalSource))
            Detail.ToggleSongSelection(song);
    }
    private SongRow? FocusedSong()
    {
        if (FocusManager.GetFocusedElement(XamlRoot) is not DependencyObject focused) return null;
        if (FindRow(focused) is { } row && (row.DataContext as SongRow ?? row.Content as SongRow) is { } song) return song;
        return focused is FrameworkElement { DataContext: SongRow direct } ? direct : null;
    }
    private void Song_KeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (args.Key != VirtualKey.Enter) return;
        var song = FocusedSong() ?? (detailPage ? Detail.CatalogSelectedSong : Library.SelectedSong);
        if (song is null) return;
        args.Handled = true; RunUiAction(() => PlayAsync(song));
    }
    private void Song_RightTapped(object sender, RightTappedRoutedEventArgs args)
    { if (sender is FrameworkElement { DataContext: SongRow song } host) { OpenSongMenu(host, song, args.GetPosition(host)); args.Handled = true; } }
    private void OpenSongMenu(FrameworkElement host, SongRow song, Point? position = null)
    {
        menu?.Hide(); menu = new();
        if (FindRow(host) is { } target) { var previous = menuSongItem; menuSongItem = target; if (previous is { IsLoaded: true }) UpdateSongRowHighlight(previous); UpdateSongRowHighlight(target); }
        MenuFlyout activeMenu = menu;
        activeMenu.Closed += (_, _) => { if (!ReferenceEquals(menu, activeMenu)) return; menu = null; menuFavoriteItem = null; menuFavoriteSong = null; var previous = menuSongItem; menuSongItem = null; if (previous is { IsLoaded: true }) UpdateSongRowHighlight(previous); };
        menuFavoriteSong = song;
        menuFavoriteItem = MusicContentMenus.PopulateSongMenu(menu, Library, song, () => PlayAsync(song),
            () => { animateQueueAdd?.Invoke(host); return Library.AppendSongNextAsync(song); },
            () => IsLoaded && ReferenceEquals(host.DataContext, song), !detailPage && Library.IsCollectionPage ? () => { Library.SelectedSong = song; return Library.RemoveSongAsync(); } : null,
            () => Library.PlaySimilarSongsAsync(song), () => Library.OpenSongAlbumAsync(song));
        MusicContentMenus.ApplyStyles(host, menu);
        if (position is { } point) menu.ShowAt(host, new FlyoutShowOptions { Position = point });
        else menu.ShowAt(host);
    }
    internal MenuFlyout? OpenSongMenu(FrameworkElement host)
    {
        var song = FocusedSong() ?? (detailPage ? Detail.CatalogSelectedSong : Library.SelectedSong);
        if (song is not null) OpenSongMenu(host, song);
        return menu;
    }
    private void HistoryDate_Changed(object sender, SelectionChangedEventArgs args)
    { if (HistoryPicker.SelectedItem is string date && date != Library.HistoryDate) RunUiAction(() => Library.SelectHistoryDateAsync(date)); }
    private void RestoreArchive_Click(object sender, RoutedEventArgs args)
    { if (sender is FrameworkElement { Tag: string id }) RunUiAction(() => Library.RestoreArchiveAsync(id)); }
    private void DeleteArchive_Click(object sender, RoutedEventArgs args)
    { if (sender is FrameworkElement { Tag: string id }) RunUiAction(() => Library.DeleteArchiveAsync(id)); }
    private void PreviousPage_Click(object sender, RoutedEventArgs args) => RunUiAction(() => Library.PageAsync(-1));
    private void NextPage_Click(object sender, RoutedEventArgs args) => RunUiAction(() => Library.PageAsync(1));
    private async void End_Visible(FrameworkElement sender, EffectiveViewportChangedEventArgs args)
    {
        Rect visible = args.EffectiveViewport;
        visible.Intersect(new Rect(0, 0, sender.ActualWidth, sender.ActualHeight));
        if (loadingMore || !IsLoaded || visible.IsEmpty || visible.Width <= 0 || visible.Height <= 0) return;
        if (!(detailPage ? Detail.CanLoadMore : Library.CanLoadMoreCollection)) return;
        loadingMore = true;
        try { if (detailPage) await Detail.LoadMoreAsync(); else await Library.LoadMoreCollectionAsync(); }
        catch (Exception error) { Library.ReportUiError(error); }
        finally { loadingMore = false; }
    }
    private void Songs_DragItemsStarting(object sender, DragItemsStartingEventArgs args)
    { draggingSong = args.Items.OfType<SongRow>().FirstOrDefault(); if (detailPage || draggingSong is null) args.Cancel = true; else args.Data.RequestedOperation = DataPackageOperation.Move; }
    private static ListViewItem? FindRow(DependencyObject? node)
    { while (node is not null) { if (node is ListViewItem row) return row; node = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(node); } return null; }
    private void Songs_DragOver(object sender, DragEventArgs args)
    {
        var row = FindRow(args.OriginalSource as DependencyObject);
        if (draggingSong is null || detailPage || row?.Content is not SongRow target || ReferenceEquals(target, draggingSong))
        { args.AcceptedOperation = DataPackageOperation.None; ClearInsertion(); return; }
        bool after = args.GetPosition(row).Y >= row.ActualHeight / 2;
        if (!ReferenceEquals(row, insertionRow) || after != insertAfter)
        {
            ClearInsertion(); insertionRow = row; insertAfter = after;
            row.BorderBrush = (Brush)DesktopVisual.Resource(row, "MeowFilm.Brush.Accent");
            row.BorderThickness = after ? new Thickness(0, 0, 0, 2) : new Thickness(0, 2, 0, 0);
        }
        args.AcceptedOperation = DataPackageOperation.Move; args.Handled = true;
        var position = args.GetPosition(SongsList).Y;
        if (position < 36) SongsList.ScrollIntoView(SongsList.Items.FirstOrDefault());
        else if (SongsList.ActualHeight - position < 36) SongsList.ScrollIntoView(SongsList.Items.LastOrDefault());
    }
    private void Songs_Drop(object sender, DragEventArgs args)
    {
        var source = draggingSong; var target = insertionRow?.Content as SongRow; bool after = insertAfter;
        bool accepted = Library.CanReorderPlaylist && source is not null && target is not null && !ReferenceEquals(source, target);
        args.AcceptedOperation = accepted ? DataPackageOperation.Move : DataPackageOperation.None; args.Handled = true; EndDrag();
        if (accepted) RunUiAction(() => Library.ReorderPlaylistSongAsync(source!, target!, after));
    }
    private void ClearInsertion()
    { var row = insertionRow; insertionRow = null; if (row is not null) { row.ClearValue(Control.BorderBrushProperty); row.ClearValue(Control.BorderThicknessProperty); } }
    private void EndDrag() { ClearInsertion(); draggingSong = null; }
}
