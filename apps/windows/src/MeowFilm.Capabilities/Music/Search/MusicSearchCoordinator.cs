using MeowFilm.Platform.Storage;
using System.Text.Json;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;

namespace MeowFilm.Capabilities.Search;

/// <summary>Semantic search flights and policy-configured page cache. Retired queries stop scheduling, never cancel dispatched reads.</summary>
public sealed partial class MusicSearchCoordinator : IAsyncDisposable
{
    private sealed record SearchKey(string Word, MusicSearchKind Kind, string Signature, string Scope);
    private sealed record PageKey(SearchKey Search, string Platform, int Page, int Pages, int Limit, string Account);
    private sealed record CachedPage(MusicSearchPage Page, DateTimeOffset Expires);
    private sealed class Provider(string platform)
    {
        internal string Platform = platform;
        internal int Page = 1, Remaining;
        internal bool More = true, Loading, Completed;
        internal string Error = "";
        internal readonly List<SearchCandidate> Items = [];
    }
    private sealed class Query(SearchKey key, string[] order, int pages, int concurrency, int cacheMinutes, bool refresh)
    {
        internal readonly string Id = Guid.NewGuid().ToString("N");
        internal readonly SearchKey Search = key;
        internal string Word => Search.Word;
        internal MusicSearchKind Kind => Search.Kind;
        internal string Signature => Search.Signature;
        internal string Scope => Search.Scope;
        internal readonly bool Refresh = refresh;
        internal bool ReplacedByRefresh;
        internal string[] Order = order;
        internal int Pages = pages, Concurrency = concurrency, CacheMinutes = cacheMinutes, Round;
        internal long Revision;
        internal DateTimeOffset Accessed = DateTimeOffset.UtcNow;
        internal readonly List<MusicSearchObservation> Observations = [];
        internal bool Retired, Paused, Loading;
        internal Provider[] Providers = order.Select(platform => new Provider(platform)).ToArray();
        internal MusicSongRecord[] Songs = [];
        internal MusicSearchPlaylistRecord[] Playlists = [];
        internal Task Work = Task.CompletedTask;
    }
    private readonly MusicPlatformCatalog catalog;
    private readonly IStorageDatabase database;
    private readonly MusicSongService songService;
    private readonly IMusicPlatformSessionSource sessions;
    private readonly object gate = new();
    private readonly Dictionary<string, Query> queries = [];
    private readonly Dictionary<MusicSearchKind, Query> active = [];
    private readonly Dictionary<PageKey, CachedPage> cache = [];
    private readonly Dictionary<PageKey, (Query Owner, Task<MusicSearchPage> Work)> flights = [];
    private bool stopping, closed;
    internal MusicSearchCoordinator(MusicPlatformCatalog catalog, MusicSongService songs, IMusicPlatformSessionSource sessions, IStorageDatabase database) =>
        (this.catalog, this.sessions, this.database, songService) = (catalog, sessions, database, songs);
    public event Action<MusicSearchSnapshot>? Changed;
    internal event Action<MusicSearchSnapshot>? MatchingObserved;

