using System.Collections;
using System.Collections.Specialized;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Windows.Foundation;
using Windows.System;
using MeowFilm.Desktop;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities;

public sealed class ShelfListView : ListView
{
    internal ScrollViewer? ScrollHost { get; private set; }
    internal event Action<ScrollViewer?>? ScrollHostChanged;
    protected override void OnApplyTemplate()
    {
        base.OnApplyTemplate();
        ScrollHost = GetTemplateChild("ScrollViewer") as ScrollViewer;
        ScrollHostChanged?.Invoke(ScrollHost);
    }
}

// Native item panels recycle horizontal columns; the shelf owns only page offsets.
public partial class Shelf : UserControl
{
    public static readonly DependencyProperty CardTemplateProperty = DependencyProperty.Register(nameof(CardTemplate), typeof(DataTemplate), typeof(Shelf), new PropertyMetadata(null));
    public static readonly DependencyProperty ItemsSourceProperty = DependencyProperty.Register(nameof(ItemsSource), typeof(IEnumerable), typeof(Shelf), new PropertyMetadata(null, Changed));
    public static readonly DependencyProperty CardWidthProperty = DependencyProperty.Register(nameof(CardWidth), typeof(double), typeof(Shelf), new PropertyMetadata(168d));
    public static readonly DependencyProperty MinimumCardWidthProperty = DependencyProperty.Register(nameof(MinimumCardWidth), typeof(double), typeof(Shelf), new PropertyMetadata(150d, Changed));
    public static readonly DependencyProperty HorizontalOffsetProperty = DependencyProperty.Register(nameof(HorizontalOffset), typeof(double), typeof(Shelf), new PropertyMetadata(0d, Changed));
    public static readonly DependencyProperty IsBannerProperty = DependencyProperty.Register(nameof(IsBanner), typeof(bool), typeof(Shelf), new PropertyMetadata(false, Changed));
    public static readonly DependencyProperty ImageAspectRatioProperty = DependencyProperty.Register(nameof(ImageAspectRatio), typeof(double), typeof(Shelf), new PropertyMetadata(0d, Changed));
    public static readonly DependencyProperty MaximumCardWidthProperty = DependencyProperty.Register(nameof(MaximumCardWidth), typeof(double), typeof(Shelf), new PropertyMetadata(double.PositiveInfinity, Changed));
    public static readonly DependencyProperty CardGapProperty = DependencyProperty.Register(nameof(CardGap), typeof(double), typeof(Shelf), new PropertyMetadata(16d, Changed));

    public DataTemplate? CardTemplate { get => (DataTemplate?)GetValue(CardTemplateProperty); set => SetValue(CardTemplateProperty, value); }
    public IEnumerable? ItemsSource { get => (IEnumerable?)GetValue(ItemsSourceProperty); set => SetValue(ItemsSourceProperty, value); }
    public double CardWidth { get => (double)GetValue(CardWidthProperty); private set => SetValue(CardWidthProperty, value); }
    public double MinimumCardWidth { get => (double)GetValue(MinimumCardWidthProperty); set => SetValue(MinimumCardWidthProperty, value); }
    public double HorizontalOffset { get => (double)GetValue(HorizontalOffsetProperty); set => SetValue(HorizontalOffsetProperty, value); }
    public bool IsBanner { get => (bool)GetValue(IsBannerProperty); set => SetValue(IsBannerProperty, value); }
    public double ImageAspectRatio { get => (double)GetValue(ImageAspectRatioProperty); set => SetValue(ImageAspectRatioProperty, value); }
    public double MaximumCardWidth { get => (double)GetValue(MaximumCardWidthProperty); set => SetValue(MaximumCardWidthProperty, value); }
    public double CardGap { get => (double)GetValue(CardGapProperty); set => SetValue(CardGapProperty, value); }
    public event EventHandler<double>? HorizontalOffsetCommitted;
    public event EventHandler? NearEndReached;

