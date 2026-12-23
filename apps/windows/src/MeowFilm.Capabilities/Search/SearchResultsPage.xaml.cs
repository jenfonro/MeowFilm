using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.ComponentModel;
using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;

namespace MeowFilm.Capabilities;

public partial class SearchResultsView : UserControl, IDesktopHeaderSource
{
    private readonly SearchResultsPage page;
    public SearchResultsPage Page => page;

    private int filmColumns = 1;
    private bool novelBooksDirty = true, novelStatesDirty = true;
    private bool filmLoadingMore, novelLoadingMore, suppressFilmSentinel, suppressNovelSentinel;
    private readonly HashSet<GridViewItem> animatedFilmContainers = [];
    private Dictionary<string, int> lastFilmIndexById = new(StringComparer.Ordinal);
    private ObservableCollection<FilmSearchCardItem>? observedFilmCards;
    private bool filmReorderPending;
    internal ScrollViewer? FilmScroll => FilmItems.ScrollHost;
    internal ScrollViewer? NovelScroll => NovelBooks.ScrollHost;

    internal SearchResultsView(SearchResultsPage page)
    {
        this.page = page;
        InitializeComponent();
        var musicResults = new MusicSearchResultsView(page.Music.Search, page.Music.Library, page.Music.Playback);
        MusicHost.Content = musicResults;

        ArtworkItemsScope.SetItemKeySelector(NovelBooks, item => ((NovelSearchDisplay)item).DisplayKey);
        ArtworkItemsScope.SetItemResourcesSelector(NovelBooks, item => ((NovelSearchDisplay)item).ArtworkResources);
        NovelBooks.BeforeMeasureWidth = ApplyNovelCardMetrics;
        MeowFilm.Desktop.Artwork.ArtworkItemsScope.SetItemKeySelector(FilmItems, item => ((FilmSearchCardItem)item).Id);
        MeowFilm.Desktop.Artwork.ArtworkItemsScope.SetItemResourcesSelector(FilmItems,
            item => MeowFilm.Desktop.Artwork.ArtworkItemResource.Cover(((FilmSearchCardItem)item).Poster, ((FilmSearchCardItem)item).Id));
        Loaded += (_, _) =>
        {
            page.PropertyChanged -= PageChanged;
            page.PropertyChanged += PageChanged;
            AttachFilmCards();
            FilmItems.BeforeMeasureWidth = ApplyFilmCardMetrics;
            if (page.Novel is { } module)
            {

                novelBooksDirty = novelStatesDirty = true;
                PublishNovel();
            }
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            page.PropertyChanged -= PageChanged;
            if (observedFilmCards is not null) observedFilmCards.CollectionChanged -= FilmCards_CollectionChanged;
            observedFilmCards = null;
            FilmItems.LayoutUpdated -= OnFilmReorderLayoutUpdated;
            filmReorderPending = false;
            ResetAllAnimatedFilmContainers();
            if (page.Novel is { } module)
            {

            }
            novelBooksDirty = novelStatesDirty = true;
        };
    }

