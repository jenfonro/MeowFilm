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

    private int novelColumns = 1;
    private readonly HashSet<GridViewItem> animatedNovelContainers = [];
    private Dictionary<string, int> lastNovelIndexById = new(StringComparer.Ordinal);
    private bool novelReorderPending;
    private int filmColumns = 1;
    private bool filmLoadingMore, novelLoadingMore, suppressFilmSentinel, suppressNovelSentinel;
    private static readonly Vector2 FilmReorderEasingControlPoint1 = new(0.2f, 0f);
    private static readonly Vector2 FilmReorderEasingControlPoint2 = new(0f, 1f);
    private readonly HashSet<GridViewItem> animatedFilmContainers = [];
    private Dictionary<string, int> lastFilmIndexById = new(StringComparer.Ordinal);
    private ObservableCollection<FilmSearchCardItem>? observedFilmCards;
    private bool filmReorderPending;
    internal ScrollViewer? FilmScroll => FilmItems.ScrollHost;
    internal ScrollViewer? NovelScroll => NovelBooks.ScrollHost;
    internal MusicSearchResultsView? MusicResultsView => MusicHost.Content as MusicSearchResultsView;

    internal SearchResultsView(SearchResultsPage page)
    {
        this.page = page;
        InitializeComponent();

        ArtworkItemsScope.SetItemKeySelector(NovelBooks, item => ((NovelSearchDisplay)item).DisplayKey);
        ArtworkItemsScope.SetItemResourcesSelector(NovelBooks, item => ((NovelSearchDisplay)item).ArtworkResources);
        NovelBooks.BeforeMeasureWidth = ApplyNovelCardMetrics;
        MeowFilm.Desktop.Artwork.ArtworkItemsScope.SetItemKeySelector(FilmItems, item => ((FilmSearchCardItem)item).Id);
        MeowFilm.Desktop.Artwork.ArtworkItemsScope.SetItemResourcesSelector(FilmItems,
            item => ((ICatalogCardDisplay)item).ArtworkResources);
        Loaded += (_, _) =>
        {
            page.PropertyChanged -= PageChanged;
            page.PropertyChanged += PageChanged;
            AttachFilmCards();
            FilmItems.BeforeMeasureWidth = ApplyFilmCardMetrics;
            page.NovelCards.CollectionChanged += NovelCards_CollectionChanged;
            SnapshotNovelIndices();
            if (page.Novel is not null) PublishNovel();
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            page.PropertyChanged -= PageChanged;
            page.NovelCards.CollectionChanged -= NovelCards_CollectionChanged;
            ClearNovelAnimations();
            lastNovelIndexById.Clear();
            if (observedFilmCards is not null) observedFilmCards.CollectionChanged -= FilmCards_CollectionChanged;
            observedFilmCards = null;
            FilmItems.LayoutUpdated -= OnFilmReorderLayoutUpdated;
            filmReorderPending = false;
            ResetAllAnimatedFilmContainers();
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
        FilmItems.LayoutUpdated -= RestoreFilmScrollAfterLayout;
        FilmItems.LayoutUpdated += RestoreFilmScrollAfterLayout;
        pendingFilmScrollOffset = offset;
    }

    internal void RestoreNovelScroll(double offset)
    {
        NovelBooks.LayoutUpdated -= RestoreNovelScrollAfterLayout;
        NovelBooks.LayoutUpdated += RestoreNovelScrollAfterLayout;
        pendingNovelScrollOffset = offset;
    }

    private double? pendingFilmScrollOffset, pendingNovelScrollOffset;

    private void RestoreFilmScrollAfterLayout(object? sender, object e)
    {
        FilmItems.LayoutUpdated -= RestoreFilmScrollAfterLayout;
        if (pendingFilmScrollOffset is not { } offset) return;
        pendingFilmScrollOffset = null;
        if (FilmScroll is not { } scroll || Math.Abs(scroll.VerticalOffset - offset) < .5) return;
        SuppressFilmSentinelUntilLayout();
        scroll.ChangeView(null, offset, null, true);
    }

    private void RestoreNovelScrollAfterLayout(object? sender, object e)
    {
        NovelBooks.LayoutUpdated -= RestoreNovelScrollAfterLayout;
        if (pendingNovelScrollOffset is not { } offset) return;
        pendingNovelScrollOffset = null;
        if (NovelScroll is not { } scroll || Math.Abs(scroll.VerticalOffset - offset) < .5) return;
        SuppressNovelSentinelUntilLayout();
        scroll.ChangeView(null, offset, null, true);
    }

    private void ApplyNovelCardMetrics(double availableWidth)
    {
        if (NovelBooks.ItemsPanelRoot is not ItemsWrapGrid panel) return;
        double scale = XamlRoot?.RasterizationScale ?? 1d;
        var metrics = CatalogCardMetrics.Portrait;
        double gap = metrics.CardGap;
        var (columns, rawPitch) = Shelf.MeasureCards(Math.Min(1490d, Math.Max(0d, availableWidth - 80d)), metrics.MinimumCardWidth, metrics.MaximumCardWidth, gap);
        rawPitch = Math.Min(rawPitch, metrics.MaximumCardWidth + gap);
        double pitch = Math.Floor(rawPitch * scale) / scale;
        double height = CatalogCard.MeasureHeight(Math.Max(0, pitch - gap), true, scale, NovelBooks.UseLayoutRounding) + gap;
        double outerPadding = Math.Max(40d, Math.Floor((availableWidth - columns * pitch + gap) / 2d));
        NovelBooks.Padding = new Thickness(outerPadding, 0, outerPadding, 16);
        if (novelColumns != columns || panel.ItemWidth != pitch || panel.ItemHeight != height)
        {
            novelColumns = columns;
            ClearNovelAnimations();
            SnapshotNovelIndices();
        }
        if (panel.ItemWidth != pitch) panel.ItemWidth = pitch;
        if (panel.ItemHeight != height) panel.ItemHeight = height;
    }

    private void ApplyFilmCardMetrics(double availableWidth)
    {
        if (FilmItems.ItemsPanelRoot is not ItemsWrapGrid panel) return;
        double scale = XamlRoot?.RasterizationScale ?? 1d;
        var metrics = CatalogCardMetrics.Portrait;
        double gap = metrics.CardGap;
        double contentWidth = Math.Min(1490d, Math.Max(0d, availableWidth - 80d));
        var (columns, rawPitch) = Shelf.MeasureCards(contentWidth, metrics.MinimumCardWidth, metrics.MaximumCardWidth, gap);
        rawPitch = Math.Min(rawPitch, metrics.MaximumCardWidth + gap);
        double pitch = Math.Floor(rawPitch * scale) / scale;
        double width = Math.Max(0, pitch - gap);
        double height = CatalogCard.MeasureHeight(width, includeSubtitle: true, scale, FilmItems.UseLayoutRounding) + gap;
        double outerPadding = Math.Max(40d, Math.Floor((availableWidth - columns * pitch + gap) / 2d));
        FilmItems.Padding = new Thickness(outerPadding, 0, outerPadding, 24);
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
        if (FilmItems.ItemsPanelRoot is ItemsWrapGrid panel && filmColumns > 0 && FilmScroll is { } scroll)
        {
            var cards = page.Cards;
            var previous = lastFilmIndexById;
            int firstVisible = Math.Max(0, (int)Math.Floor(scroll.VerticalOffset / panel.ItemHeight) * filmColumns);
            int lastVisible = Math.Min(cards.Count - 1, (int)Math.Ceiling((scroll.VerticalOffset + scroll.ViewportHeight) / panel.ItemHeight) * filmColumns - 1);
            for (int index = firstVisible; index <= lastVisible; index++)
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
                var easing = visual.Compositor.CreateCubicBezierEasingFunction(FilmReorderEasingControlPoint1, FilmReorderEasingControlPoint2);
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

    private void SnapshotNovelIndices()
    {
        var next = new Dictionary<string, int>(StringComparer.Ordinal);
        for (int index = 0; index < page.NovelCards.Count; index++)
            next[page.NovelCards[index].DisplayKey] = index;
        lastNovelIndexById = next;
    }

    private void ClearNovelAnimations()
    {
        NovelBooks.LayoutUpdated -= OnNovelReorderLayoutUpdated;
        novelReorderPending = false;
        foreach (var container in animatedNovelContainers)
            ResetNovelTranslation(container);
        animatedNovelContainers.Clear();
    }

    private void ResetAnimatedNovelContainer(GridViewItem container)
    {
        if (animatedNovelContainers.Remove(container)) ResetNovelTranslation(container);
    }

    private static void ResetNovelTranslation(GridViewItem container)
    {
        var visual = ElementCompositionPreview.GetElementVisual(container);
        visual.StopAnimation("Translation");
        visual.Properties.InsertVector3("Translation", Vector3.Zero);
    }

    private void NovelCards_CollectionChanged(object? sender, NotifyCollectionChangedEventArgs args)
    {
        if (!IsLoaded || NovelBody.Visibility != Visibility.Visible || !DesktopVisual.CanAnimate(NovelBooks) ||
            lastNovelIndexById.Count == 0 || novelColumns <= 0 ||
            NovelBooks.ItemsPanelRoot is not ItemsWrapGrid { ItemWidth: > 0, ItemHeight: > 0 })
        {
            SnapshotNovelIndices();
            return;
        }
        if (novelReorderPending) return;
        novelReorderPending = true;
        NovelBooks.LayoutUpdated += OnNovelReorderLayoutUpdated;
    }

    private void OnNovelReorderLayoutUpdated(object? sender, object e)
    {
        NovelBooks.LayoutUpdated -= OnNovelReorderLayoutUpdated;
        novelReorderPending = false;
        if (NovelBooks.ItemsPanelRoot is ItemsWrapGrid panel && novelColumns > 0 && NovelScroll is { } scroll)
        {
            var cards = page.NovelCards;
            var previous = lastNovelIndexById;
            int firstVisible = Math.Max(0, (int)Math.Floor(scroll.VerticalOffset / panel.ItemHeight) * novelColumns);
            int lastVisible = Math.Min(cards.Count - 1, (int)Math.Ceiling((scroll.VerticalOffset + scroll.ViewportHeight) / panel.ItemHeight) * novelColumns - 1);
            for (int index = firstVisible; index <= lastVisible; index++)
            {
                string id = cards[index].DisplayKey;
                if (!previous.TryGetValue(id, out int oldIndex) || oldIndex == index) continue;
                if (NovelBooks.ContainerFromIndex(index) is not GridViewItem container) continue;
                float dx = (oldIndex % novelColumns - index % novelColumns) * (float)panel.ItemWidth;
                float dy = (oldIndex / novelColumns - index / novelColumns) * (float)panel.ItemHeight;
                if (Math.Abs(dx) < .5 && Math.Abs(dy) < .5) continue;
                ElementCompositionPreview.SetIsTranslationEnabled(container, true);
                var visual = ElementCompositionPreview.GetElementVisual(container);
                visual.StopAnimation("Translation");
                visual.Properties.InsertVector3("Translation", Vector3.Zero);
                var animation = visual.Compositor.CreateVector3KeyFrameAnimation();
                animation.Duration = TimeSpan.FromMilliseconds(260);
                var easing = visual.Compositor.CreateCubicBezierEasingFunction(FilmReorderEasingControlPoint1, FilmReorderEasingControlPoint2);
                animation.InsertKeyFrame(0f, new Vector3(dx, dy, 0f));
                animation.InsertKeyFrame(1f, Vector3.Zero, easing);
                visual.StartAnimation("Translation", animation);
                animatedNovelContainers.Add(container);
            }
        }
        SnapshotNovelIndices();
    }

    private void NovelBooks_ContainerContentChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.InRecycleQueue && args.ItemContainer is GridViewItem container)
            ResetAnimatedNovelContainer(container);
    }

    internal void Present()
    {
        bool film = page.SelectedTab == "film";
        bool novel = page.SelectedTab == "novel";
        if (film || novel) page.Music.Search.Deactivate();
        else page.Music.Search.Activate();
        if (!film && !novel && MusicHost.Content is null)
            MusicHost.Content = new MusicSearchResultsView(page.Music.Search, page.Music.Library, page.Music.Playback, page.Music.AnimateQueueAdd);
        MusicHost.Visibility = film || novel ? Visibility.Collapsed : Visibility.Visible;
        FilmBody.Visibility = film ? Visibility.Visible : Visibility.Collapsed;
        FilmTools.Visibility = film || novel ? Visibility.Visible : Visibility.Collapsed;
        if (!novel && NovelBody.Visibility == Visibility.Visible) ClearNovelAnimations();
        NovelBody.Visibility = novel ? Visibility.Visible : Visibility.Collapsed;
        if (page.Novel is { } module)
        {
            if (novel) { PublishNovel(); }

        }
        HeaderChanged?.Invoke(this, EventArgs.Empty);
    }

    internal void PublishNovel()
    {
        if (page.SelectedTab != "novel" || page.Novel is not { } module) return;
        var display = page.NovelCards;
        NovelState.Text = page.NovelStatus;
        NovelState.Visibility = display.Count == 0 && page.NovelStatus.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        NovelLoadingRing.Visibility = display.Count == 0 && page.NovelLoading ? Visibility.Visible : Visibility.Collapsed;
        NovelLoadingRing.IsActive = display.Count == 0 && page.NovelLoading;
    }
    private async void NovelCard_Activated(object? sender, CatalogCardActivatedEventArgs e)
    {
        if (e.Item is NovelSearchDisplay card) await page.OpenNovelAsync(card);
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
        if (page.NovelCards.Count == 0 || page.NovelConsumer?.CanLoadMore != true) return;
        novelLoadingMore = true;
        try { await page.LoadMoreNovelAsync(); }
        finally { novelLoadingMore = false; }
    }
    private async void Card_Activated(object? sender, CatalogCardActivatedEventArgs e)
    {
        if (e.Item is IFilmCardDisplay film) await page.OpenCardAsync(film.ToCard());
    }
}