    private int rowsPerColumn = 1;
    public int RowsPerColumn
    {
        get => rowsPerColumn;
        set
        {
            if (value is not (1 or 3)) throw new ArgumentOutOfRangeException(nameof(value));
            if (IsLoaded) throw new InvalidOperationException("Shelf rows must be selected before mounting.");
            if (rowsPerColumn == value) return;
            rowsPerColumn = value;
            if (value == 3)
            {
                ItemsHost.ItemsPanel = (ItemsPanelTemplate)Resources["ThreeRowPanel"];
                UpdateThreeRowHeight();
            }
            else
            {
                ItemsHost.ItemsPanel = (ItemsPanelTemplate)Resources["SingleRowPanel"];
                ItemsHost.ClearValue(HeightProperty);
            }
        }
    }

    private int ColumnCount => (ItemsHost.Items.Count + RowsPerColumn - 1) / RowsPerColumn;
    private ScrollViewer? rail;
    private IDisposable? visibilityObservation;
    private int visibleCards = 1;
    private bool committing, restoring;
    private INotifyCollectionChanged? observedItems;
    private double? targetOffset;
    private DesktopWindow? deactivatedWindow;
    private uint? pointerId;
    private Point pointerOrigin;
    private double dragOffset;
    private bool dragging;
    private bool shelfHovered, arrowHovered, arrowFocused;
    private object? pendingScrollTarget;
    private string? pendingScrollTargetId;
    private ScrollViewer? pendingScrollHost;
    private long pendingScrollWidthToken;
    private bool pendingScrollAnimate = true;
    private bool hasMeasuredWidth;
    private double nearEndOffset = double.NegativeInfinity;
    private const double ArrowButtonSize = 40;
    internal ScrollViewer? ScrollHost => rail;

    internal void SetArtworkItemKeySelector(Func<object, object> selector) =>
        MeowFilm.Desktop.Artwork.ArtworkItemsScope.SetItemKeySelector(ItemsHost, selector);
    internal void SetArtworkItemResourcesSelector(Func<object, IEnumerable<MeowFilm.Desktop.Artwork.ArtworkItemResource>> selector) =>
        MeowFilm.Desktop.Artwork.ArtworkItemsScope.SetItemResourcesSelector(ItemsHost, selector);

    internal double MaximumOffset => Math.Max(0, (ColumnCount - visibleCards) * CardWidth);
    internal double PresentedOffset => rail?.HorizontalOffset ?? 0;
    internal bool IsSettled { get; private set; } = true;

    private void SetSettled(bool settled)
    {
        IsSettled = settled;
        if (!settled && deactivatedWindow is null && DesktopWindow.GetWindow(this) is { } w) { deactivatedWindow = w; w.Deactivated += Deactivated; }
        else if (settled && deactivatedWindow is { } old) { deactivatedWindow = null; old.Deactivated -= Deactivated; }
    }

