using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public partial class MusicCatalogSectionView : UserControl, INotifyPropertyChanged
{
    private MusicCatalogSectionDisplay? display;
    private MusicCatalogSection? section;
    private Shelf? shelf;
    private ItemsControl? grid;
    private string presentation = "";
    public string SectionTitle => section?.Title ?? "";
    public bool IsSectionLoading => section?.IsLoading == true;
    public bool ShowRefreshButton => display?.Context?.Refresh is not null;
    public bool ShowMoreButton => display?.Context?.More is not null;
    public bool ShowActionButton => section?.Action?.CanOpen == true;
    public IReadOnlyList<MusicCatalogTab>? SectionTabs => section?.Tabs;
    public event PropertyChangedEventHandler? PropertyChanged;
    public MusicCatalogSectionView()
    {
        InitializeComponent();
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
                CardsHost.Content = grid;
            }
            else
            {
                grid = null;
                shelf = new Shelf { RowsPerColumn = next == "songs" ? 3 : 1 };
                shelf.HorizontalOffsetCommitted += Shelf_OffsetCommitted;
                shelf.SetArtworkItemKeySelector(item => ((MusicCatalogCardView)item).Card!.Key);
                shelf.SetArtworkItemResourcesSelector(item => MusicCatalogCardView.ArtworkResources(((MusicCatalogCardView)item).Card!));
                CardsHost.Content = shelf;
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
        PropertyChanged?.Invoke(this, new(""));
    }
    private void Shelf_OffsetCommitted(object? sender, double offset) { if (section is not null) section.HorizontalOffset = offset; }
    private async void Run(Func<Task> action)
    { try { await action(); } catch (Exception error) { display?.Context?.ReportError(error); } }
    private void Refresh_Click(object sender, RoutedEventArgs args) { if (display?.Context?.Refresh is { } refresh) Run(refresh); }
    private void More_Click(object sender, RoutedEventArgs args) { if (display?.Context?.More is { } more && section is { } current) Run(() => more(current)); }
    private void Action_Click(object sender, RoutedEventArgs args) { if (display?.Context is { } context && section?.Action is { } action) Run(() => context.Open(action)); }
    private void SectionTab_Click(object sender, RoutedEventArgs args) { if (sender is FrameworkElement { Tag: MusicCatalogTab tab }) display?.Context?.SelectTab(tab); }
}
