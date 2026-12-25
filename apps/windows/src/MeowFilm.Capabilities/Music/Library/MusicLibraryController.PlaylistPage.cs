using MeowFilm.Capabilities.Library;

namespace MeowFilm.Capabilities;

public sealed partial class MusicLibraryController
{
    public Task LoadMoreCollectionAsync()
    {
        if (!CanLoadMoreCollection || collection is not { } selected) return Task.CompletedTask;
        var target = location;
        int offset = LibrarySongsSource.Count;
        return collectionPage = TrackAsync(async () =>
        {
            var page = await collections.GetCollectionDetailAsync(selected.Id, offset, 100);
            if (page.Collection.Revision != selected.Revision || page.Total != total) throw new MusicLibraryException("REVISION_CONFLICT");
            if (!IsActive || location != target || collection != selected) return;
            MusicSongRowReconciler.Reconcile(LibrarySongsSource,
                LibrarySongsSource.Concat(page.Songs.Select(song => SongRow.FromRecord(song))).ToArray());
            NotifyAll();
        });
    }
    public Task ReorderPlaylistSongAsync(SongRow source, SongRow target, bool after) => TrackAsync(async () =>
    {
        if (collection is not { } selected) return;
        var result = await collections.ReorderSongInCollectionAsync(selected.Id, selected.Revision, source.Id, target.Id, after);
        if (collection != selected) return;
        int origin = LibrarySongsSource.IndexOf(source);
        int destination = LibrarySongsSource.IndexOf(target);
        if (origin < 0 || destination < 0) return;
        LibrarySongsSource.Move(origin, destination + (after && origin > destination ? 1 : !after && origin < destination ? -1 : 0));
        collection = PlaylistRow.FromSummary(result);
        await RefreshPlaylists();
        NotifyAll();
    });
}
