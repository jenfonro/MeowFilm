using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

public sealed class MusicCatalogSectionView : UserControl
{
    private MusicCatalogSectionDisplay? display;
    private MusicCatalogSection? section;
    private Shelf? shelf;
    internal MusicCatalogSection? BoundSection => section;
    internal Shelf? ShelfControl => shelf;
    private ItemsControl? grid;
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
        sectionView.ShowLoading = section.IsLoading;
        if (section.Tabs is { Count: > 0 } tabs)
        {
            var panel = sectionView.Subheader as WrapPanel;
            if (panel is null || panel.Children.Count != tabs.Count || panel.Children.Cast<ToggleButton>().Where((button, index) => !ReferenceEquals(button.Tag, tabs[index])).Any())
            {
                panel = new WrapPanel();
                foreach (var tab in tabs)
                {
                    var button = new ToggleButton { Content = tab.Title, Tag = tab, IsChecked = tab.Selected,
                        FontWeight = Microsoft.UI.Text.FontWeights.Normal, Margin = new Thickness(0, 0, 8, 0) };
                    button.Click += SectionTab_Click;
                    panel.Children.Add(button);
                }
                sectionView.Subheader = panel;
            }
            else foreach (var button in panel.Children.Cast<ToggleButton>()) button.IsChecked = ((MusicCatalogTab)button.Tag).Selected;
        }
        else sectionView.Subheader = null;
        var layout = section.IsBannerSection ? MusicCatalogCardLayout.Banner : section.IsEntrySection ? MusicCatalogCardLayout.Entry
            : section.IsSongSection ? MusicCatalogCardLayout.Song : section.IsRankingPreviewSection ? MusicCatalogCardLayout.Ranking
            : section.IsRankingCoverSection ? MusicCatalogCardLayout.RankCover : section.IsArtistSection ? MusicCatalogCardLayout.Artist
            : section.IsAlbumChart ? MusicCatalogCardLayout.AlbumRank : section.IsArtistUpdatesSection ? MusicCatalogCardLayout.Row : MusicCatalogCardLayout.Playlist;
        foreach (var card in display.Cards) { card.Presentation = layout; card.AttachContext(display.Context); }
        string next = section.IsGridSection || section.IsArtistSection || section.IsArtistUpdatesSection ? "grid"
            : section.IsSongShelfSection ? "songs" : "shelf";
        if (next != presentation)
        {
            presentation = next;
            if (next == "grid")
            {
                shelf = null;
                grid = new ItemsControl { ItemsPanel = MusicCatalogCardTemplates.Shared.GetPanelTemplate(section.IsArtistSection ? "ArtistCardsPanel" : section.IsGridSection ? "GridCardsPanel" : "DefaultStackPanel") };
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
            shelf.MinimumCardWidth = section.IsSongShelfSection ? 400 : section.IsEntrySection ? 150 : 124;
            shelf.HorizontalOffset = section.HorizontalOffset;
            if (!ReferenceEquals(shelf.ItemsSource, display.Cards)) shelf.ItemsSource = display.Cards;
        }
        if (grid is not null && !ReferenceEquals(grid.ItemsSource, display.Cards)) grid.ItemsSource = display.Cards;
    }
    private void Shelf_OffsetCommitted(object? sender, double offset) { if (section is not null) section.HorizontalOffset = offset; }
    private async void Run(Func<Task> action)
    { try { await action(); } catch (Exception error) { display?.Context?.ReportError(error); } }
    private void More_Click(object sender, RoutedEventArgs args) { if (display?.Context?.More is { } more && section is { } current) Run(() => more(current)); }
    private void Action_Click(object sender, RoutedEventArgs args) { if (display?.Context is { } context && section?.Action is { } action) Run(() => context.Open(action)); }
    private void SectionTab_Click(object sender, RoutedEventArgs args)
    {
        if (sender is ToggleButton { Tag: MusicCatalogTab tab } button)
        {
            display?.Context?.SelectTab(tab);
            button.IsChecked = tab.Selected;
        }
    }
}