    internal Task<MusicSearchSnapshot> StartAdmittedAsync(string keyword, string kindName, string[] platforms,
        int pages, int concurrency, int cacheMinutes, bool refresh, CancellationToken cancellationToken,
        string signature = "", string scope = "public")
    {
        cancellationToken.ThrowIfCancellationRequested();
        var kind = kindName switch { "songs" => MusicSearchKind.Songs, "playlists" => MusicSearchKind.Playlists,
            _ => throw new MusicLibraryException("INVALID_REQUEST") };
        string word = keyword.Trim();
        MusicRules.Require(word.Length > 0 && pages > 0 && concurrency > 0 && cacheMinutes is >= 1 and <= 1440);
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(closed || stopping, this);
            foreach (var old in queries.Values.Where(query => query.Retired && query.Work.IsCompleted).ToArray()) queries.Remove(old.Id);
            PruneExpired();
            var key = new SearchKey(word, kind, signature + "/" + string.Join(",", platforms) + "/" + pages + "/" + concurrency, scope);
            if (!refresh && active.TryGetValue(kind, out var current) && !current.Retired && current.Search == key)
            {
                if (current.Paused)
                {
                    current.Paused = false;
                    if (!current.Loading && current.Providers.Any(provider => !provider.Completed && provider.More))
                        current.Work = RunRoundAsync(current, resume: true);
                }
                return Task.FromResult(Snapshot(current));
            }
            foreach (var query in active.Values.Where(query => query.Word != word || query.Kind == kind)) query.Retired = true;
            if (refresh)
            {
                // Switching words permits late cache writes. Refreshing the same search transfers its prefix.
                foreach (var old in queries.Values.Where(query => query.Search == key)) old.ReplacedByRefresh = true;
                foreach (var page in cache.Keys.Where(page => page.Search == key).ToArray()) cache.Remove(page);
            }
            var next = new Query(key, platforms, pages, concurrency, cacheMinutes, refresh);
            queries.Add(next.Id, next); active[kind] = next;
            next.Work = RunRoundAsync(next);
            return Task.FromResult(Snapshot(next));
        }
    }
    public Task<MusicSearchSnapshot> GetAsync(string id, CancellationToken cancellationToken = default)
    { lock (gate) return Task.FromResult(Snapshot(queries[id])); }
    public Task<MusicSearchSnapshot> NextAsync(string id, CancellationToken cancellationToken = default)
    {
        lock (gate)
        {
            var query = queries[id]; query.Accessed = DateTimeOffset.UtcNow;
            if (!query.Retired && !query.Paused && !query.Loading) query.Work = RunRoundAsync(query);
            return Task.FromResult(Snapshot(query));
        }
    }
    internal void Pause(string id)
    {
        lock (gate)
            if (queries.TryGetValue(id, out var query)) query.Paused = true;
    }

    public Task<MusicSearchSnapshot> CancelAsync(string id, CancellationToken cancellationToken = default)
    { lock (gate) { var query = queries[id]; query.Retired = true; return Task.FromResult(Snapshot(query)); } }

    private async Task RunRoundAsync(Query query, bool resume = false)
    {
        lock (gate)
        {
            query.Loading = true;
            if (!resume)
            {
                query.Round++;
                foreach (var provider in query.Providers)
                {
                    provider.Completed = !provider.More;
                    provider.Remaining = query.Pages;
                }
            }
            foreach (var provider in query.Providers) provider.Error = "";
        }
        await Task.Yield();
        try
        {
            bool refresh = query.Refresh && query.Round == 1;
            if (!resume && query.Round == 1 && !refresh && await RestoreAsync(query).ConfigureAwait(false))
                Publish(query);
            var retainedSongs = query.Songs;
            var retainedPlaylists = query.Playlists;
            while (true)
            {
                Provider[] pending;
                lock (gate)
                {
                    pending = query.Providers.Where(provider => !provider.Completed && provider.Error.Length == 0).ToArray();
                    if (query.Paused || query.Retired || stopping || pending.Length == 0)
                    {
                        query.Loading = false;
                        break;
                    }
                }
                // A hidden page may resume while some providers are still settling.
                await Task.WhenAll(pending.Select(provider =>
                    ReadProviderAsync(query, provider, refresh, retainedSongs, retainedPlaylists))).ConfigureAwait(false);
            }
        }
        catch (Exception error)
        {
            lock (gate)
            {
                query.Loading = false;
                foreach (var provider in query.Providers)
                    provider.Error = MusicErrors.ErrorCode(error) ?? "STORAGE_ERROR";
            }
        }
        Publish(query);
    }
    private static void Fuse(Query query, MusicSongRecord[] songs, MusicSearchPlaylistRecord[] playlists)
    {
        var candidates = query.Providers.SelectMany(provider => provider.Items).ToArray();
        if (query.Kind == MusicSearchKind.Songs)
            query.Songs = MusicRankFusion.FuseSongs(candidates, query.Order, CancellationToken.None, songs);
        else query.Playlists = MusicRankFusion.FusePlaylists(candidates, query.Order, CancellationToken.None, playlists);
    }

    private async Task ReadProviderAsync(Query query, Provider provider, bool refresh,
        MusicSongRecord[] retainedSongs, MusicSearchPlaylistRecord[] retainedPlaylists)
    {
        lock (gate) { provider.Loading = true; provider.Error = ""; }
        try
        {
            while (!provider.Completed)
            {
                lock (gate) if (query.Paused || query.Retired || stopping) break;
                var paging = MusicSearchPaging.For(provider.Platform);
                int batch = Math.Min(provider.Remaining, paging.PagesPerRequest * query.Concurrency);
                var chunks = new List<Task<(int Page, MusicSearchPage? Result, Exception? Error)>>();
                for (int offset = 0; offset < batch; offset += paging.PagesPerRequest)
                {
                    int page = provider.Page + offset, count = Math.Min(paging.PagesPerRequest, batch - offset);
                    chunks.Add(ReadChunkAsync(query, provider.Platform, page, count, refresh));
                }
                try
                {
                    // The calls run concurrently, but only a continuous prefix can advance the cursor.
                    foreach (var chunk in chunks)
                    {
                        var (page, receipt, error) = await chunk.ConfigureAwait(false);
                        if (error is not null) throw error;
                        if (receipt is null || page != provider.Page) return;
                        Task save;
                        lock (gate)
                        {
                            var known = provider.Items.Select(item => item.Key).ToHashSet(StringComparer.Ordinal);
                            provider.Items.AddRange(receipt.Items.Where(item => known.Add(item.Key)));
                            provider.Page = receipt.Next;
                            provider.More = receipt.More;
                            provider.Remaining -= receipt.Next - page;
                            provider.Completed = provider.Remaining <= 0 || !provider.More;
                            if (query.Kind == MusicSearchKind.Songs)
                                query.Observations.Add(new(provider.Platform, page, query.Pages, paging.PageSize,
                                    DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), query.Revision, false, "",
                                    receipt.Items.Select(item => item.Song).OfType<MusicSongRecord>().ToArray()));
                            Fuse(query, retainedSongs, retainedPlaylists);
                            save = SavePageAsync(query, provider, page);
                        }
                        Publish(query);
                        await save.ConfigureAwait(false);
                        if (provider.Completed) return;
                    }
                }
                finally { await Task.WhenAll(chunks).ConfigureAwait(false); }
            }
        }
        catch (Exception error)
        {
            string code = MusicErrors.ErrorCode(error) ?? (error is JsonException ? "INVALID_RESPONSE" : "TRANSPORT_ERROR");
            lock (gate)
            {
                provider.Error = code;
            }
        }
        finally { lock (gate) provider.Loading = false; }
    }
    private async Task<(int Page, MusicSearchPage? Result, Exception? Error)> ReadChunkAsync(Query query, string platform, int page, int count, bool refresh)
    {
        try
        {
            lock (gate) if (query.Paused || query.Retired || stopping) return (page, null, null);
            var session = platform is "wy" or "tx" or "kg" ? await sessions.AcquireAsync(platform, CancellationToken.None).ConfigureAwait(false) : null;
            string account = session is null ? "public" : session.Scope + "/" + session.UserId;
            var key = new PageKey(query.Search, platform, page, count, MusicSearchPaging.For(platform).PageSize, account);
            Task<MusicSearchPage> task;
            lock (gate)
            {
                if (query.Paused || query.Retired || stopping) return (page, null, null);
                if (!refresh && cache.TryGetValue(key, out var cached) && cached.Expires > DateTimeOffset.UtcNow) return (page, cached.Page, null);
                // Only the first page has no prior prefix and can cross a refresh while still in flight.
                if (!flights.TryGetValue(key, out var flight) || page > 1 && flight.Owner.ReplacedByRefresh)
                    flights[key] = flight = (query, FetchAsync(key, query, refresh, session));
                task = flight.Work;
            }
            return (page, await task.ConfigureAwait(false), null);
        }
        catch (Exception error) { return (page, null, error); }
    }
    private void PruneExpired()
    {
        var now = DateTimeOffset.UtcNow;
        foreach (var key in cache.Where(item => item.Value.Expires <= now).Select(item => item.Key).ToArray()) cache.Remove(key);
    }
    private async Task<MusicSearchPage> FetchAsync(PageKey key, Query owner, bool refresh, MusicPlatformSession? session)
    {
        await Task.Yield();
        try
        {
            var reply = await catalog.SearchAsync(new(key.Platform, owner.Word, owner.Kind, key.Page, key.Limit, refresh, key.Pages)).ConfigureAwait(false);
            var page = await MusicSearchPage.ReadAsync(reply, key.Platform, owner.Kind, key.Page, songService).ConfigureAwait(false);
            lock (gate)
                if (!closed && !owner.ReplacedByRefresh && (session is null || sessions.IsCurrent(session)))
                {
                    PruneExpired();
                    if (cache.Count >= 64) cache.Remove(cache.MinBy(pair => pair.Value.Expires).Key);
                    cache[key] = new(page, DateTimeOffset.UtcNow.AddMinutes(owner.CacheMinutes));
                }
            return page;
        }
        finally
        {
            lock (gate)
                if (flights.TryGetValue(key, out var flight) && ReferenceEquals(flight.Owner, owner)) flights.Remove(key);
        }
    }
    private static MusicSearchSnapshot Snapshot(Query query)
    {
        int resultCount = query.Kind == MusicSearchKind.Songs ? query.Songs.Length : query.Playlists.Length;
        bool allFailed = resultCount == 0 && query.Providers.Length > 0 && query.Providers.All(provider => provider.Error.Length > 0);
        return new(query.Id, query.Revision, query.Word,
            query.Kind == MusicSearchKind.Songs ? "songs" : "playlists", query.Round, query.Songs, query.Playlists,
            !query.Retired && query.Providers.Any(provider => provider.More), query.Loading,
            query.Providers.Any(provider => provider.Error.Length > 0),
            allFailed ? query.Providers.First(provider => provider.Error.Length > 0).Error : "", query.Retired,
            query.Providers.Select(provider => new MusicSearchPlatformSnapshot(provider.Platform, provider.Page - 1, provider.Items.Count,
                provider.More, provider.Loading, provider.Error)).ToArray(), query.Observations.ToArray());
    }
    private void Publish(Query query)
    {
        MusicSearchSnapshot snapshot;
        lock (gate) { query.Revision++; snapshot = Snapshot(query); }
        Changed?.Invoke(snapshot);
        if (query.Kind == MusicSearchKind.Songs && !query.Loading) MatchingObserved?.Invoke(snapshot);
    }
    public void Invalidate(string? platform = null)
    {
        lock (gate)
        {
            foreach (var query in queries.Values.Where(query => platform is null || query.Order.Contains(platform))) query.Retired = true;
            foreach (var key in cache.Keys.Where(key => platform is null || key.Platform == platform).ToArray()) cache.Remove(key);
        }
    }
    internal void ClearMemoryCache() { lock (gate) cache.Clear(); }
    internal object GetCacheStats() { lock (gate) { PruneExpired(); return new { entryCount = cache.Count, activeQueries = active.Count, closed }; } }
}
