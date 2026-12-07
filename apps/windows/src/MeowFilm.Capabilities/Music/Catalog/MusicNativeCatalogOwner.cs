using System.Text.Json;
using MeowFilm.Capabilities.Accounts;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;

namespace MeowFilm.Capabilities;

public sealed record PreparedCatalogPlaylist(string Token, string Platform, string Id, string Name, int Count);

/// <summary>Catalog reads and complete playlist stages. Domain services own all durable mutations.</summary>
public sealed class MusicNativeCatalogOwner : IAsyncDisposable
{
    private sealed record Stage(PreparedCatalogPlaylist Header, MusicSongRecord[] Songs,
        MusicPlatformSession? Account, string HeartbeatAccount, DateTimeOffset Expires);
    private readonly MusicPlatformCatalog catalog;
    private readonly MusicSongService songs;
    private readonly MusicCatalogSongs projection;
    private readonly MusicCollectionService collections;
    private readonly MusicQueueService queue;
    private readonly MusicAccountOwner accounts;
    private readonly object gate = new();
    private readonly Dictionary<string, Stage> stages = [];
    private readonly HashSet<Task> reads = [];
    private bool closed;

    internal MusicNativeCatalogOwner(MusicPlatformCatalog catalog, MusicSongService songs,
        MusicCollectionService collections, MusicQueueService queue, MusicAccountOwner accounts)
    {
        (this.catalog, this.songs, this.collections, this.queue, this.accounts) = (catalog, songs, collections, queue, accounts);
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
        return (await songs.AdoptSongsAsync([MusicNodeSongCodec.ReadSong(value)], authoritative: true, token: cancellationToken).ConfigureAwait(false))[0];
    });
    public Task<PreparedCatalogPlaylist> PreparePlaylistAsync(string platform, string id, bool refresh = false,
        JsonElement? personal = null, CancellationToken cancellationToken = default) => RunAsync(async () =>
    {
        var session = platform is "wy" or "tx" or "kg" ? await accounts.AcquireAsync(platform, cancellationToken).ConfigureAwait(false) : null;
        var value = await catalog.CompletePlaylistAsync(new(platform, id, Refresh: refresh, Personal: personal), cancellationToken).ConfigureAwait(false);
        value = await projection.AdoptAsync(value, MusicPlatformSongShape.Page, cancellationToken).ConfigureAwait(false);
        var members = value.GetProperty("items").EnumerateArray().Select(song => MusicNodeSongCodec.ReadSong(song)).ToArray();
        var header = new PreparedCatalogPlaylist(Guid.NewGuid().ToString("N"), platform, MusicCatalogDto.Text(value, "id"), MusicCatalogDto.Text(value, "name"), members.Length);
        lock (gate)
        {
            if (session is not null && !accounts.IsCurrent(session)) throw new MusicPlatformException("STALE_SESSION");
            foreach (var key in stages.Where(pair => pair.Value.Expires <= DateTimeOffset.UtcNow).Select(pair => pair.Key).ToArray()) stages.Remove(key);
            stages.Add(header.Token, new(header, members, session, MusicCatalogDto.Text(value, "heartbeatAccountId"), DateTimeOffset.UtcNow.AddMinutes(1)));
        }
        return header;
    });
    public Task<MusicNetworkPlaylistMutationResult> SavePlaylistAsync(string platform, string id, string name,
        string? cover = null, long? count = null, CancellationToken cancellationToken = default) =>
        collections.SaveNetworkPlaylistAsync(platform, id, name, cover, count, cancellationToken);
    public Task<MusicQueuePositionResult> CommitPlaylistAsync(string token, string action, long expectedVersion,
        int index = 0, string? memberId = null, string? songId = null, int memberOccurrence = 0,
        CancellationToken cancellationToken = default) => RunAsync<MusicQueuePositionResult>(async () =>
    {
        Stage stage;
        lock (gate)
        {
            if (!stages.Remove(token, out stage!) || stage.Expires <= DateTimeOffset.UtcNow) throw new MusicPlatformException("CATALOG_TOKEN_EXPIRED");
        }
        if (stage.Account is { } account && !accounts.IsCurrent(account)) throw new MusicPlatformException("STALE_SESSION");
        if (memberId is not null || songId is not null)
        {
            int seen = 0;
            index = Array.FindIndex(stage.Songs, song =>
                (memberId is not null ? SongJson.NativeId(song) == memberId : song.SongId == songId) && seen++ == memberOccurrence);
            if (index < 0) throw new MusicLibraryException("NOT_FOUND");
        }
        var header = stage.Header;
        var context = MusicPlayContextRecord.Empty with { SourceId = header.Id, SourceTitle = header.Name,
            SourcePlatform = header.Platform, SourceType = "playlist",
            HeartbeatPlaylistId = stage.HeartbeatAccount.Length > 0 ? header.Id : null,
            HeartbeatAccountId = stage.HeartbeatAccount.Length > 0 ? stage.HeartbeatAccount : null };
        var state = action switch
        {
            "next" => await queue.AppendQueueAsync(stage.Songs, context, next: true, expectedVersion: expectedVersion, cancellationToken: cancellationToken).ConfigureAwait(false),
            "play" => await queue.ReplaceQueueAsync(stage.Songs, index, context, new(header.Id, header.Name, "playlist", header.Platform), expectedVersion, cancellationToken).ConfigureAwait(false),
            _ => throw new MusicLibraryException("INVALID_REQUEST")
        };
        return new(state.CurrentId, state.Revision, await queue.GetPlaybackModeAsync(cancellationToken).ConfigureAwait(false));
    });
    public Task<bool> DiscardPlaylistAsync(string token, CancellationToken cancellationToken = default)
    { lock (gate) return Task.FromResult(stages.Remove(token)); }
    public void Invalidate(string? platform = null)
    {
        lock (gate)
            foreach (var key in stages.Where(pair => platform is null || pair.Value.Header.Platform == platform).Select(pair => pair.Key).ToArray()) stages.Remove(key);
    }
    public async ValueTask DisposeAsync()
    {
        Task[] pending;
        lock (gate) { closed = true; pending = reads.ToArray(); stages.Clear(); }
        await Task.WhenAll(pending).ConfigureAwait(false);
    }
}
