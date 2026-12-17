using System.Collections.Specialized;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Foundation;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

internal sealed record SettingsReorderMove(object Source, object Target);

internal sealed class SettingsReorderDrag
{
    private sealed class DragSession(
        Thumb grip,
        ListView list,
        ListViewItem sourceContainer,
        object[] rows,
        Rect[] rowBounds,
        int sourceIndex,
        Point start,
        double sourceOpacity,
        bool highContrast,
        INotifyCollectionChanged? collection)
    {
        internal readonly Thumb Grip = grip;
        internal readonly ListView List = list;
        internal readonly ListViewItem SourceContainer = sourceContainer;
        internal readonly object[] Rows = rows;
        internal readonly Rect[] RowBounds = rowBounds;
        internal readonly int SourceIndex = sourceIndex;
        internal readonly Point Start = start;
        internal readonly double SourceOpacity = sourceOpacity;
        internal readonly bool HighContrast = highContrast;
        internal readonly INotifyCollectionChanged? Collection = collection;
        internal Point Position = start;
        internal int Destination = -1;
        internal bool Moved;
        internal Image? Preview;
    }

    private readonly FrameworkElement viewport;
    private readonly Canvas overlay;
    private readonly SettingsReorderShift shifts = new();
    private DragSession? active;

    internal SettingsReorderDrag(FrameworkElement viewport, Canvas overlay)
    {
        this.viewport = viewport;
        this.overlay = overlay;
    }

    internal bool IsActive => active is not null;
    internal Point Position => active?.Position ?? default;

    internal void Begin(Thumb handle, ListView owner, Point point)
    {
        Cancel();
        if (!owner.IsEnabled || !DesktopVisual.IsVisible(owner) ||
            owner.ContainerFromItem(handle.DataContext) is not ListViewItem container) return;

        var rows = owner.Items.Cast<object>().ToArray();
        var rowBounds = new Rect[rows.Length];
        for (int index = 0; index < rows.Length; index++)
        {
            if (owner.ContainerFromIndex(index) is not ListViewItem row) { Cancel(); return; }
            rowBounds[index] = row.TransformToVisual(owner).TransformBounds(new Rect(0, 0, row.ActualWidth, row.ActualHeight));
        }

        var collection = owner.ItemsSource as INotifyCollectionChanged;
        if (collection is not null) collection.CollectionChanged += RowsChanged;

        active = new DragSession(
            handle,
            owner,
            container,
            rows,
            rowBounds,
            Array.IndexOf(rows, handle.DataContext),
            point,
            container.Opacity,
            DesktopTheme.GetIsHighContrast(owner),
            collection);
    }

    internal void Delta(double x, double y)
    {
        if (active is null) return;
        Update(new(active.Position.X + x, active.Position.Y + y));
    }

    internal void Update(Point point)
    {
        if (active is not { } session) return;
        session.Position = point;
        if (!Current(session)) { Cancel(); return; }
        if (!session.Moved && Math.Abs(point.X - session.Start.X) < 4 && Math.Abs(point.Y - session.Start.Y) < 4) return;
        if (!session.Moved)
        {
            session.Moved = true;
            _ = CapturePreviewAsync(session);
        }

        var owner = session.List;
        var local = viewport.TransformToVisual(owner).TransformPoint(point);
        session.Destination = -1;
        if (local.X >= 0 && local.X <= owner.ActualWidth && local.Y >= 0 && local.Y <= owner.ActualHeight)
        {
            int slot = session.Rows.Length;
            double center = local.Y - (session.Start.Y - session.RowBounds[session.SourceIndex].Top) + session.RowBounds[session.SourceIndex].Height / 2;
            for (int index = 0; index < session.Rows.Length; index++)
                if (center < session.RowBounds[index].Top + session.RowBounds[index].Height / 2) { slot = index; break; }
            session.Destination = Math.Clamp(slot - (session.SourceIndex < slot ? 1 : 0), 0, session.Rows.Length - 1);
        }

        for (int index = 0; index < session.Rows.Length; index++)
            if (owner.ContainerFromIndex(index) is ListViewItem row)
                shifts.Apply(row, index, session.SourceIndex, session.Destination < 0 ? session.SourceIndex : session.Destination,
                    session.RowBounds[session.SourceIndex].Height, SystemAppearance.AnimationsEnabled && !session.HighContrast);

        if (session.Preview is not null)
        {
            Canvas.SetLeft(session.Preview, 0);
            Canvas.SetTop(session.Preview, Math.Clamp(point.Y - session.Start.Y + session.RowBounds[session.SourceIndex].Top, 0,
                Math.Max(0, viewport.ActualHeight - session.Preview.Height)));
        }
    }

    private async Task CapturePreviewAsync(DragSession session)
    {
        var row = session.SourceContainer;
        var bitmap = new RenderTargetBitmap();
        try { await bitmap.RenderAsync(row); }
        catch { if (ReferenceEquals(active, session)) Cancel(); return; }
        if (!ReferenceEquals(active, session) || !Current(session)) return;
        session.Preview = new Image { Source = bitmap, Width = row.ActualWidth, Height = row.ActualHeight, IsHitTestVisible = false };
        overlay.Children.Add(session.Preview);
        row.Opacity = 0;
        Update(session.Position);
    }

    internal SettingsReorderMove? Complete(Point point, bool cancelled)
    {
        if (active is not { } session) return null;
        if (!cancelled) Update(point);
        var result = !cancelled && session.Moved && Current(session) && session.Destination >= 0 && session.Destination != session.SourceIndex
            ? new SettingsReorderMove(session.Rows[session.SourceIndex], session.Rows[session.Destination])
            : null;
        Reset();
        return result;
    }

    internal void Cancel()
    {
        var handle = active?.Grip;
        Reset();
        if (handle?.IsDragging == true) handle.CancelDrag();
    }

    private static bool Current(DragSession session) =>
        session.List is { IsEnabled: true } &&
        DesktopVisual.IsVisible(session.List) &&
        DesktopTheme.GetIsHighContrast(session.List) == session.HighContrast &&
        session.List.Items.Count == session.Rows.Length &&
        session.List.Items.Cast<object>().Zip(session.Rows).All(pair => ReferenceEquals(pair.First, pair.Second));

    internal static double ScrollOffset(double current, double maximum, double height, double y) =>
        y < 28 ? Math.Max(0, current - 12) : y > height - 28 ? Math.Min(maximum, current + 12) : current;

    internal static object? KeyboardTarget(ListView list, object source, int direction)
    {
        int from = list.Items.IndexOf(source), to = from + direction;
        return list.IsEnabled && from >= 0 && direction is -1 or 1 && to >= 0 && to < list.Items.Count ? list.Items[to] : null;
    }

    private void RowsChanged(object? sender, NotifyCollectionChangedEventArgs e) => Cancel();

    private void Reset()
    {
        if (active is not { } session) return;
        active = null;
        if (session.Collection is not null) session.Collection.CollectionChanged -= RowsChanged;
        session.SourceContainer.Opacity = session.SourceOpacity;
        shifts.Clear();
        overlay.Children.Clear();
    }
}
