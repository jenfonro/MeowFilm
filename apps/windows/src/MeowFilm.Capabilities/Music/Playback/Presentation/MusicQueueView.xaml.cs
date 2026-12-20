using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace MeowFilm.Capabilities;

public partial class MusicQueueView : UserControl
{
    public MusicQueueProjection Queue { get; }
    private bool pendingCenter;
    public MusicQueueView(MusicQueueProjection queue)
    {
        Queue = queue; InitializeComponent();
        ArtworkItemsScope.SetItemKeySelector(QueueList, item => ((MusicQueueSurfaceRow)item).EntryId);
        ArtworkItemsScope.SetItemResourcesSelector(QueueList, item => { var row = (MusicQueueSurfaceRow)item; return [new("cover", row.Cover, row.Song.Id)]; });
        ArtworkItemsScope.SetItemKeySelector(RecommendationList, item => { var row = (MusicRecommendationCandidate)item; return (row.SessionId, row.Id); });
        ArtworkItemsScope.SetItemResourcesSelector(RecommendationList, item => { var row = (MusicRecommendationCandidate)item; return [new("cover", row.Cover, row.Song.Id)]; });
        Queue.ScrollToCurrentRequested += Queue_ScrollToCurrentRequested;
        QueueList.SizeChanged += QueueList_SizeChanged;
        Unloaded += (_, _) => { if (!IsLoaded) Queue.CloseQueueSurface(); };
    }
    private void Queue_ScrollToCurrentRequested(object? sender, EventArgs e)
    {
        var index = Queue.QueueSurfaceRows.ToList().FindIndex(static row => row.IsCurrent);
        if (index < 0) return;
        var scroll = FindScrollViewer(QueueList);
        if (scroll is null || QueueList.ActualHeight <= 0 || scroll.ViewportHeight <= 0) { pendingCenter = true; return; }
        pendingCenter = false;
        var target = Math.Clamp(index * 60 + 30 - scroll.ViewportHeight / 2, 0, scroll.ScrollableHeight);
        scroll.ChangeView(null, target, null, true);
    }
    private void QueueList_SizeChanged(object sender, SizeChangedEventArgs e) { if (pendingCenter) Queue_ScrollToCurrentRequested(this, EventArgs.Empty); }
    private static ScrollViewer? FindScrollViewer(DependencyObject root)
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is ScrollViewer viewer) return viewer;
            if (FindScrollViewer(child) is { } nested) return nested;
        }
        return null;
    }
    private async Task RunAsync(Func<Task> action) { try { await action(); } catch (OperationCanceledException) { } catch (Exception error) { NoticeOutlet.Post(this, MusicErrors.ErrorText(error), Queue); } }
    private async void Play_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicQueueSurfaceRow row }) await RunAsync(() => Queue.PlayQueueSurfaceItemAsync(row)); }
    private async void Remove_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicQueueSurfaceRow row }) await RunAsync(() => Queue.RemoveQueueSurfaceItemAsync(row)); }
    private async void Clear_Click(object sender, RoutedEventArgs e) => await RunAsync(Queue.ClearQueueSurfaceAsync);
    private async void FavoriteAll_Click(object sender, RoutedEventArgs e) => await RunAsync(Queue.FavoriteQueueSurfaceAsync);
    private async void Recommendation_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicRecommendationCandidate candidate }) await RunAsync(() => Queue.ChooseRecommendationAsync(candidate)); }
}
