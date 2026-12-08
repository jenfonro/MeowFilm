using System.Text.Json;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;

namespace MeowFilm.Capabilities;

/// <summary>Catalog reads. Domain services own all durable mutations.</summary>
public sealed class MusicNativeCatalogOwner : IAsyncDisposable
{
    private readonly MusicPlatformCatalog catalog;
    private readonly MusicSongService songs;
    private readonly MusicCatalogSongs projection;
    private readonly MusicCollectionService collections;
    private readonly object gate = new();
    private readonly HashSet<Task> reads = [];
    private bool closed;

    internal MusicNativeCatalogOwner(MusicPlatformCatalog catalog, MusicSongService songs,
        MusicCollectionService collections)
    {
        (this.catalog, this.songs, this.collections) = (catalog, songs, collections);
        projection = new(songs);
    }
    private async Task<T> RunAsync<T>(Func<Task<T>> action)
    {
        Task<T> task;
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(closed, this);
            async Task<T> Read() { await Task.Yield(); return await action().ConfigureAwait(false); }
            task = Read(); reads.Add(task);
        }
        try { return await task.ConfigureAwait(false); }
        finally { lock (gate) reads.Remove(task); }
    }
    internal Task<JsonElement> QueryAsync(string platform, MusicPlatformSongShape shape,
        Func<MusicPlatformCatalog, CancellationToken, Task<JsonElement>> query, CancellationToken cancellationToken = default) =>
        RunAsync(async () => await projection.AdoptAsync(await query(catalog, cancellationToken).ConfigureAwait(false), shape, cancellationToken).ConfigureAwait(false));
    public Task<JsonElement> ChorusAsync(string platform, string id, CancellationToken cancellationToken = default) =>
        RunAsync(() => catalog.ChorusAsync(platform, id, cancellationToken));
    public Task<JsonElement> PlaylistsAsync(string platform, string[] ids, CancellationToken cancellationToken = default) =>
        RunAsync(() => catalog.PlaylistsAsync(new(platform, ids), cancellationToken));
    public Task<MusicDailyStyleEditor> OpenDailyStyleEditorAsync(CancellationToken cancellationToken = default) =>
        RunAsync(() => catalog.OpenDailyStyleEditorAsync(cancellationToken));
    public Task<MusicDailyStyleSaveResult> SaveDailyStyleAsync(MusicDailyStyleEditor editor,
        MusicDailyStyleSelection selection, CancellationToken cancellationToken = default) => RunAsync(async () =>
    {
        var result = await catalog.SaveDailyStyleAsync(editor, selection, cancellationToken).ConfigureAwait(false);
        return result.Readback is { } reply ? result with { Readback = await projection.AdoptAsync(reply, MusicPlatformSongShape.Page, cancellationToken).ConfigureAwait(false) } : result;
    });
    public Task<MusicSongRecord> SongAsync(string platform, string id, bool refresh = false, CancellationToken cancellationToken = default) => RunAsync(async () =>
    {
        var value = await catalog.SongAsync(new(platform, id, refresh), cancellationToken).ConfigureAwait(false);
        return (await songs.AdoptSongsAsync([MusicNodeSongCodec.ReadSong(value)], authoritative: true, durable: false, token: cancellationToken).ConfigureAwait(false))[0];
    });
    public Task<MusicNetworkPlaylistMutationResult> SavePlaylistAsync(string platform, string id, string name,
        string? cover = null, long? count = null, CancellationToken cancellationToken = default) =>
        collections.SaveNetworkPlaylistAsync(platform, id, name, cover, count, cancellationToken);
    public async ValueTask DisposeAsync()
    {
        Task[] pending;
        lock (gate) { closed = true; pending = reads.ToArray(); }
        await Task.WhenAll(pending).ConfigureAwait(false);
    }
}
