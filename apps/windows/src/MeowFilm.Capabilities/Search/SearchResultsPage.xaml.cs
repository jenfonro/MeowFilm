using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;

namespace MeowFilm.Capabilities;

public sealed class NovelSearchStatusItem(string id, string text) : INotifyPropertyChanged
{
    private string text = text;
    public string Id { get; } = id;
    public string Text
    {
        get => text;
        internal set
        {
            if (text == value) return;
            text = value;
            PropertyChanged?.Invoke(this, new(nameof(Text)));
        }
    }
    public event PropertyChangedEventHandler? PropertyChanged;
}

public sealed class NovelSearchCardItem(NovelBook book) : INotifyPropertyChanged
{
    private NovelBook book = book;
    public string Identity { get; } = book.SourceIdentity;
    public NovelBook Book => book;
    public string CoverAddress => NovelSourceService.BuildCoverAddress(book.InstallationId, book.CoverUrl, book.BookUrl);
    public IEnumerable<ArtworkItemResource> ArtworkResources => MeowFilm.Desktop.Artwork.ArtworkItemResource.Cover(CoverAddress, Identity);
    public string Name => book.Name;
    public string Author => book.Author;
    public event PropertyChangedEventHandler? PropertyChanged;

    internal void Update(NovelBook nextBook)
    {
        bool bookChanged = !ReferenceEquals(book, nextBook);
        string previousAddress = CoverAddress;
        string previousName = book.Name;
        string previousAuthor = book.Author;
        book = nextBook;
        if (bookChanged) PropertyChanged?.Invoke(this, new(nameof(Book)));
        if (previousAddress != CoverAddress)
        {
            PropertyChanged?.Invoke(this, new(nameof(CoverAddress)));
            PropertyChanged?.Invoke(this, new(nameof(ArtworkResources)));
        }
        if (previousName != nextBook.Name) PropertyChanged?.Invoke(this, new(nameof(Name)));
        if (previousAuthor != nextBook.Author) PropertyChanged?.Invoke(this, new(nameof(Author)));
    }
}

public partial class SearchResultsView : UserControl, IDesktopHeaderSource
{
    private readonly SearchResultsPage page;
    public SearchResultsPage Page => page;
    public ObservableCollection<NovelSearchStatusItem> NovelStatuses { get; } = [];
    public ObservableCollection<NovelSearchCardItem> NovelCardItems { get; } = [];
    private int filmColumns = 1;
    private bool novelBooksDirty = true, novelStatesDirty = true;
    internal ScrollViewer? FilmScroll => FilmItems.ScrollHost;
    internal ScrollViewer? NovelScroll => NovelBooks.ScrollHost;

    internal SearchResultsView(SearchResultsPage page)
    {
        this.page = page;
        InitializeComponent();
        var musicResults = new MusicSearchResultsView(page.Music.Search, page.Music.Library, page.Music.Playback);
        MusicHost.Content = musicResults;
        ArtworkItemsScope.SetItemKeySelector(NovelBooks, item => ((NovelSearchCardItem)item).Identity);
        ArtworkItemsScope.SetItemResourcesSelector(NovelBooks, item => ((NovelSearchCardItem)item).ArtworkResources);
        MeowFilm.Desktop.Artwork.ArtworkItemsScope.SetItemKeySelector(FilmItems, item => ((FilmSearchCardItem)item).Id);
        MeowFilm.Desktop.Artwork.ArtworkItemsScope.SetItemResourcesSelector(FilmItems,
            item => MeowFilm.Desktop.Artwork.ArtworkItemResource.Cover(((FilmSearchCardItem)item).Poster, ((FilmSearchCardItem)item).Id));
        Loaded += (_, _) =>
        {
            page.PropertyChanged -= PageChanged;
            page.PropertyChanged += PageChanged;
            ApplyFilmCardMetrics();
            if (page.Novel is { } module)
            {
                module.Search.Books.CollectionChanged -= NovelBooksChanged;
                module.Search.Books.CollectionChanged += NovelBooksChanged;
                module.Search.States.CollectionChanged -= NovelStatesChanged;
                module.Search.States.CollectionChanged += NovelStatesChanged;
                novelBooksDirty = novelStatesDirty = true;
                PublishNovel();
            }
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            page.PropertyChanged -= PageChanged;
            if (page.Novel is { } module)
            {
                module.Search.Books.CollectionChanged -= NovelBooksChanged;
                module.Search.States.CollectionChanged -= NovelStatesChanged;
            }
            novelBooksDirty = novelStatesDirty = true;
        };
    }

