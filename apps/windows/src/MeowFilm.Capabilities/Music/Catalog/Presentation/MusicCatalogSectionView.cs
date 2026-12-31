using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;

namespace MeowFilm.Capabilities;

public sealed class MusicCatalogSectionView : UserControl
{
    private MusicCatalogSectionDisplay? display;
    private MusicCatalogSection? section;
    private Shelf? shelf;
    internal MusicCatalogSection? BoundSection => section;
    internal Shelf? ShelfControl => shelf;
    internal Button AppendButton => append;
    private ItemsRepeater? grid;
    private Grid? loadingBody;
    private double lastMeasuredWidth;
    private MusicCatalogCardLayout currentCardLayout;
    private string presentation = "";
    private readonly CatalogSectionView sectionView = new();
    private readonly Button append = new()
    {
        Width = 32,
        Height = 32,
        MinWidth = 32,
        MinHeight = 32,
        Margin = new Thickness(0),
        Padding = new Thickness(0),
        CornerRadius = new CornerRadius(16),
        Content = new DesktopIcon { Kind = DesktopIconKind.Add, Size = 16 }
    };
    private readonly Grid appendHost;
    public MusicCatalogSectionView()
    {
        Content = sectionView;
        if (DesktopVisual.TryAppStyle("MeowFilm.GhostButton") is { } ghostStyle) append.Style = ghostStyle;
        appendHost = new Grid { MinHeight = 34, VerticalAlignment = VerticalAlignment.Center, Children = { append } };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(append, "添加到播放列表");
        ToolTipService.SetToolTip(append, "添加到播放列表");
        append.Click += async (_, _) =>
        {
            if (display?.Context is not { AppendSongs: { } add } context || section is not { Items.Count: > 0 }) return;
            context.AnimateQueueAdd?.Invoke(append);
            try { await add(); }
            catch (Exception error) { context.ReportError(error); }
        };
        sectionView.TitleClicked += Action_Click;
        sectionView.ActionClicked += More_Click;
        DataContextChanged += (_, _) => Observe();
        Loaded += (_, _) => Observe();
        Unloaded += (_, _) => { if (!IsLoaded) Detach(); };
    }
    private void Detach()
    {
        if (display is not null) display.PropertyChanged -= Changed;
        if (section is not null) section.PropertyChanged -= Changed;
        if (grid is not null) grid.MinHeight = 0;
    }
    protected override Windows.Foundation.Size MeasureOverride(Windows.Foundation.Size availableSize)
    {
        double width = double.IsFinite(availableSize.Width) && availableSize.Width > 0 ? availableSize.Width : ActualWidth;
        if (width > 0) lastMeasuredWidth = width;
        if (section?.Id == "search-songs") SyncSearchSongsReservedHeight(width);
        return base.MeasureOverride(availableSize);
    }
    private static double SearchSongsReservedHeight(double availableWidth)
    {
        int cols = availableWidth > 0 && availableWidth < 820 ? 1 : 2;
        return cols == 1 ? 362 : 214;
    }
    private double CurrentWidth() => ActualWidth > 0 ? ActualWidth : lastMeasuredWidth;
    private void SyncSearchSongsReservedHeight(double availableWidth)
    {
        if (section?.Id != "search-songs")
        {
            if (grid is not null) grid.MinHeight = 0;
            return;
        }
        double reserved = SearchSongsReservedHeight(availableWidth);
        if (section.IsLoading && section.Items.Count == 0)
        {
            if (loadingBody is not null) loadingBody.Height = reserved;
            if (grid is not null) grid.MinHeight = 0;
        }
        else if (grid is not null)
        {
            grid.MinHeight = section.IsLoading ? reserved : 0;
        }
    }
    private void Observe()
    {
        Detach(); display = DataContext as MusicCatalogSectionDisplay; section = display?.Section;
        if (display is not null) display.PropertyChanged += Changed;
        if (section is not null) section.PropertyChanged += Changed;
        Refresh();
    }
    private void Changed(object? sender, PropertyChangedEventArgs args)
    { if (sender == display && args.PropertyName == nameof(MusicCatalogSectionDisplay.Section)) Observe(); else Refresh(); }
    private void Refresh()
    {
        if (display is null || section is null) return;
        section.SyncTabSelection();
        sectionView.Title = section.Title;
        bool showAppendHost = section.Id == "search-songs" && display.Context?.AppendSongs is not null;
        sectionView.Trailing = showAppendHost ? appendHost : null;
        if (showAppendHost)
        {
            bool hasSongs = section.Items.Count > 0;
            append.IsEnabled = hasSongs;
            append.Opacity = hasSongs ? 1 : 0;
            append.IsHitTestVisible = hasSongs;
        }
        sectionView.CanOpenTitle = section.Action?.CanOpen == true;
        bool showMore = display.Context?.More is not null && section.ShowMore;
        sectionView.ActionText = showMore ? "查看更多" : "";
        sectionView.ShowAction = showMore;
        sectionView.ShowRefresh = false;
        sectionView.ShowLoading = section.IsLoading && section.Items.Count > 0 && section.Id is not ("search-songs" or "search-playlists");
        if (section.Tabs is { Count: > 0 } tabs)
        {
            var panel = sectionView.Subheader as WrapPanel;
            if (panel is null || panel.Children.Count != tabs.Count || panel.Children.Cast<Button>().Where((button, index) => !ReferenceEquals(button.Tag, tabs[index])).Any())
            {
                panel = new WrapPanel();
                foreach (var tab in tabs)
                {
                    var button = new Button { Content = tab.Title, Tag = tab, Style = (Style)DesktopVisual.Resource(this, "MeowFilm.Button"),
                        FontWeight = Microsoft.UI.Text.FontWeights.Normal, Margin = new Thickness(0, 0, 8, 8), Height = 32, MinHeight = 0,
                        Padding = new Thickness(14, 2, 14, 2), CornerRadius = new CornerRadius(16) };
                    ApplySectionTabVisual(button, tab);
                    button.Click += SectionTab_Click;
                    panel.Children.Add(button);
                }
                sectionView.Subheader = panel;
            }
            else foreach (var button in panel.Children.OfType<Button>()) ApplySectionTabVisual(button, (MusicCatalogTab)button.Tag);
        }
        else sectionView.Subheader = null;
        bool playlistList = section.IsPlaylistSection && display.Context?.PlaylistListView == true;
        bool twoColumn = section.Layout == "ranking" || section.Layout == "songs" || section.Id == "search-songs" || section.Layout == "song-list" || section.Layout == "vip-songs";
        bool isSongCard = section.IsSongSection || section.Id == "search-songs" || section.Layout is "songs" or "song-list" or "vip-songs";
        var layout = playlistList ? MusicCatalogCardLayout.Row : section.IsBannerSection ? MusicCatalogCardLayout.Banner : section.IsEntrySection ? MusicCatalogCardLayout.Entry
            : isSongCard ? MusicCatalogCardLayout.Song : section.IsRankingPreviewSection ? MusicCatalogCardLayout.Ranking
            : section.IsRankingCoverSection ? MusicCatalogCardLayout.RankCover : section.IsArtistSection ? MusicCatalogCardLayout.Artist
            : section.IsAlbumChart ? MusicCatalogCardLayout.AlbumRank : section.IsArtistUpdatesSection ? MusicCatalogCardLayout.Row : MusicCatalogCardLayout.Playlist;
        currentCardLayout = layout;
        bool albumList = section.Layout == "album" || section.IsAlbumChart || section.Layout == "album-list";
        string next = twoColumn ? "two-column" : albumList || playlistList ? "list"
            : section.IsGridSection || section.IsArtistSection || section.IsArtistUpdatesSection ? "grid"
            : section.IsRankingCoverSection ? "shelf" : section.IsSongShelfSection ? "songs" : "shelf";
        if (next != presentation)
        {
            presentation = next;
            if (next is "grid" or "two-column" or "list")
            {
                shelf = null;
                if (grid is not null)
                {
                    grid.ElementPrepared -= Grid_ElementPrepared;
                    grid.ElementClearing -= Grid_ElementClearing;
                }
                double twoColHeight = layout == MusicCatalogCardLayout.Ranking ? 154 : 66;
                grid = new ItemsRepeater
                {
                    Layout = next == "two-column"
                        ? new UniformGridLayout { MinItemWidth = 400, MinItemHeight = twoColHeight, MaximumRowsOrColumns = 2, MinColumnSpacing = 20, MinRowSpacing = layout == MusicCatalogCardLayout.Ranking ? 20 : 8, ItemsStretch = UniformGridLayoutItemsStretch.Fill }
                        : next == "list"
                            ? new StackLayout { Spacing = 4 }
                            : new UniformGridLayout { MinItemWidth = section.IsArtistSection ? 150 : 124, MinItemHeight = section.IsArtistSection ? 204 : 180, MinColumnSpacing = 16, MinRowSpacing = 16, ItemsStretch = UniformGridLayoutItemsStretch.Fill },
                    ItemTemplate = MusicCatalogCardTemplates.Shared["CardViewTemplate"] as DataTemplate
                };
                ArtworkItemsScope.SetItemKeySelector(grid, item => ((MusicCatalogCard)item).Key);
                ArtworkItemsScope.SetItemResourcesSelector(grid, item => MusicCatalogCardView.ArtworkResources((MusicCatalogCard)item));
                grid.ElementPrepared += Grid_ElementPrepared;
                grid.ElementClearing += Grid_ElementClearing;
                sectionView.Body = grid;
            }
            else
            {
                if (grid is not null)
                {
                    grid.ElementPrepared -= Grid_ElementPrepared;
                    grid.ElementClearing -= Grid_ElementClearing;
                    grid = null;
                }
                shelf = new Shelf { RowsPerColumn = next == "songs" ? 3 : 1 };
                shelf.HorizontalOffsetCommitted += Shelf_OffsetCommitted;
                shelf.SetArtworkItemKeySelector(item => ((MusicCatalogCardView)item).Card!.Key);
                shelf.SetArtworkItemResourcesSelector(item => MusicCatalogCardView.ArtworkResources(((MusicCatalogCardView)item).Card!));
                sectionView.Body = shelf;
            }
        }
        if (shelf is not null)
        {
            foreach (var card in display.Cards) { card.Presentation = layout; card.AttachContext(display.Context); }
            shelf.IsBanner = section.IsBannerSection;
            shelf.ImageAspectRatio = section.IsBannerSection ? 2.56 : section.IsSongShelfSection ? 0.0 : 1.0;
            shelf.MinimumCardWidth = section.IsRankingCoverSection ? 120 : section.IsEntrySection ? 150 : section.IsSongShelfSection ? 290 : 124;
            shelf.HorizontalOffset = section.HorizontalOffset;
            if (!ReferenceEquals(shelf.ItemsSource, display.Cards)) shelf.ItemsSource = display.Cards;
        }
        if (grid is not null)
        {
            if (!ReferenceEquals(grid.ItemsSource, display.Items)) grid.ItemsSource = display.Items;
            for (int i = 0; i < display.Items.Count; i++)
            {
                if (grid.TryGetElement(i) is MusicCatalogCardView realized)
                {
                    realized.Presentation = currentCardLayout;
                    realized.AttachContext(display.Context);
                    realized.UpdateCard(display.Items[i]);
                }
            }
            if (section.IsLoading && section.Items.Count == 0)
            {
                sectionView.ShowAction = false;
                grid.MinHeight = 0;
                double loadingHeight = section.Id == "search-songs"
                    ? SearchSongsReservedHeight(CurrentWidth())
                    : section.Id == "search-playlists" ? 180 : 68;
                sectionView.Body = EnsureLoadingBody(loadingHeight);
            }
            else
            {
                if (!ReferenceEquals(sectionView.Body, grid))
                    sectionView.Body = grid;
                SyncSearchSongsReservedHeight(CurrentWidth());
            }
        }
    }
    private void Grid_ElementPrepared(ItemsRepeater sender, ItemsRepeaterElementPreparedEventArgs args)
    {
        if (args.Element is not MusicCatalogCardView view) return;
        view.Presentation = currentCardLayout;
        view.AttachContext(display?.Context);
        if (display is not null && args.Index >= 0 && args.Index < display.Items.Count)
            view.UpdateCard(display.Items[args.Index]);
    }
    private static void Grid_ElementClearing(ItemsRepeater sender, ItemsRepeaterElementClearingEventArgs args)
    {
        if (args.Element is MusicCatalogCardView view) view.AttachContext(null);
    }
    private Grid EnsureLoadingBody(double height)
    {
        loadingBody ??= new Grid
        {
            Children =
            {
                new ProgressRing
                {
                    Width = 22, Height = 22, IsActive = true,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                }
            }
        };
        loadingBody.Height = height;
        return loadingBody;
    }
    private void Shelf_OffsetCommitted(object? sender, double offset) { if (section is not null) section.HorizontalOffset = offset; }
    private void ApplySectionTabVisual(Button button, MusicCatalogTab tab)
    { button.Background = (Brush)DesktopVisual.Resource(this, tab.Selected ? "MeowFilm.Brush.AccentSoft" : "MeowFilm.Brush.Surface"); button.Foreground = (Brush)DesktopVisual.Resource(this, tab.Selected ? SystemAppearance.IsHighContrast ? "MeowFilm.Brush.OnAccent" : "MeowFilm.Brush.Accent" : "MeowFilm.Brush.Text"); }
    private async void Run(Func<Task> action)
    { try { await action(); } catch (Exception error) { display?.Context?.ReportError(error); } }
    private void More_Click(object sender, RoutedEventArgs args) { if (display?.Context?.More is { } more && section is { } current) Run(() => more(current)); }
    private void Action_Click(object sender, RoutedEventArgs args) { if (display?.Context is { } context && section?.Action is { } action) Run(() => context.Open(action)); }
    private void SectionTab_Click(object sender, RoutedEventArgs args)
    {
        if (sender is Button { Tag: MusicCatalogTab tab } button)
        {
            display?.Context?.SelectTab(tab);
            if (sectionView.Subheader is WrapPanel panel) foreach (var item in panel.Children.OfType<Button>()) ApplySectionTabVisual(item, (MusicCatalogTab)item.Tag);
        }
    }
}
