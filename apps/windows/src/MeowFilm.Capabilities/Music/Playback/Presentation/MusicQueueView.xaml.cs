using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.System;

namespace MeowFilm.Capabilities;

public partial class MusicQueueView : UserControl
{
    public MusicQueueProjection Queue { get; }
    private bool loadingMore;
    public MusicQueueView(MusicQueueProjection queue)
    {
        Queue = queue; InitializeComponent();
        ArtworkItemsScope.SetItemKeySelector(QueueList, item => ((MusicQueueSurfaceRow)item).EntryId);
        ArtworkItemsScope.SetItemResourcesSelector(QueueList, item => { var row = (MusicQueueSurfaceRow)item; return [new("cover", row.Cover, row.Song.Id)]; });
        ArtworkItemsScope.SetItemKeySelector(RecommendationList, item => { var row = (MusicRecommendationCandidate)item; return (row.SessionId, row.Id); });
        ArtworkItemsScope.SetItemResourcesSelector(RecommendationList, item => { var row = (MusicRecommendationCandidate)item; return [new("cover", row.Cover, row.Song.Id)]; });
        Loaded += async (_, _) => await RunAsync(Queue.OpenQueueSurfaceAsync);
        Unloaded += (_, _) => { if (!IsLoaded) Queue.CloseQueueSurface(); };
    }
    private async void QueueList_ContainerContentChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.InRecycleQueue || args.ItemIndex < Queue.QueueSurfaceRows.Count - 5 || loadingMore || !Queue.CanLoadMoreQueueSurface) return;
        loadingMore = true;
        try { await RunAsync(Queue.LoadMoreQueueSurfaceAsync); } finally { loadingMore = false; }
    }
    internal void BrowseQueue(VirtualKey key) { if (key is VirtualKey.End or VirtualKey.PageDown) _ = RunAsync(Queue.LoadMoreQueueSurfaceAsync); }
    private async Task RunAsync(Func<Task> action) { try { await action(); } catch (Exception error) { NoticeOutlet.Post(this, MusicErrors.ErrorText(error), Queue); } }
    private async void Play_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicQueueSurfaceRow row }) await RunAsync(() => Queue.PlayQueueSurfaceItemAsync(row)); }
    private async void Remove_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicQueueSurfaceRow row }) await RunAsync(() => Queue.RemoveQueueSurfaceItemAsync(row)); }
    private async void Clear_Click(object sender, RoutedEventArgs e) => await RunAsync(Queue.ClearQueueSurfaceAsync);
    private async void FavoriteAll_Click(object sender, RoutedEventArgs e) => await RunAsync(Queue.FavoriteQueueSurfaceAsync);
    private async void Recommendation_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicRecommendationCandidate candidate }) await RunAsync(() => Queue.ChooseRecommendationAsync(candidate)); }
}
