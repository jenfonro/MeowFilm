using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using Windows.ApplicationModel.DataTransfer;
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
    private readonly MusicCatalogOptionalReadService optionalReads;
    private readonly MusicCatalogSectionDisplayCollection detailDisplay = new();
    private readonly Action onPageLoaded;
    private void OptionalReadError(Exception error) => (route == "catalog-home" ? (MusicContentController)Home : Explore).ReportUiError(error);
    private readonly DesktopHeaderAction refreshAction, renamePlaylistAction, deletePlaylistAction;
    private bool refreshing;
    private bool playlistDialogOpen, playlistDialogSubmitting, loadingMore, detailPage;
    private string route = "catalog-home";
    private MenuFlyout? menu;
    private SongRow? draggingSong;
    internal bool IsPlaylistDialogOpen => playlistDialogOpen;
    internal DesktopNavigationGroupAction CreatePlaylistAction { get; }
    public event EventHandler? HeaderChanged;
    public DesktopHeaderContribution Header => new("", "", SearchVisible: true, SearchEnabled: true,
        Actions: !route.StartsWith("catalog-", StringComparison.Ordinal) && Library.IsCollectionPage && Library.CanDeleteCollection ? [renamePlaylistAction, deletePlaylistAction] : [refreshAction]) { SearchTargetId = "music" };

    internal MusicView(MusicLibraryController library, MusicHomeController home, MusicExploreController explore,
        MusicPlaylistDetailController detail, MusicDiscoveryController discovery, MusicNativeCatalogOwner catalog,
        MusicCatalogOptionalReadService optionalReads, DesktopNavigationGroupAction createPlaylistAction, Action onPageLoaded)
    {
        (Library, Home, Explore, Detail, Discovery, this.optionalReads, CreatePlaylistAction, this.onPageLoaded) =
            (library, home, explore, detail, discovery, optionalReads, createPlaylistAction, onPageLoaded);
        refreshAction = new("music.refresh", "刷新", _ => RefreshAsync());
        renamePlaylistAction = new("music.playlist.rename", "重命名", RenamePlaylistNameAsync, () => Library.CanDeleteCollection);
        deletePlaylistAction = new("music.playlist.delete", "删除", DeletePlaylistAsync, () => Library.CanDeleteCollection);
        InitializeComponent();
        detailDisplay.SetContext(new(library, detail.OpenCardAsync, detail.PlayCardAsync, detail.AppendCardAsync,
            detail.ReportUiError, detail.SelectSectionTab));
        detailDisplay.Observe(detail.CatalogSections); DetailCards.ItemsSource = detailDisplay.Items;
        CatalogView.Bind(home, explore, library, catalog, optionalReads); DiscoveryView.Bind(discovery);
        ArtworkItemsScope.SetItemKeySelector(SongsList, item => ((SongRow)item).SelectionKey);
        ArtworkItemsScope.SetItemResourcesSelector(SongsList, item => { var song = (SongRow)item; return [new ArtworkItemResource("cover", song.Cover, song.Id)]; });
        Loaded += (_, _) => { Observe(true); UpdateResourceVisibility(); Refresh(); this.onPageLoaded(); };
        Unloaded += (_, _) => { if (!IsLoaded) { Observe(false); optionalReads.IsActive = false; menu?.Hide(); } };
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
        Refresh(); HeaderChanged?.Invoke(this, EventArgs.Empty);
    }
    internal void ShowRoute(string value)
    {
        if (route != value) { BatchButton.IsChecked = false; SongsList.SelectionMode = ListViewSelectionMode.Single; Detail.SetSelection([]); }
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
        SongsList.Visibility = !(detailPage && !Detail.IsSongDetail) && !catalog && route is not ("catalog-discovery" or "archives") ? Visibility.Visible : Visibility.Collapsed;
        var source = detailPage ? Detail.CatalogSongsSource : Library.LibrarySongsSource;
        if (!ReferenceEquals(SongsList.ItemsSource, source)) SongsList.ItemsSource = source;
        DetailHeader.Visibility = detailPage || !catalog && route != "catalog-discovery" && Library.IsCollectionPage || route == "history" ? Visibility.Visible : Visibility.Collapsed;
        DetailTitle.Text = detailPage ? Detail.CatalogHeading : Library.Heading;
        DetailSubtitle.Text = detailPage ? Detail.DetailSubtitle : Library.CountText;
        DetailArtwork.Address = detailPage ? Detail.CatalogDetailArtwork : Library.CollectionArtwork;
        HistoryPicker.Visibility = route == "history" ? Visibility.Visible : Visibility.Collapsed;
        SaveNetworkButton.Visibility = detailPage && Detail.CanSaveNetworkPlaylist ? Visibility.Visible : Visibility.Collapsed;
        ImportButton.Visibility = !catalog && !detailPage && Library.IsCollectionPage ? Visibility.Visible : Visibility.Collapsed;
        DailyBranchButton.Visibility = detailPage && Detail.Target?.Operation == "daily" ? Visibility.Visible : Visibility.Collapsed;
        DailyStyleButton.Visibility = detailPage && Detail.IsDailyStyle ? Visibility.Visible : Visibility.Collapsed;
        BatchButton.Visibility = detailPage && Detail.IsSongDetail ? Visibility.Visible : Visibility.Collapsed;
        BatchToolbar.Visibility = detailPage && BatchButton.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
        Pager.Visibility = !detailPage && Library.ShowSongPager && SongsList.Visibility == Visibility.Visible ? Visibility.Visible : Visibility.Collapsed;
        SongsList.CanDragItems = !detailPage && Library.CanReorderPlaylist;
        ChartFilters.Visibility = detailPage && Detail.IsSalesChart ? Visibility.Visible : Visibility.Collapsed;
        ChartKindPicker.SelectedValue = Detail.ChartKind; ChartPeriodPicker.SelectedValue = Detail.ChartPeriod; ChartYearPicker.Value = Detail.ChartYear;
        ChartPeriodPicker.Visibility = Detail.ChartKind == "song-sales" ? Visibility.Collapsed : Visibility.Visible;
        ChartYearPicker.Visibility = Detail.ChartPeriod == "yearly" && Detail.ChartKind != "song-sales" ? Visibility.Visible : Visibility.Collapsed;
        }
        finally { refreshing = false; }
    }
    private Task RefreshAsync() => route == "catalog-home" ? Home.RefreshAsync() : route == "catalog-discovery" ? Discovery.RefreshDiscoveryAsync()
        : detailPage ? Detail.RefreshAsync() : route == "catalog-channels" || route.StartsWith("catalog-channel/", StringComparison.Ordinal) ? Explore.RefreshAsync() : Library.RefreshAsync();
    private async Task DeletePlaylistAsync(CancellationToken token)
    {
        var request = new DesktopDialogRequest { Title = "删除歌单", Content = "删除此歌单？", PrimaryButtonText = "删除", CloseButtonText = "取消" };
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
    internal double CaptureScroll() => detailPage && !Detail.IsSongDetail ? DetailCardsScroll.VerticalOffset : CatalogView.ActiveScroll.VerticalOffset;
    internal void RestoreScroll(double offset)
    { if (detailPage && !Detail.IsSongDetail) DetailCardsScroll.ChangeView(null, offset, null, true); else if (route.StartsWith("catalog-", StringComparison.Ordinal)) CatalogView.ActiveScroll.ChangeView(null, offset, null, true); else if (Library.SelectedSong is { } row) SongsList.ScrollIntoView(row); }
    private void PlayAll_Click(object sender, RoutedEventArgs args) => RunUiAction(() => detailPage ? Detail.PlayAsync() : Library.PlayCollectionAsync());
    private void Chart_Changed(object sender, SelectionChangedEventArgs args)
    {
        if (refreshing || !detailPage || !Detail.IsSalesChart || ChartKindPicker.SelectedValue is not string kind || ChartPeriodPicker.SelectedValue is not string period) return;
        RunUiAction(() => Detail.ChangeChartAsync(kind, kind == "song-sales" ? "daily" : period, period == "yearly" ? Detail.ChartYear : null));
    }
    private void ChartYear_Changed(NumberBox sender, NumberBoxValueChangedEventArgs args)
    {
        if (!refreshing && detailPage && Detail.IsSalesChart && double.IsFinite(args.NewValue))
            RunUiAction(() => Detail.ChangeChartAsync(Detail.ChartKind, Detail.ChartPeriod, checked((int)args.NewValue)));
    }
    private void DailyBranch_Click(object sender, RoutedEventArgs args) => RunUiAction(Detail.ChangeDailyBranchAsync);
    private void DailyStyle_Click(object sender, RoutedEventArgs args) => RunUiAction(async () =>
    {
        var editor = await Detail.OpenDailyStyleEditorAsync();
        var categories = new ComboBox { ItemsSource = editor.Categories, DisplayMemberPath = "Name", SelectedIndex = 0, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
        var tags = new ListView { SelectionMode = ListViewSelectionMode.Multiple, DisplayMemberPath = "Name", MaxHeight = 320 };
        void UpdateTags() { if (categories.SelectedItem is MeowFilm.Capabilities.Platforms.MusicDailyStyleCategory category) tags.ItemsSource = category.Tags; }
        categories.SelectionChanged += (_, _) => UpdateTags(); UpdateTags();
        var content = new StackPanel { Spacing = 12 }; content.Children.Add(categories); content.Children.Add(tags);
        var request = new DesktopDialogRequest { Title = "选择风格", Content = content, PrimaryButtonText = "保存", CloseButtonText = "取消", IsPrimaryEnabled = false,
            OnPrimaryAsync = async () =>
            {
                if (categories.SelectedItem is not MeowFilm.Capabilities.Platforms.MusicDailyStyleCategory category) return false;
                await Detail.SaveDailyStyleAsync(editor, new(category.Id, tags.SelectedItems.Cast<MeowFilm.Capabilities.Platforms.MusicDailyStyleTag>().Select(tag => tag.Id).ToArray()));
                return true;
            } };
        tags.SelectionChanged += (_, _) => request.IsPrimaryEnabled = tags.SelectedItems.Count > 0;
        await DesktopModalHost.ShowDialogAsync(this, request);
    });
    private void Import_Click(object sender, RoutedEventArgs args) => RunUiAction(Library.ImportFilesAsync);
    private void SaveNetwork_Click(object sender, RoutedEventArgs args) => RunUiAction(Detail.SaveNetworkPlaylistAsync);
    private void Batch_Click(object sender, RoutedEventArgs args)
    { SongsList.SelectionMode = BatchButton.IsChecked == true ? ListViewSelectionMode.Multiple : ListViewSelectionMode.Single; Refresh(); }
    private void AppendSelected_Click(object sender, RoutedEventArgs args) => RunUiAction(Detail.AppendSelectedAsync);
    private void AddSelected_Click(object sender, RoutedEventArgs args)
    {
        var flyout = new MenuFlyout();
        foreach (var playlist in Library.Playlists)
        {
            var item = new MenuFlyoutItem { Text = playlist.Name, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
            item.Click += (_, _) => RunUiAction(() => Detail.AddSelectedToPlaylistAsync(playlist.Id, playlist.Revision)); flyout.Items.Add(item);
        }
        MusicContentMenus.ApplyStyles((FrameworkElement)sender, flyout); flyout.ShowAt((FrameworkElement)sender);
    }
    private void Song_Click(object sender, ItemClickEventArgs args)
    { if (BatchButton.IsChecked != true && args.ClickedItem is SongRow song) RunUiAction(() => PlayAsync(song)); }
    private Task PlayAsync(SongRow song)
    { if (detailPage) return Detail.PlayAsync(song); Library.SelectedSong = song; return Library.PlaySelectionAsync(); }
    private void Song_Selected(object sender, SelectionChangedEventArgs args)
    {
        if (detailPage) { Detail.CatalogSelectedSong = SongsList.SelectedItem as SongRow; Detail.SetSelection(SongsList.SelectedItems.OfType<SongRow>()); }
        else Library.SelectedSong = SongsList.SelectedItem as SongRow;
    }
    private void Song_KeyDown(object sender, KeyRoutedEventArgs args)
    { if (args.Key == VirtualKey.Enter && SongsList.SelectedItem is SongRow song) { args.Handled = true; RunUiAction(() => PlayAsync(song)); } }
    private void Song_RightTapped(object sender, RightTappedRoutedEventArgs args)
    { if (sender is FrameworkElement { DataContext: SongRow song } host) { OpenSongMenu(host, song); args.Handled = true; } }
    private void OpenSongMenu(FrameworkElement host, SongRow song)
    {
        menu?.Hide(); menu = new();
        MusicContentMenus.PopulateSongMenu(menu, Library, song, () => PlayAsync(song), () => Library.AppendSongNextAsync(song),
            () => IsLoaded && ReferenceEquals(host.DataContext, song), !detailPage && Library.IsCollectionPage ? () => { Library.SelectedSong = song; return Library.RemoveSongAsync(); } : null);
        MusicContentMenus.ApplyStyles(host, menu); menu.ShowAt(host);
    }
    internal MenuFlyout? OpenSongMenu(FrameworkElement host)
    { if (SongsList.SelectedItem is SongRow song) OpenSongMenu(host, song); return menu; }
    internal async Task<bool> ExecuteSongKeyAsync(VirtualKey key)
    { if (key != VirtualKey.Enter || SongsList.SelectedItem is not SongRow song) return false; await PlayAsync(song); return true; }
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
        if (loadingMore || !IsLoaded || args.EffectiveViewport.Width <= 0 || args.EffectiveViewport.Height <= 0) return;
        if (!(detailPage ? Detail.CanLoadMore : Library.CanLoadMoreCollection)) return;
        loadingMore = true;
        try { if (detailPage) await Detail.LoadMoreAsync(); else await Library.LoadMoreCollectionAsync(); }
        catch (Exception error) { Library.ReportUiError(error); }
        finally { loadingMore = false; }
    }
    private void Songs_DragItemsStarting(object sender, DragItemsStartingEventArgs args)
    { draggingSong = args.Items.OfType<SongRow>().FirstOrDefault(); if (detailPage || draggingSong is null) args.Cancel = true; else args.Data.RequestedOperation = DataPackageOperation.Move; }
    private void Songs_DragOver(object sender, DragEventArgs args)
    { if (draggingSong is not null && !detailPage) args.AcceptedOperation = DataPackageOperation.Move; }
    private void Songs_Drop(object sender, DragEventArgs args)
    {
        var source = draggingSong; draggingSong = null;
        if (source is null || detailPage) return;
        var container = args.OriginalSource as DependencyObject;
        while (container is not null && container is not ListViewItem) container = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(container);
        if (container is ListViewItem { Content: SongRow target } item)
            RunUiAction(() => Library.ReorderPlaylistSongAsync(source, target, args.GetPosition(item).Y > item.ActualHeight / 2));
    }
}