    private void PageChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(SearchResultsPage.Error))
            NoticeOutlet.Post(this, page.Error, page);
    }

    internal void RestoreFilmScroll(double offset)
    {
        if (FilmScroll is not { } scroll || Math.Abs(scroll.VerticalOffset - offset) < .5) return;
        scroll.ChangeView(null, offset, null, true);
    }

    private void Film_SizeChanged(object sender, SizeChangedEventArgs e) => ApplyFilmCardMetrics();
    private void FilmPanel_Loaded(object sender, RoutedEventArgs e) => ApplyFilmCardMetrics();

    private void ApplyFilmCardMetrics()
    {
        if (FilmItems.ItemsPanelRoot is not ItemsWrapGrid panel || FilmItems.ActualWidth <= 0) return;
        double scale = XamlRoot?.RasterizationScale ?? 1d;
        var (columns, pitch) = Shelf.MeasureCards(Math.Max(0, FilmItems.ActualWidth - 36), 180, 36);
        double width = Math.Max(0, pitch - 36);
        double gap = FilmItems.UseLayoutRounding && scale > 0 ? Math.Floor(36 * scale + 0.5) / scale : 36;
        double height = FilmCard.MeasureHeight(width, includeSubtitle: true, scale, FilmItems.UseLayoutRounding) + gap;
        if (panel.ItemWidth == pitch && panel.ItemHeight == height && filmColumns == columns) return;

        bool hadMetrics = double.IsFinite(panel.ItemHeight) && panel.ItemHeight > 0 && filmColumns > 0;
        var scroll = FilmScroll;
        double row = hadMetrics && scroll is not null ? scroll.VerticalOffset / panel.ItemHeight : 0;
        int anchor = (int)Math.Floor(row) * filmColumns;
        bool atEnd = hadMetrics && scroll is not null && scroll.VerticalOffset > 0 &&
            Math.Abs(scroll.ScrollableHeight - scroll.VerticalOffset) < .5;

        if (panel.ItemWidth != pitch) panel.ItemWidth = pitch;
        if (panel.ItemHeight != height) panel.ItemHeight = height;
        filmColumns = columns;

        if (hadMetrics && scroll is { VerticalOffset: > 0 })
        {
            double offset = atEnd ? scroll.ScrollableHeight : (anchor / columns + row - Math.Floor(row)) * height;
            scroll.ChangeView(null, offset, null, true);
        }
    }

    public DesktopHeaderContribution Header => new("") { SearchTargetId = page.SelectedTarget, SearchContextId = page.SelectedTab };
    public event EventHandler? HeaderChanged;

    internal void Present()
    {
        bool film = page.SelectedTab == "film";
        bool novel = page.SelectedTab == "novel";
        if (film || novel) page.Music.Search.Deactivate();
        else page.Music.Search.Activate();
        MusicHost.Visibility = film || novel ? Visibility.Collapsed : Visibility.Visible;
        FilmBody.Visibility = film ? Visibility.Visible : Visibility.Collapsed;
        FilmTools.Visibility = FilmBody.Visibility;
        NovelBody.Visibility = novel ? Visibility.Visible : Visibility.Collapsed;
        if (page.Novel is { } module)
        {
            if (novel) { module.SearchWebOwner = this; PublishNovel(); }
            else if (ReferenceEquals(module.SearchWebOwner, this)) module.SearchWebOwner = null;
        }
        HeaderChanged?.Invoke(this, EventArgs.Empty);
    }

    private void NovelBooksChanged(object? sender, NotifyCollectionChangedEventArgs args) => novelBooksDirty = true;
    private void NovelStatesChanged(object? sender, NotifyCollectionChangedEventArgs args) => novelStatesDirty = true;

    internal void PublishNovel()
    {
        if (page.SelectedTab != "novel" || page.Novel is not { } module) return;
        if (novelStatesDirty)
        {
            novelStatesDirty = false;
            var incoming = module.Search.States;
            var ids = incoming.Select(state => state.Source.InstallationId).ToHashSet(StringComparer.Ordinal);
            for (int i = NovelStatuses.Count - 1; i >= 0; i--)
                if (!ids.Contains(NovelStatuses[i].Id)) NovelStatuses.RemoveAt(i);
            for (int index = 0; index < incoming.Count; index++)
            {
                var source = incoming[index];
                string id = source.Source.InstallationId;
                string value = source.Source.Name + " · " + source.Status;
                int existing = index;
                while (existing < NovelStatuses.Count && NovelStatuses[existing].Id != id) existing++;
                if (existing == NovelStatuses.Count) NovelStatuses.Insert(index, new(id, value));
                else
                {
                    if (existing != index) NovelStatuses.Move(existing, index);
                    NovelStatuses[index].Text = value;
                }
            }
            while (NovelStatuses.Count > incoming.Count) NovelStatuses.RemoveAt(NovelStatuses.Count - 1);
        }
        if (novelBooksDirty)
        {
            novelBooksDirty = false;
            var incoming = module.Search.Books;
            var ids = incoming.Select(book => book.SourceIdentity).ToHashSet(StringComparer.Ordinal);
            for (int i = NovelCardItems.Count - 1; i >= 0; i--)
                if (!ids.Contains(NovelCardItems[i].Identity)) NovelCardItems.RemoveAt(i);
            for (int index = 0; index < incoming.Count; index++)
            {
                var book = incoming[index];
                int existing = index;
                while (existing < NovelCardItems.Count && NovelCardItems[existing].Identity != book.SourceIdentity) existing++;
                if (existing == NovelCardItems.Count) NovelCardItems.Insert(index, new(book));
                else
                {
                    if (existing != index) NovelCardItems.Move(existing, index);
                    NovelCardItems[index].Update(book);
                }
            }
            while (NovelCardItems.Count > incoming.Count) NovelCardItems.RemoveAt(NovelCardItems.Count - 1);
        }
        NovelState.Text = module.Search.Status;
        NovelMoreButton.IsEnabled = module.Search.CanLoadMore;
        NovelCancelButton.IsEnabled = module.Search.Loading;
    }

    private void NovelCard_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: NovelSearchCardItem item } && page.Novel is { } module)
            module.RunUi(() => page.OpenNovelAsync(item.Book));
    }

    private void NovelMore_Click(object sender, RoutedEventArgs e) => _ = page.LoadMoreNovelAsync();
    private void NovelCancel_Click(object sender, RoutedEventArgs e) => page.Novel?.Search.Cancel();

    private async void Tab_Click(object sender, RoutedEventArgs e)
    {
        try { if (sender is Microsoft.UI.Xaml.Controls.Primitives.ButtonBase { Tag: string tab }) await page.OpenTabAsync(tab); }
        catch (OperationCanceledException) { }
        catch (Exception) { page.ReportNavigationError(); }
    }

    private void RawList_Click(object sender, RoutedEventArgs e) => page.RawListMode = RawListToggle.IsChecked == true;
    private async void More_Click(object sender, RoutedEventArgs e) => await page.LoadMoreAsync();
    private async void Card_Activated(object? sender, FilmCardActivatedEventArgs e) => await page.OpenCardAsync(e.Item);
}