    public Shelf()
    {
        InitializeComponent();
        ItemsHost.ScrollHostChanged += AttachRail;
        Loaded += (_, _) =>
        {
            visibilityObservation ??= DesktopVisual.ObserveVisibility(this, OnVisibilityChanged);
            ObserveItemsSource();
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            OnVisibilityChanged(false);
            UnsubscribeItemsSource();
            visibilityObservation?.Dispose(); visibilityObservation = null;
        };
        SizeChanged += (_, e) => OnShelfSizeChanged(e);
        ItemsHost.SizeChanged += (_, _) => { if (pendingScrollTarget is not null) ApplyPendingScroll(); };
        ItemsHost.ContainerContentChanging += (_, e) => SizeCard(e.ItemContainer);
        ShelfCanvas.PointerEntered += (_, _) => SetShelfHovered(true);
        ShelfCanvas.PointerExited += (_, _) => SetShelfHovered(false);
        ShelfCanvas.SizeChanged += (_, _) => PositionArrows();
        foreach (var arrow in new[] { Previous, Next })
        {
            arrow.PointerEntered += (_, _) => SetArrowHovered(true);
            arrow.PointerExited += (_, _) => SetArrowHovered(false);
            arrow.GotFocus += (_, _) => SetArrowFocused(true);
            arrow.LostFocus += (_, _) => SetArrowFocused(false);
        }
        KeyDown += (_, e) =>
        {
            if (DesktopVisual.Modifiers != VirtualKeyModifiers.None) return;
            if (Navigate(e.Key)) e.Handled = true;
        };
        ItemsHost.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler(OnRailPressed), true);
        ItemsHost.AddHandler(UIElement.PointerMovedEvent, new PointerEventHandler(OnRailMoved), true);
        ItemsHost.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler(OnRailReleased), true);
        ItemsHost.AddHandler(UIElement.PointerCanceledEvent, new PointerEventHandler(OnRailReleased), true);
        ItemsHost.AddHandler(UIElement.PointerCaptureLostEvent, new PointerEventHandler(OnRailCaptureLost), true);
        ItemsHost.AddHandler(UIElement.PointerWheelChangedEvent, new PointerEventHandler(OnRailWheel), true);
    }

    private void AttachRail(ScrollViewer? host)
    {
        bool replaced = rail is not null && !ReferenceEquals(rail, host);
        if (replaced) ClearPendingScroll();
        UnbindPendingScrollWidth();
        if (rail is not null) rail.ViewChanged -= Scrolled;
        rail = DesktopVisual.IsVisible(this) ? host : null;
        if (rail is not null) rail.ViewChanged += Scrolled;
        UpdateLayoutMetrics();
        if (pendingScrollTarget is not null) ApplyPendingScroll();
        else Restore();
    }

    private void OnVisibilityChanged(bool visible)
    {
        if (!visible)
        {
            CancelPointerInput();
            SetSettled(true);
            CommitOffset();
            targetOffset = null;
            ClearPendingScroll();
            if (rail is not null) rail.ViewChanged -= Scrolled;
            rail = null;
            return;
        }
        if (IsLoaded) AttachRail(ItemsHost.ScrollHost);
    }

    private void OnRailPressed(object sender, PointerRoutedEventArgs e)
    {
        if (rail is null || !IsEnabled || MaximumOffset <= 0 || e.Pointer.PointerDeviceType != Microsoft.UI.Input.PointerDeviceType.Mouse) return;
        var point = e.GetCurrentPoint(ItemsHost);
        if (!point.Properties.IsLeftButtonPressed) return;
        pointerId = e.Pointer.PointerId;
        pointerOrigin = point.Position;
    }

    private void OnRailMoved(object sender, PointerRoutedEventArgs e)
    {
        if (pointerId != e.Pointer.PointerId || rail is null) return;
        var point = e.GetCurrentPoint(ItemsHost);
        if (!point.Properties.IsLeftButtonPressed) { OnRailReleased(sender, e); return; }
        double delta = point.Position.X - pointerOrigin.X;
        if (!dragging)
        {
            if (Math.Abs(delta) < 8) return;
            if (Math.Abs(delta) < Math.Abs(point.Position.Y - pointerOrigin.Y)) { pointerId = null; return; }
            // Keep normal card clicks until the horizontal drag takes over.
            if (e.OriginalSource is UIElement source && !ReferenceEquals(source, ItemsHost) &&
                source.PointerCaptures?.Any(pointer => pointer.PointerId == e.Pointer.PointerId) == true)
                source.ReleasePointerCapture(e.Pointer);
            if (!ItemsHost.CapturePointer(e.Pointer)) { pointerId = null; return; }
            dragging = true;
            dragOffset = PresentedOffset;
            targetOffset = null;
            SetSettled(false);
        }
        double next = Math.Clamp(dragOffset - delta, 0, MaximumOffset);
        if (Math.Abs(next - PresentedOffset) >= 0.5) rail.ChangeView(next, null, null, true);
        e.Handled = true;
    }

    private void OnRailReleased(object sender, PointerRoutedEventArgs e)
    {
        if (pointerId != e.Pointer.PointerId) return;
        if (!dragging) { pointerId = null; return; }
        e.Handled = true;
        CancelPointerInput();
        Snap();
    }

    private void OnRailCaptureLost(object sender, PointerRoutedEventArgs e)
    {
        if (ReferenceEquals(e.OriginalSource, ItemsHost)) OnRailReleased(sender, e);
    }

    private void CancelPointerInput()
    {
        pointerId = null;
        if (!dragging) return;
        dragging = false;
        ItemsHost.ReleasePointerCaptures();
    }

    private void OnRailWheel(object sender, PointerRoutedEventArgs e)
    {
        if (rail is null || !IsEnabled || dragging || !DesktopVisual.Modifiers.HasFlag(VirtualKeyModifiers.Shift)) return;
        int delta = e.GetCurrentPoint(this).Properties.MouseWheelDelta;
        if (delta != 0 && Page(-Math.Sign(delta))) e.Handled = true;
    }

    private static void Changed(DependencyObject owner, DependencyPropertyChangedEventArgs e)
    {
        var shelf = (Shelf)owner; if (shelf.ItemsHost is null || shelf.committing) return;
        if (e.Property == ItemsSourceProperty)
        {
            shelf.ClearPendingScroll();
            if (shelf.IsLoaded) shelf.ObserveItemsSource();
            else shelf.UnsubscribeItemsSource();
            shelf.UpdateThreeRowHeight();
        }
        shelf.UpdateLayoutMetrics();
        if (shelf.pendingScrollTarget is not null) shelf.ApplyPendingScroll();
        else shelf.Restore();
    }

    private void ObserveItemsSource()
    {
        UnsubscribeItemsSource();
        observedItems = ItemsSource as INotifyCollectionChanged;
        if (observedItems is not null) observedItems.CollectionChanged += ItemsChanged;
    }

    private void UnsubscribeItemsSource()
    {
        if (observedItems is not null) observedItems.CollectionChanged -= ItemsChanged;
        observedItems = null;
    }

    private void ItemsChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        UpdateThreeRowHeight();
        UpdateLayoutMetrics();
    }

    private void UpdateThreeRowHeight()
    {
        if (ItemsHost is null || RowsPerColumn != 3) return;
        int count = ItemsSource is ICollection collection ? collection.Count : ItemsSource?.Cast<object?>().Count() ?? 0;
        int rows = Math.Min(3, count);
        ItemsHost.Height = rows == 0 ? 0 : rows * 70 + 16;
    }

    internal (double Target, double Gap) LayoutMetrics() => IsBanner ? (260, 20) : (MinimumCardWidth, Math.Max(0, CardGap));

    internal static (int Count, double Width) MeasureCards(double width, double target, double gap, bool banner = false)
    { int count = banner ? 2 : Math.Max(1, (int)Math.Floor((width + gap) / (target + gap))); return (count, Math.Max(1, (width + gap) / count)); }

    internal static (int Count, double Width) MeasureCards(double width, double minWidth, double maxWidth, double gap, bool banner = false)
    {
        var (count, pitch) = MeasureCards(width, minWidth, gap, banner);
        if (!banner && double.IsFinite(maxWidth)) pitch = Math.Min(pitch, maxWidth + gap);
        return (count, pitch);
    }

    private bool ApplyCardMetrics(double hostWidth)
    {
        if (!IsLoaded || !DesktopVisual.IsVisible(this) || hostWidth <= 0) return false;
        var (target, gap) = LayoutMetrics();
        var (count, pitch) = MeasureCards(hostWidth, target, MaximumCardWidth, gap, IsBanner);
        if (ItemsHost.ItemsPanelRoot is ItemsWrapGrid grid) grid.ItemWidth = pitch;
        hasMeasuredWidth = true;
        if (count == visibleCards && Math.Abs(pitch - CardWidth) <= 0.01) return false;
        visibleCards = count; CardWidth = pitch;
        for (int i = 0; i < ItemsHost.Items.Count; i++) if (ItemsHost.ContainerFromIndex(i) is ListViewItem item) SizeCard(item);
        return true;
    }

    private void OnShelfSizeChanged(SizeChangedEventArgs e)
    {
        if (!IsLoaded || !DesktopVisual.IsVisible(this) || e.NewSize.Width <= 0) return;
        double hostWidth = ItemsHost.ActualWidth > 0 ? ItemsHost.ActualWidth : e.NewSize.Width;
        double previousPitch = CardWidth, oldMaximum = MaximumOffset;
        ApplyCardMetrics(hostWidth);
        if (e.PreviousSize.Width <= 0 && e.NewSize.Width > 0 && pendingScrollTarget is not null) ApplyPendingScroll();
        if (e.PreviousSize.Width > 0 && Math.Abs(e.NewSize.Width - e.PreviousSize.Width) > 0.01)
        {
            double old = targetOffset ?? PresentedOffset;
            double next = oldMaximum > .5 && oldMaximum - old < .5 ? MaximumOffset
                : Math.Round(old / Math.Max(1, previousPitch)) * CardWidth;
            targetOffset = null;
            next = Math.Clamp(next, 0, MaximumOffset);
            if (Math.Abs(next - PresentedOffset) >= 0.5) rail?.ChangeView(next, null, null, true);
        }
        PositionArrows();
        UpdateButtons();
    }

    private void UpdateLayoutMetrics()
    {
        if (!IsLoaded || !DesktopVisual.IsVisible(this) || ItemsHost.ActualWidth <= 0) return;
        double previous = CardWidth, oldMaximum = MaximumOffset;
        if (ApplyCardMetrics(ItemsHost.ActualWidth))
        {
            double old = targetOffset ?? PresentedOffset;
            double next = oldMaximum > .5 && oldMaximum - old < .5 ? MaximumOffset
                : Math.Round(old / Math.Max(1, previous)) * CardWidth;
            targetOffset = null;
            next = Math.Clamp(next, 0, MaximumOffset);
            if (Math.Abs(next - PresentedOffset) >= 0.5) rail?.ChangeView(next, null, null, true);
        }
        ApplyPendingScroll();
        UpdateButtons();
    }

    protected override Size MeasureOverride(Size availableSize)
    {
        if (Visibility == Visibility.Visible && double.IsFinite(availableSize.Width) && availableSize.Width > 0)
        {
            var (target, gap) = LayoutMetrics();
            var (count, pitch) = MeasureCards(availableSize.Width, target, MaximumCardWidth, gap, IsBanner);
            if (ItemsHost?.ItemsPanelRoot is ItemsWrapGrid grid) grid.ItemWidth = pitch;
            hasMeasuredWidth = true;
            if (count != visibleCards || Math.Abs(pitch - CardWidth) > 0.01)
            {
                visibleCards = count;
                CardWidth = pitch;
                if (ItemsHost is not null)
                    for (int i = 0; i < ItemsHost.Items.Count; i++)
                        if (ItemsHost.ContainerFromIndex(i) is ListViewItem item) SizeCard(item);
            }
        }
        return base.MeasureOverride(availableSize);
    }

    private void SizeCard(SelectorItem item)
    {
        item.Width = Math.Max(1, CardWidth); item.Padding = new Thickness(0, 0, LayoutMetrics().Gap, 0);
        if (RowsPerColumn == 3)
        {
            item.Height = 70;
            if (ItemsHost.ItemsPanelRoot is ItemsWrapGrid grid) grid.ItemWidth = CardWidth;
        }
    }

    private void Restore()
    {
        if (rail is null || !DesktopVisual.IsVisible(this)) return;
        double next = Math.Clamp(HorizontalOffset, 0, MaximumOffset);
        if (Math.Abs(next - PresentedOffset) < 0.5) { UpdateButtons(); return; }
        restoring = true; rail.ChangeView(next, null, null, true);
        restoring = false; UpdateButtons();
    }

    private void Scrolled(object? sender, ScrollViewerViewChangedEventArgs e)
    {
        if (dragging) { UpdateButtons(); return; }
        if (pendingScrollTarget is not null)
        {
            ApplyPendingScroll();
            if (pendingScrollTarget is not null) { UpdateButtons(); return; }
        }
        SetSettled(!e.IsIntermediate); UpdateButtons();
        CheckNearEnd(targetOffset ?? PresentedOffset);
        if (e.IsIntermediate || restoring) return;
        if (targetOffset is { } target && Math.Abs(PresentedOffset - target) < .5) targetOffset = null;
        if (targetOffset is null) Snap();
    }

    private void Snap()
    {
        double target = NearestOffset(PresentedOffset, MaximumOffset, CardWidth);
        if (Math.Abs(target - PresentedOffset) < .5) { SetSettled(true); CommitOffset(); return; }
        Move(target);
    }

    private double NearestOffset(double offset, double maximum, double pitch)
    {
        if (IsBanner)
        {
            double before = Math.Floor(offset / (2 * pitch)) * (2 * pitch), after = Math.Min(maximum, before + 2 * pitch);
            return Math.Clamp(offset - before < after - offset ? before : after, 0, maximum);
        }
        return Math.Clamp(Math.Round(offset / Math.Max(1, pitch), MidpointRounding.AwayFromZero) * pitch, 0, maximum);
    }

    private void Move(double target)
    {
        if (rail is null) return;
        target = Math.Clamp(target, 0, MaximumOffset);
        if (Math.Abs(PresentedOffset - target) < .5) { targetOffset = null; SetSettled(true); CommitOffset(); return; }
        targetOffset = target; SetSettled(false);
        if (!rail.ChangeView(target, null, null, !DesktopVisual.CanAnimate(this)))
        {
            targetOffset = null;
            SetSettled(true);
        }
        UpdateButtons();
    }

    private double? PageTarget(int direction)
    {
        double offset = Math.Clamp(targetOffset ?? PresentedOffset, 0, MaximumOffset), page = visibleCards * CardWidth;
        double target = direction < 0 && MaximumOffset - offset <= .5
            ? Math.Max(0, Math.Floor(Math.Max(0, MaximumOffset - .5) / page) * page)
            : Math.Clamp(NearestOffset(offset, MaximumOffset, CardWidth) + direction * page, 0, MaximumOffset);
        return Math.Abs(target - offset) > .5 ? target : null;
    }

    private bool Page(int direction)
    {
        if (PageTarget(direction) is not { } target) return false;
        Move(target); return true;
    }

    internal async Task<object> DebugPageAsync(int direction, CancellationToken cancellationToken)
    {
        int step = direction >= 0 ? 1 : -1;
        var button = step > 0 ? Next : Previous;
        if (rail is null || !IsEnabled || !DesktopVisual.IsVisible(this))
            throw DebugApiException.InvalidState("Shelf is not visible or enabled.");
        double before = PresentedOffset;
        if (button.Visibility != Visibility.Visible || !button.IsEnabled || !Page(step)) return Result(false);
        if (!IsSettled)
        {
            var settled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            void Committed(object? sender, double offset)
            {
                if (IsSettled) settled.TrySetResult();
            }
            HorizontalOffsetCommitted += Committed;
            try
            {
                using var registration = cancellationToken.Register(() => settled.TrySetCanceled(cancellationToken));
                await settled.Task;
            }
            finally { HorizontalOffsetCommitted -= Committed; }
        }
        return Result(true);

        object Result(bool paged) => new
        {
            paged,
            direction = step > 0 ? "next" : "previous",
            beforeOffset = Math.Round(before, 2),
            afterOffset = Math.Round(PresentedOffset, 2),
            horizontalOffset = Math.Round(HorizontalOffset, 2),
            maximumOffset = Math.Round(MaximumOffset, 2),
            canPrevious = Previous.IsEnabled,
            canNext = Next.IsEnabled
        };
    }

    internal bool Navigate(VirtualKey key)
    {
        if (rail is null || !IsEnabled || !DesktopVisual.IsVisible(this)) return false;
        if (key is VirtualKey.Left or VirtualKey.Right or VirtualKey.PageUp or VirtualKey.PageDown)
            return Page(key is VirtualKey.Right or VirtualKey.PageDown ? 1 : -1);
        double offset = targetOffset ?? PresentedOffset;
        if (key == VirtualKey.Home && offset > .5) { Move(0); return true; }
        if (key == VirtualKey.End && MaximumOffset - offset > .5) { Move(MaximumOffset); return true; }
        return false;
    }

    private void Deactivated(object? sender, EventArgs e)
    {
        CancelPointerInput();
        Snap();
    }

    private void CommitOffset()
    {
        if (rail is null || restoring) return;
        double offset = Math.Clamp(targetOffset ?? NearestOffset(PresentedOffset, MaximumOffset, CardWidth), 0, MaximumOffset);
        committing = true; HorizontalOffset = offset; committing = false;
        CheckNearEnd(offset);
        HorizontalOffsetCommitted?.Invoke(this, offset);
    }

    private void UpdateButtons()
    {
        bool visible = IsEnabled && DesktopVisual.IsVisible(this);
        bool showPrevious = PageTarget(-1).HasValue, showNext = PageTarget(1).HasValue;
        Previous.IsEnabled = visible && showPrevious; Next.IsEnabled = visible && showNext;
        Previous.Visibility = showPrevious ? Visibility.Visible : Visibility.Collapsed;
        Next.Visibility = showNext ? Visibility.Visible : Visibility.Collapsed;
        PositionArrows();
        UpdateArrowOpacity();
        if (!IsBanner)
        {
            if (PageIndicator.Visibility != Visibility.Collapsed) PageIndicator.Visibility = Visibility.Collapsed;
            return;
        }
        int pageCount = (int)Math.Ceiling(ColumnCount / (double)visibleCards);
        PageIndicator.PageCount = pageCount;
        double page = visibleCards * CardWidth, lastStart = (pageCount - 2) * page;
        PageIndicator.Position = pageCount > 1 && PresentedOffset > lastStart
            ? pageCount - 2 + (PresentedOffset - lastStart) / (MaximumOffset - lastStart)
            : PresentedOffset / Math.Max(1, page);
        PageIndicator.Visibility = pageCount > 1 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void UpdateArrowOpacity()
    {
        bool active = shelfHovered || arrowHovered || arrowFocused;
        Previous.Opacity = Next.Opacity = active ? 1 : 0;
        Previous.IsHitTestVisible = Next.IsHitTestVisible = active;
    }

    private void SetShelfHovered(bool hovered) { shelfHovered = hovered; UpdateArrowOpacity(); }
    private void SetArrowHovered(bool hovered) { arrowHovered = hovered; UpdateArrowOpacity(); }
    private void SetArrowFocused(bool focused) { arrowFocused = focused; UpdateArrowOpacity(); }

    private void PositionArrows()
    {
        if (Previous.Visibility != Visibility.Visible && Next.Visibility != Visibility.Visible) return;
        if (ShelfCanvas.ActualHeight <= 0 || CardWidth <= 0) return;
        double top = Math.Max(0, (ShelfCanvas.ActualHeight - ArrowButtonSize) / 2);
        if (ImageAspectRatio > 0)
        {
            double imageHeight = Math.Max(1, CardWidth - LayoutMetrics().Gap) / ImageAspectRatio;
            top = Math.Max(0, imageHeight / 2 - ArrowButtonSize / 2);
        }
        var previous = new Thickness(8, top, 0, 0);
        var next = new Thickness(0, top, 8, 0);
        if (!Previous.Margin.Equals(previous)) Previous.Margin = previous;
        if (!Next.Margin.Equals(next)) Next.Margin = next;
    }

    public void ScrollToItemPage(int index, bool animate = true)
    {
        if (!DesktopVisual.IsVisible(this) || index < 0 || index >= ItemsHost.Items.Count) return;
        pendingScrollTarget = ItemsHost.Items[index];
        pendingScrollTargetId = pendingScrollTarget is ICatalogCardDisplay card ? card.Id : null;
        pendingScrollAnimate = animate;
        ApplyPendingScroll();
    }

    private bool PendingTargetIndex(out int index)
    {
        index = -1;
        if (pendingScrollTarget is null) return false;
        for (int i = 0; i < ItemsHost.Items.Count; i++)
        {
            object item = ItemsHost.Items[i];
            if (pendingScrollTargetId is not null
                ? item is ICatalogCardDisplay card && card.Id == pendingScrollTargetId
                : ReferenceEquals(item, pendingScrollTarget))
            {
                index = i;
                return true;
            }
        }
        return false;
    }

    private void ApplyPendingScroll()
    {
        if (pendingScrollTarget is null) return;
        if (!PendingTargetIndex(out int index)) { ClearPendingScroll(); return; }
        if (rail is null || !hasMeasuredWidth || CardWidth <= 0) return;
        int page = index / Math.Max(1, visibleCards);
        double target = Math.Clamp(page * visibleCards * CardWidth, 0, MaximumOffset);
        if (ItemsHost.ActualWidth <= 0 || rail.ScrollableWidth < target - 1)
        {
            BindPendingScrollWidth(rail);
            return;
        }
        bool animate = pendingScrollAnimate;
        ClearPendingScroll();
        targetOffset = target;
        committing = true;
        HorizontalOffset = target;
        committing = false;
        if (Math.Abs(target - PresentedOffset) >= 0.5)
        {
            SetSettled(false);
            if (!rail.ChangeView(target, null, null, !animate || !DesktopVisual.CanAnimate(this)))
            {
                targetOffset = null;
                SetSettled(true);
            }
        }
        else { targetOffset = null; SetSettled(true); }
        UpdateButtons();
    }

    private void BindPendingScrollWidth(ScrollViewer host)
    {
        if (ReferenceEquals(pendingScrollHost, host)) return;
        UnbindPendingScrollWidth();
        pendingScrollHost = host;
        pendingScrollWidthToken = host.RegisterPropertyChangedCallback(ScrollViewer.ScrollableWidthProperty,
            (sender, _) =>
            {
                if (!ReferenceEquals(sender, pendingScrollHost) || !ReferenceEquals(sender, rail)) return;
                ApplyPendingScroll();
            });
    }

    private void UnbindPendingScrollWidth()
    {
        if (pendingScrollHost is null) return;
        pendingScrollHost.UnregisterPropertyChangedCallback(ScrollViewer.ScrollableWidthProperty, pendingScrollWidthToken);
        pendingScrollHost = null;
    }

    private void ClearPendingScroll()
    {
        pendingScrollTarget = null;
        pendingScrollTargetId = null;
        UnbindPendingScrollWidth();
    }

    private void CheckNearEnd(double offset)
    {
        double remaining = MaximumOffset - offset;
        double threshold = Math.Max(CardWidth * 2, visibleCards * CardWidth * 0.5);
        if (remaining > threshold) { nearEndOffset = double.NegativeInfinity; return; }
        if (Math.Abs(nearEndOffset - MaximumOffset) < .5) return;
        nearEndOffset = MaximumOffset;
        NearEndReached?.Invoke(this, EventArgs.Empty);
    }

    private void Previous_Click(object sender, RoutedEventArgs e) => Page(-1);
    private void Next_Click(object sender, RoutedEventArgs e) => Page(1);
}
