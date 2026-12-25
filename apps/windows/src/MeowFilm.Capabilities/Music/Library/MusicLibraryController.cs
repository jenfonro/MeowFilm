using System.Collections.ObjectModel;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Recommendations;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

/// <summary>Local collections and history presentation; domain services own persistence and playback is an intent.</summary>
public sealed partial class MusicLibraryController : MusicContentController
{
    private readonly MusicCollectionService collections;
    private readonly MusicSongService songs;
    private readonly MusicHistoryService history;
    private readonly MusicPreferencesService preferences;
    private readonly IMusicContentActions actions;
    private readonly Dictionary<MusicLocation, Task> loads = [];
    private MusicLocation location = new("favorites");
    private PlaylistRow? collection;
    private int total;
    private Task? collectionPage;
    private Task? playlistRead;
    private HashSet<string> favoriteIndex = new(StringComparer.Ordinal);
    public ObservableCollection<PlaylistRow> Playlists { get; } = [];
    public ObservableCollection<PlaylistRow> NetworkPlaylists { get; } = [];
    public ObservableCollection<SongRow> LibrarySongsSource { get; } = [];
    public ObservableCollection<string> HistoryDates { get; } = [];
    public ObservableCollection<ArchivedPlaylist> Archives { get; } = [];
    public SongRow? SelectedSong { get; set; }
    public string Heading { get; private set; } = "";
    public bool IsHistory => location.Route == "history";
    public bool IsArchives => location.Route == "archives";
    public bool IsSongList => location.Route is "favorites" or "history" or "search" || location.Route.StartsWith("playlist/", StringComparison.Ordinal);
    public bool IsLocalLibraryPage => IsSongList || IsArchives;
    public bool IsCollectionPage => collection is not null;
    public bool HasCollection => collection is not null;
    public bool CanDeleteCollection => collection is { Kind: not "favorites" };
    public bool CanRemoveSelection => collection is not null && SelectedSong is not null;
    public bool HasSelection => SelectedSong is not null;
    public bool CanReorderPlaylist => collection is not null;
    public bool CanPlayCollection => collection is not null && total > 0;
    public bool CanLoadMoreCollection => IsActive && collection is not null && LibrarySongsSource.Count < total && collectionPage is not { IsCompleted: false };
    public bool CanPreviousPage => !IsCollectionPage && location.Offset > 0;
    public bool CanNextPage => !IsCollectionPage && location.Offset + LibrarySongsSource.Count < total;
    public bool ShowSongPager => IsSongList && !IsCollectionPage;
    public string? HistoryDate => location.Date;
    public string CountText => IsArchives ? $"{Archives.Count} 个歌单" : $"{total} 首歌曲";
    public string PageText => total == 0 ? "0 / 0" : $"{location.Offset + 1}–{location.Offset + LibrarySongsSource.Count} / {total}";
    public string CollectionArtwork => LibrarySongsSource.FirstOrDefault(song => song.Cover.Length > 0)?.Cover ?? "";
    internal PlaylistRow? CurrentCollection => collection;
    internal MusicLocation Location => location;
    internal event Action? SongFavoritesChanged;
    internal event Action? NavigationChanged;

