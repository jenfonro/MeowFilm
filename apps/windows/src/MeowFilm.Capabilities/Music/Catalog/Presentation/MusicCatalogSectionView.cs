using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

public sealed class MusicCatalogSectionView : UserControl
{
    private MusicCatalogSectionDisplay? display;
    private MusicCatalogSection? section;
    private Shelf? shelf;
    internal MusicCatalogSection? BoundSection => section;
    internal Shelf? ShelfControl => shelf;
    private ItemsRepeater? grid;
    private string presentation = "";
    private readonly CatalogSectionView sectionView = new();
    public MusicCatalogSectionView()
    {
        Content = sectionView;
        sectionView.TitleClicked += Action_Click;
        sectionView.ActionClicked += More_Click;
        DataContextChanged += (_, _) => Observe();
        Loaded += (_, _) => Observe();
        Unloaded += (_, _) => { if (!IsLoaded) Detach(); };
    }
    private void Detach()
    { if (display is not null) display.PropertyChanged -= Changed; if (section is not null) section.PropertyChanged -= Changed; }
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
        sectionView.CanOpenTitle = section.Action?.CanOpen == true;
        sectionView.ActionText = display.Context?.More is not null ? "查看更多" : "";
        sectionView.ShowAction = display.Context?.More is not null;
        sectionView.ShowRefresh = false;
        sectionView.ShowLoading = section.IsLoading && section.Items.Count > 0;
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
        var layout = playlistList ? MusicCatalogCardLayout.Row : section.IsBannerSection ? MusicCatalogCardLayout.Banner : section.IsEntrySection ? MusicCatalogCardLayout.Entry
            : section.IsSongSection ? MusicCatalogCardLayout.Song : section.IsRankingPreviewSection ? MusicCatalogCardLayout.Ranking
            : section.IsRankingCoverSection ? MusicCatalogCardLayout.RankCover : section.IsArtistSection ? MusicCatalogCardLayout.Artist
            : section.IsAlbumChart ? MusicCatalogCardLayout.AlbumRank : section.IsArtistUpdatesSection ? MusicCatalogCardLayout.Row : MusicCatalogCardLayout.Playlist;
        foreach (var card in display.Cards) { card.Presentation = layout; card.AttachContext(display.Context); }
        bool twoColumn = section.Layout == "ranking" || section.Layout == "songs" || section.Id == "search-songs" || section.Layout == "song-list" || section.Layout == "vip-songs";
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
                grid = new ItemsRepeater { Layout = next == "two-column" ? new UniformGridLayout { MinItemWidth = 400, MinItemHeight = 66, MinColumns = 2 } : next == "list" ? new StackLayout() : new UniformGridLayout { MinItemWidth = section.IsArtistSection ? 150 : 124, MinItemHeight = 180 } };
                grid.ItemTemplate = MusicCatalogCardTemplates.Shared["CardViewTemplate"] as DataTemplate;
                sectionView.Body = grid;
            }
            else
            {
                grid = null;
                shelf = new Shelf { RowsPerColumn = next == "songs" ? 3 : 1 };
                shelf.HorizontalOffsetCommitted += Shelf_OffsetCommitted;
                shelf.SetArtworkItemKeySelector(item => ((MusicCatalogCardView)item).Card!.Key);
                shelf.SetArtworkItemResourcesSelector(item => MusicCatalogCardView.ArtworkResources(((MusicCatalogCardView)item).Card!));
                sectionView.Body = shelf;
            }
        }
        if (shelf is not null)
        {
            shelf.IsBanner = section.IsBannerSection;
            shelf.ImageAspectRatio = section.IsBannerSection ? 2.56 : section.IsSongShelfSection ? 0.0 : 1.0;
            shelf.MinimumCardWidth = section.IsRankingCoverSection ? 120 : section.IsEntrySection ? 150 : section.IsSongShelfSection ? 290 : 124;
            shelf.HorizontalOffset = section.HorizontalOffset;
            if (!ReferenceEquals(shelf.ItemsSource, display.Cards)) shelf.ItemsSource = display.Cards;
        }
        if (grid is not null) { grid.ItemsSource = display.Cards; if (section.IsLoading && section.Items.Count == 0) { sectionView.ShowAction = false; sectionView.Body = new Grid { Height = section.Id == "search-songs" ? 68 : section.Id == "search-playlists" ? 180 : 68, Children = { new ProgressRing { Width = 22, Height = 22, IsActive = true, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center } } }; } }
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
