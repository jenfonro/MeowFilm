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
    public MusicQueueView(MusicQueueProjection queue)
    {
        Queue = queue; InitializeComponent();
        ArtworkItemsScope.SetItemKeySelector(QueueList, item => ((MusicQueueSurfaceRow)item).EntryId);
        ArtworkItemsScope.SetItemResourcesSelector(QueueList, item => { var row = (MusicQueueSurfaceRow)item; return [new("cover", row.Cover, row.Song.Id)]; });
        ArtworkItemsScope.SetItemKeySelector(RecommendationList, item => { var row = (MusicRecommendationCandidate)item; return (row.SessionId, row.Id); });
        ArtworkItemsScope.SetItemResourcesSelector(RecommendationList, item => { var row = (MusicRecommendationCandidate)item; return [new("cover", row.Cover, row.Song.Id)]; });
        Queue.ScrollToCurrentRequested += Queue_ScrollToCurrentRequested;
        Unloaded += (_, _) => { if (IsLoaded) return; Queue.ScrollToCurrentRequested -= Queue_ScrollToCurrentRequested; Queue.CloseQueueSurface(); };
    }
    private void Queue_ScrollToCurrentRequested(object? sender, EventArgs e)
    {
        if (QueueList.ScrollHost is null || Queue.CurrentEntryId is not { } currentEntryId) return;
        var current = Queue.QueueSurfaceRows.FirstOrDefault(row => row.EntryId == currentEntryId);
        if (current is not null) QueueList.ScrollIntoView(current, ScrollIntoViewAlignment.Default);
    }
    private async Task RunAsync(Func<Task> action) { try { await action(); } catch (OperationCanceledException) { } catch (Exception error) { NoticeOutlet.Post(this, MusicErrors.ErrorText(error), Queue); } }
    private async void Play_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicQueueSurfaceRow row }) await RunAsync(() => Queue.PlayQueueSurfaceItemAsync(row)); }
    private async void Remove_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicQueueSurfaceRow row }) await RunAsync(() => Queue.RemoveQueueSurfaceItemAsync(row)); }
    private async void Clear_Click(object sender, RoutedEventArgs e) => await RunAsync(Queue.ClearQueueSurfaceAsync);
    private async void FavoriteAll_Click(object sender, RoutedEventArgs e) => await RunAsync(Queue.FavoriteQueueSurfaceAsync);
    private async void Recommendation_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicRecommendationCandidate candidate }) await RunAsync(() => Queue.ChooseRecommendationAsync(candidate)); }
}