    internal MusicLibraryController(MusicCollectionService collections, MusicSongService songs, MusicHistoryService history,
        MusicPreferencesService preferences, IMusicContentActions actions, OwnerDispatcher dispatcher) : base(dispatcher)
    {
        (this.collections, this.songs, this.history, this.preferences, this.actions) = (collections, songs, history, preferences, actions);
        collections.LocalCollectionsChanged += CollectionsChanged; history.HistoryChanged += HistoryChanged;
        songs.SongMetadataChanged += MetadataChanged;
    }
    private void CollectionsChanged() => _ = Dispatcher.EnqueueAsync(async () =>
    { favoriteIndex = await collections.ReadFavoriteIndexAsync(); await RefreshPlaylists(); SongFavoritesChanged?.Invoke(); if (IsActive) await LoadAsync(location); });
    private void HistoryChanged() => _ = Dispatcher.EnqueueAsync(async () =>
    { if (IsActive && (IsHistory || IsArchives)) await LoadAsync(location); });
    private void MetadataChanged(IReadOnlySet<string> ids) => _ = Dispatcher.EnqueueAsync(async () =>
    {
        var records = await songs.ReadSongsAsync(LibrarySongsSource.Where(row => ids.Contains(row.Id)).Select(row => row.Id).ToArray());
        foreach (var row in LibrarySongsSource) if (records.TryGetValue(row.Id, out var record)) row.ApplyRepository(record);
        Changed(nameof(CollectionArtwork));
    });
    internal async Task ActivateAsync(MusicLocation target)
    { Activate(); favoriteIndex = await collections.ReadFavoriteIndexAsync(); await RefreshPlaylists(); await LoadAsync(target); }
    public Task RefreshAsync() => TrackAsync(async () => { await RefreshPlaylists(); await LoadAsync(location); });
    public Task PageAsync(int direction) => direction is -1 or 1 && !IsCollectionPage
        ? LoadAsync(location with { Offset = Math.Max(0, location.Offset + direction * 100), Selected = null, Scroll = 0 }) : Task.CompletedTask;
    public Task SelectHistoryDateAsync(string date) => LoadAsync(location with { Date = date, Offset = 0, Selected = null, Scroll = 0 });
    public Task CreatePlaylistAsync(string name) => TrackAsync(async () =>
    { var created = await collections.CreatePlaylistAsync(name.Trim()); await RefreshPlaylists(); await actions.NavigateAsync("playlist/" + created.Id); });
    internal async Task<bool> TryCreatePlaylistAsync(string name) { await CreatePlaylistAsync(name); return true; }
    public Task RenamePlaylistAsync(string name, PlaylistRow? target = null) => TrackAsync(async () =>
    { var selected = target ?? collection; if (selected is { } row) await collections.EditCollectionAsync(row.Id, row.Revision, name: name.Trim()); });
    public Task DeletePlaylistAsync(PlaylistRow? target = null) => TrackAsync(async () =>
    { var selected = target ?? collection; if (selected is { Kind: not "favorites" }) { await collections.RemoveCollectionAsync(selected.Id, selected.Revision); if (target is null) await actions.NavigateAsync("favorites"); } });
    public Task ImportFilesAsync() => TrackAsync(async () =>
    {
        if (collection is not { } destination) return;
        var imported = await actions.SelectLocalSongsAsync();
        if (imported.Count > 0) await collections.AddSongsToCollectionAsync(destination.Id, destination.Revision, imported);
    });
    public Task RemoveSongAsync() => TrackAsync(async () =>
    { if (collection is { } selected && SelectedSong is { } song) await collections.RemoveSongFromCollectionAsync(selected.Id, selected.Revision, song.Id); });
    internal Task AddSongToPlaylistAsync(SongRow? song, string id) => TrackAsync(async () =>
    {
        if (song is null) return;
        var destination = await collections.GetCollectionDetailAsync(id, 0, 1);
        await collections.AddSongsToCollectionAsync(id, destination.Collection.Revision, [song.Record]);
    });
    internal Task FavoriteSongAsync(SongRow? song) => AddSongToPlaylistAsync(song, "favorites");
    public async Task<bool> IsSongFavoritedAsync(SongRow? song, CancellationToken token = default) => song is not null &&
        (await collections.GetCollectionMembershipAsync("favorites", song.Record, token)).Present;
    public bool IsSongFavorited(SongRow song) => favoriteIndex.Contains(song.Id) || song.Record.Sources.Any(source => favoriteIndex.Contains(source.SourceKey));
    public Task ToggleSongFavoriteAsync(SongRow? song) => TrackAsync(async () =>
    {
        if (song is null) return;
        var membership = await collections.GetCollectionMembershipAsync("favorites", song.Record);
        if (membership.Present) await collections.RemoveSongFromCollectionAsync("favorites", membership.Revision, membership.SongId!);
        else await collections.AddSongsToCollectionAsync("favorites", membership.Revision, [song.Record]);
    });
    public Task PlaySimilarSongsAsync(SongRow song)
    {
        var card = MusicCatalogDto.SongCard(song.Record);
        return !card.CanSimilar ? Task.CompletedTask : actions.RecommendAsync(
            new CatalogTarget("similar", "wy", "相似歌曲",
                new(SourceIds: [Recommendations.RecommendationJson.NativeId(song.Record)], SourceType: "song")));
    }
    public Task OpenSongAlbumAsync(SongRow song)
    {
        var card = MusicCatalogDto.SongCard(song.Record);
        if (!card.CanAlbum) return Task.CompletedTask;
        return actions.OpenAsync(MusicCatalogDispatcher.Target("album", card.Platform, song.Album.Length > 0 ? song.Album : "专辑",
            new(Id: card.AlbumId)) with { Artwork = song.Cover, Subtitle = song.Artist });
    }
    public Task ToggleNetworkPlaylistAsync(string platform, string id, string name, string? cover, long? count) => TrackAsync(async () =>
    {
        var existing = NetworkPlaylists.FirstOrDefault(row => row.Platform == platform && row.RemoteId == id);
        if (existing is null) await collections.SaveNetworkPlaylistAsync(platform, id, name, cover, count);
        else await collections.RemoveNetworkPlaylistAsync(platform, id);
        await RefreshPlaylists();
    });
    internal Task AppendSongNextAsync(SongRow? song, MusicPlayContextRecord? context = null) => song is null ? Task.CompletedTask : actions.AppendAsync([song.Record], context);
    public Task PlaySelectionAsync() => PlayCollectionCoreAsync(SelectedSong);
    public Task PlayCollectionAsync() => PlayCollectionCoreAsync(null);
    private Task PlayCollectionCoreAsync(SongRow? selected) => TrackAsync(async () =>
    {
        var rows = LibrarySongsSource.Select(song => song.Record).ToList();
        var current = collection;
        if (current is not null)
        {
            rows.Clear();
            int offset = 0;
            while (true)
            {
                var page = await collections.GetCollectionDetailAsync(current.Id, offset, 100);
                if (page.Collection.Revision != current.Revision) throw new MusicLibraryException("REVISION_CONFLICT");
                rows.AddRange(page.Songs); offset += page.Songs.Length;
                if (offset >= page.Total) break;
            }
        }
        int index = selected is null ? 0 : rows.FindIndex(song => song.SongId == selected.Id);
        if (rows.Count > 0 && index >= 0) await actions.PlayAsync(rows, index,
            current is null ? null : MusicPlayContextRecord.Empty with { PlaylistId = current.Id, SourceTitle = current.Name },
            current is null ? null : new(current.Id, current.Name, current.Kind, ""));
    });
    public Task RestoreArchiveAsync(string id) => TrackAsync(async () =>
    {
        var archive = await history.ReadPlaylistAsync(id) ?? throw new MusicLibraryException("NOT_FOUND");
        await actions.RestoreQueueAsync(archive);
    });
    public Task DeleteArchiveAsync(string id) => history.RemovePlaylistAsync(id);
    internal Task RefreshPlaylists(CancellationToken token = default, bool refreshFavorite = true)
    {
        if (playlistRead is { IsCompleted: false }) return playlistRead;
        return playlistRead = TrackAsync(async () =>
        {
            await Task.Yield();
            var rows = new List<PlaylistRow>();
            long? revision = null;
            while (true)
            {
                var page = await collections.ListCollectionsAsync(rows.Count, 100, token);
                if (revision is { } previous && previous != page.Revision) throw new MusicLibraryException("REVISION_CONFLICT");
                revision = page.Revision; rows.AddRange(page.Items.Select(PlaylistRow.FromSummary));
                if (rows.Count >= page.Total) break;
            }
            Reconcile(Playlists, rows.Where(row => row.Kind == "playlist").ToArray(), row => row.Id);
            Reconcile(NetworkPlaylists, rows.Where(row => row.Kind == "network").ToArray(), row => row.Id);
            NavigationChanged?.Invoke(); NotifyAll();
        });
    }
    public override async ValueTask DisposeAsync()
    {
        collections.LocalCollectionsChanged -= CollectionsChanged; history.HistoryChanged -= HistoryChanged; songs.SongMetadataChanged -= MetadataChanged;
        await base.DisposeAsync();
    }
}