    private void PageChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(SearchResultsPage.Error))
            NoticeOutlet.Post(this, page.Error, page);
        if (e.PropertyName == nameof(SearchResultsPage.Cards) && IsLoaded) AttachFilmCards();
    }

    internal void RestoreFilmScroll(double offset)
    {
        if (FilmScroll is not { } scroll || Math.Abs(scroll.VerticalOffset - offset) < .5) return;
        SuppressFilmSentinelUntilLayout();
        scroll.ChangeView(null, offset, null, true);
    }

    internal void RestoreNovelScroll(double offset)
    {
        if (NovelScroll is not { } scroll || Math.Abs(scroll.VerticalOffset - offset) < .5) return;
        SuppressNovelSentinelUntilLayout();
        scroll.ChangeView(null, offset, null, true);
    }

    private void ApplyNovelCardMetrics(double availableWidth)
    {
        if (NovelBooks.ItemsPanelRoot is not ItemsWrapGrid panel) return;
        double scale = XamlRoot?.RasterizationScale ?? 1d;
        var metrics = CatalogCardMetrics.Film;
        double gap = metrics.CardGap;
        var (columns, rawPitch) = Shelf.MeasureCards(Math.Min(1490d, Math.Max(0d, availableWidth - 80d)), metrics.MinimumCardWidth, metrics.MaximumCardWidth, gap);
        rawPitch = Math.Min(rawPitch, metrics.MaximumCardWidth + gap);
        double pitch = Math.Floor(rawPitch * scale) / scale;
        double height = FilmCard.MeasureHeight(Math.Max(0, pitch - gap), true, scale, NovelBooks.UseLayoutRounding) + gap;
        if (panel.ItemWidth != pitch) panel.ItemWidth = pitch;
        if (panel.ItemHeight != height) panel.ItemHeight = height;
    }

    private void ApplyFilmCardMetrics(double availableWidth)
    {
        if (FilmItems.ItemsPanelRoot is not ItemsWrapGrid panel) return;
        double scale = XamlRoot?.RasterizationScale ?? 1d;
        var metrics = CatalogCardMetrics.Film;
        double gap = metrics.CardGap;
        double contentWidth = Math.Min(1490d, Math.Max(0d, availableWidth - 80d));
        var (columns, rawPitch) = Shelf.MeasureCards(contentWidth, metrics.MinimumCardWidth, metrics.MaximumCardWidth, gap);
        rawPitch = Math.Min(rawPitch, metrics.MaximumCardWidth + gap);
        double pitch = Math.Floor(rawPitch * scale) / scale;
        double width = Math.Max(0, pitch - gap);
        double height = FilmCard.MeasureHeight(width, includeSubtitle: true, scale, FilmItems.UseLayoutRounding) + gap;
        if (panel.ItemWidth == pitch && panel.ItemHeight == height && filmColumns == columns) return;
        bool columnsChanged = filmColumns != columns;

        bool hadMetrics = double.IsFinite(panel.ItemHeight) && panel.ItemHeight > 0 && filmColumns > 0;
        var scroll = FilmScroll;
        double row = hadMetrics && scroll is not null ? scroll.VerticalOffset / panel.ItemHeight : 0;
        int anchor = (int)Math.Floor(row) * filmColumns;
        bool atEnd = hadMetrics && scroll is not null && scroll.VerticalOffset > 0 &&
            Math.Abs(scroll.ScrollableHeight - scroll.VerticalOffset) < .5;

        if (panel.ItemWidth != pitch) panel.ItemWidth = pitch;
        if (panel.ItemHeight != height) panel.ItemHeight = height;
        filmColumns = columns;
        ResetFilmOrderTracking();

        if (columnsChanged && hadMetrics && scroll is { VerticalOffset: > 0 })
        {
            double offset = atEnd ? scroll.ScrollableHeight : (anchor / columns + row - Math.Floor(row)) * height;
            scroll.ChangeView(null, offset, null, true);
        }
    }

    public DesktopHeaderContribution Header => new("") { SearchTargetId = page.SelectedTab == "overview" ? null : page.SelectedTarget, SearchContextId = page.SelectedTab };
    public event EventHandler? HeaderChanged;

    private void AttachFilmCards()
    {
        var cards = page.Cards;
        if (ReferenceEquals(observedFilmCards, cards)) return;
        if (observedFilmCards is not null) observedFilmCards.CollectionChanged -= FilmCards_CollectionChanged;
        observedFilmCards = cards;
        cards.CollectionChanged += FilmCards_CollectionChanged;
        ResetFilmOrderTracking();
    }

    private void ResetFilmOrderTracking()
    {
        if (filmReorderPending || animatedFilmContainers.Count > 0)
        {
            FilmItems.LayoutUpdated -= OnFilmReorderLayoutUpdated;
            filmReorderPending = false;
            ResetAllAnimatedFilmContainers();
        }
        SnapshotFilmIndices();
    }

    private void SnapshotFilmIndices()
    {
        var next = new Dictionary<string, int>(StringComparer.Ordinal);
        for (int index = 0; index < page.Cards.Count; index++)
            next[page.Cards[index].Id] = index;
        lastFilmIndexById = next;
    }

    private void ResetAnimatedFilmContainer(GridViewItem container)
    {
        if (!animatedFilmContainers.Remove(container)) return;
        var visual = ElementCompositionPreview.GetElementVisual(container);
        visual.StopAnimation("Translation");
        visual.Properties.InsertVector3("Translation", Vector3.Zero);
    }

    private void ResetAllAnimatedFilmContainers()
    {
        foreach (var container in animatedFilmContainers)
        {
            var visual = ElementCompositionPreview.GetElementVisual(container);
            visual.StopAnimation("Translation");
            visual.Properties.InsertVector3("Translation", Vector3.Zero);
        }
        animatedFilmContainers.Clear();
    }

    private void FilmCards_CollectionChanged(object? sender, NotifyCollectionChangedEventArgs args)
    {
        if (!IsLoaded || FilmBody.Visibility != Visibility.Visible || !DesktopVisual.CanAnimate(FilmItems) ||
            lastFilmIndexById.Count == 0 || filmColumns <= 0 ||
            FilmItems.ItemsPanelRoot is not ItemsWrapGrid { ItemWidth: > 0, ItemHeight: > 0 })
        {
            SnapshotFilmIndices();
            return;
        }
        if (filmReorderPending) return;
        filmReorderPending = true;
        FilmItems.LayoutUpdated += OnFilmReorderLayoutUpdated;
    }

    private void OnFilmReorderLayoutUpdated(object? sender, object e)
    {
        FilmItems.LayoutUpdated -= OnFilmReorderLayoutUpdated;
        filmReorderPending = false;
        if (FilmItems.ItemsPanelRoot is ItemsWrapGrid panel && filmColumns > 0)
        {
            var cards = page.Cards;
            var previous = lastFilmIndexById;
            for (int index = 0; index < cards.Count; index++)
            {
                string id = cards[index].Id;
                if (!previous.TryGetValue(id, out int oldIndex) || oldIndex == index) continue;
                if (FilmItems.ContainerFromIndex(index) is not GridViewItem container) continue;
                float dx = (oldIndex % filmColumns - index % filmColumns) * (float)panel.ItemWidth;
                float dy = (oldIndex / filmColumns - index / filmColumns) * (float)panel.ItemHeight;
                if (Math.Abs(dx) < .5 && Math.Abs(dy) < .5) continue;
                ElementCompositionPreview.SetIsTranslationEnabled(container, true);
                var visual = ElementCompositionPreview.GetElementVisual(container);
                visual.StopAnimation("Translation");
                visual.Properties.InsertVector3("Translation", Vector3.Zero);
                var animation = visual.Compositor.CreateVector3KeyFrameAnimation();
                animation.Duration = TimeSpan.FromMilliseconds(260);
                var easing = visual.Compositor.CreateCubicBezierEasingFunction(new Vector2(0.2f, 0f), new Vector2(0f, 1f));
                animation.InsertKeyFrame(0f, new Vector3(dx, dy, 0f));
                animation.InsertKeyFrame(1f, Vector3.Zero, easing);
                visual.StartAnimation("Translation", animation);
                animatedFilmContainers.Add(container);
            }
        }
        SnapshotFilmIndices();
    }

    private void FilmItems_ContainerContentChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.InRecycleQueue && args.ItemContainer is GridViewItem container)
            ResetAnimatedFilmContainer(container);
    }

    internal void Present()
    {
        bool film = page.SelectedTab == "film";
        bool novel = page.SelectedTab == "novel";
        if (film || novel) page.Music.Search.Deactivate();
        else page.Music.Search.Activate();
        MusicHost.Visibility = film || novel ? Visibility.Collapsed : Visibility.Visible;
        FilmBody.Visibility = film ? Visibility.Visible : Visibility.Collapsed;
        FilmTools.Visibility = film || novel ? Visibility.Visible : Visibility.Collapsed;
        NovelBody.Visibility = novel ? Visibility.Visible : Visibility.Collapsed;
        if (page.Novel is { } module)
        {
            if (novel) { module.SearchWebOwner = this; PublishNovel(); }
            else if (ReferenceEquals(module.SearchWebOwner, this)) module.SearchWebOwner = null;
        }
        HeaderChanged?.Invoke(this, EventArgs.Empty);
    }

    internal void PublishNovel()
    {
        if (page.SelectedTab != "novel" || page.Novel is not { } module) return;
        var display = module.Search.Cards;
        NovelState.Text = module.Search.Status;
        NovelState.Visibility = display.Count == 0 && !module.Search.Loading ? Visibility.Visible : Visibility.Collapsed;
        NovelLoadingRing.Visibility = display.Count == 0 && module.Search.Loading ? Visibility.Visible : Visibility.Collapsed;
        NovelLoadingRing.IsActive = display.Count == 0 && module.Search.Loading;
    }
    private void NovelCard_Activated(object? sender, CatalogCardActivatedEventArgs e)
    {
        if (e.Item is NovelSearchDisplay card) page.OpenNovelAsync(card);
    }

    private async void Tab_Click(object sender, RoutedEventArgs e)
    {
        try { if (sender is Microsoft.UI.Xaml.Controls.Primitives.ButtonBase { Tag: string tab }) await page.OpenTabAsync(tab); }
        catch (OperationCanceledException) { }
        catch (Exception) { page.ReportNavigationError(); }
    }

    private void RawList_Click(object sender, RoutedEventArgs e)
    {
        SuppressFilmSentinelUntilLayout();
        SuppressNovelSentinelUntilLayout();
        page.RawListMode = RawListToggle.IsChecked == true;
    }
    private void SuppressFilmSentinelUntilLayout()
    {
        suppressFilmSentinel = true;
        FilmItems.LayoutUpdated -= ReleaseFilmSentinelSuppression;
        FilmItems.LayoutUpdated += ReleaseFilmSentinelSuppression;
    }
    private void ReleaseFilmSentinelSuppression(object? sender, object e)
    {
        FilmItems.LayoutUpdated -= ReleaseFilmSentinelSuppression;
        suppressFilmSentinel = false;
    }
    private void SuppressNovelSentinelUntilLayout()
    {
        suppressNovelSentinel = true;
        NovelBooks.LayoutUpdated -= ReleaseNovelSentinelSuppression;
        NovelBooks.LayoutUpdated += ReleaseNovelSentinelSuppression;
    }
    private void ReleaseNovelSentinelSuppression(object? sender, object e)
    {
        NovelBooks.LayoutUpdated -= ReleaseNovelSentinelSuppression;
        suppressNovelSentinel = false;
    }
    private async void FilmSentinel_EffectiveViewportChanged(FrameworkElement sender, EffectiveViewportChangedEventArgs args)
    {
        var visible = args.EffectiveViewport;
        visible.Intersect(new Windows.Foundation.Rect(0, 0, sender.ActualWidth, sender.ActualHeight));
        if (filmLoadingMore || suppressFilmSentinel || !IsLoaded || visible.IsEmpty || visible.Width <= 0 || visible.Height <= 0) return;
        if (FilmScroll is not { ScrollableHeight: > 0 } scroll || scroll.VerticalOffset < scroll.ScrollableHeight - 240) return;
        if (page.Cards.Count == 0 || !page.CanLoadMore) return;
        filmLoadingMore = true;
        try { await page.LoadMoreAsync(); }
        finally { filmLoadingMore = false; }
    }
    private async void NovelSentinel_EffectiveViewportChanged(FrameworkElement sender, EffectiveViewportChangedEventArgs args)
    {
        var visible = args.EffectiveViewport;
        visible.Intersect(new Windows.Foundation.Rect(0, 0, sender.ActualWidth, sender.ActualHeight));
        if (novelLoadingMore || suppressNovelSentinel || !IsLoaded || visible.IsEmpty || visible.Width <= 0 || visible.Height <= 0) return;
        if (NovelScroll is not { ScrollableHeight: > 0 } scroll || scroll.VerticalOffset < scroll.ScrollableHeight - 240) return;
        if (page.NovelCards.Count == 0 || page.Novel?.Search.CanLoadMore != true) return;
        novelLoadingMore = true;
        try { await page.LoadMoreNovelAsync(); }
        finally { novelLoadingMore = false; }
    }
    private async void Card_Activated(object? sender, FilmCardActivatedEventArgs e) => await page.OpenCardAsync(e.Item);
}
