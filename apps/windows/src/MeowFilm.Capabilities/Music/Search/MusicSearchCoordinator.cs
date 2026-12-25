using System.Text.Json;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;

namespace MeowFilm.Capabilities.Search;

/// <summary>Semantic search flights and policy-configured page cache. Retired queries stop scheduling, never cancel dispatched reads.</summary>
public sealed partial class MusicSearchCoordinator : IAsyncDisposable
{
    private sealed record PageKey(string Query, MusicSearchKind Kind, string Platform, int Page, int Pages, int Limit, string Signature);
    private sealed record CachedPage(MusicSearchPage Page, DateTimeOffset Expires);
    private sealed class Provider(string platform)
    {
        internal string Platform = platform;
        internal int Page = 1;
        internal bool More = true, Loading;
        internal string Error = "";
        internal readonly List<SearchCandidate> Items = [];
    }
    private sealed class Query(string word, MusicSearchKind kind, string[] order, int pages, int concurrency, int cacheMinutes, string signature)
    {
        internal string Id = Guid.NewGuid().ToString("N"), Word = word, Signature = signature;
        internal MusicSearchKind Kind = kind;
        internal string[] Order = order;
        internal int Pages = pages, Concurrency = concurrency, CacheMinutes = cacheMinutes, Round;
        internal long Revision;
        internal DateTimeOffset Accessed = DateTimeOffset.UtcNow;
        internal readonly List<MusicSearchObservation> Observations = [];
        internal bool Retired, Loading;
        internal Provider[] Providers = order.Select(platform => new Provider(platform)).ToArray();
        internal MusicSongRecord[] Songs = [];
        internal MusicSearchPlaylistRecord[] Playlists = [];
        internal Task Work = Task.CompletedTask;
    }
    private readonly MusicPlatformCatalog catalog;
    private readonly MusicCatalogSongs songs;
    private readonly IMusicPlatformSessionSource sessions;
    private readonly object gate = new();
    private readonly Dictionary<string, Query> queries = [];
    private readonly Dictionary<MusicSearchKind, Query> active = [];
    private readonly Dictionary<PageKey, CachedPage> cache = [];
    private readonly Dictionary<PageKey, Task<MusicSearchPage>> flights = [];
    private readonly Dictionary<string, DateTimeOffset> rateLimitedUntil = new(StringComparer.Ordinal);
    private static readonly TimeSpan RateLimitCooldown = TimeSpan.FromSeconds(60);
    private bool stopping, closed;
    internal MusicSearchCoordinator(MusicPlatformCatalog catalog, MusicSongService songs, IMusicPlatformSessionSource sessions) =>
        (this.catalog, this.songs, this.sessions) = (catalog, new(songs), sessions);
    public event Action<MusicSearchSnapshot>? Changed;
    internal event Action<MusicSearchSnapshot>? MatchingObserved;

    internal Task<MusicSearchSnapshot> StartAdmittedAsync(string keyword, string kindName, string[] platforms,
        int pages, int concurrency, int cacheMinutes, bool refresh, CancellationToken cancellationToken,
        string signature = "")
    {
        cancellationToken.ThrowIfCancellationRequested();
        var kind = kindName switch { "songs" => MusicSearchKind.Songs, "playlists" => MusicSearchKind.Playlists,
            _ => throw new MusicLibraryException("INVALID_REQUEST") };
        string word = keyword.Trim();
        MusicRules.Require(word.Length > 0 && pages > 0 && concurrency > 0 && cacheMinutes is >= 1 and <= 1440);
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(closed || stopping, this);
            foreach (var old in queries.Values.Where(query => query.Retired && query.Work.IsCompleted && query.Accessed.AddMinutes(query.CacheMinutes) < DateTimeOffset.UtcNow).ToArray()) queries.Remove(old.Id);
            string identity = signature + "/" + string.Join(",", platforms) + "/" + pages + "/" + concurrency;
            if (!refresh && active.TryGetValue(kind, out var current) && !current.Retired && current.Word == word && current.Signature == identity)
                return Task.FromResult(Snapshot(current));
            foreach (var query in active.Values.Where(query => query.Word != word || query.Kind == kind)) query.Retired = true;
            var next = new Query(word, kind, platforms, pages, concurrency, cacheMinutes, identity);
            queries.Add(next.Id, next); active[kind] = next;
            next.Work = RunRoundAsync(next, refresh);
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
            if (!query.Retired && !query.Loading) query.Work = RunRoundAsync(query, false);
            return Task.FromResult(Snapshot(query));
        }
    }
    public Task<MusicSearchSnapshot> CancelAsync(string id, CancellationToken cancellationToken = default)
    { lock (gate) { var query = queries[id]; query.Retired = true; return Task.FromResult(Snapshot(query)); } }

    private async Task RunRoundAsync(Query query, bool refresh)
    {
        lock (gate)
        {
            query.Loading = true; query.Round++;
            foreach (var provider in query.Providers)
            {
                if (IsRateLimited(provider.Platform))
                {
                    provider.More = false;
                    if (provider.Items.Count == 0 && provider.Error.Length == 0) provider.Error = "RATE_LIMITED";
                    continue;
                }
                provider.Error = "";
            }
        }
        await Task.Yield();
        try
        {
            await Task.WhenAll(query.Providers.Where(provider => provider.More).Select(provider => ReadProviderAsync(query, provider, refresh))).ConfigureAwait(false);
            lock (gate)
            {
                var candidates = query.Providers.SelectMany(provider => provider.Items).ToArray();
                if (query.Kind == MusicSearchKind.Songs)
                    query.Songs = MusicRankFusion.FuseSongs(candidates, query.Order, CancellationToken.None, query.Round > 1 ? query.Songs : null);
                else query.Playlists = MusicRankFusion.FusePlaylists(candidates, query.Order, CancellationToken.None, query.Round > 1 ? query.Playlists : null);
            }
        }
        finally { lock (gate) query.Loading = false; Publish(query); }
    }
    private async Task ReadProviderAsync(Query query, Provider provider, bool refresh)
    {
        lock (gate) { provider.Loading = true; provider.Error = ""; }
        try
        {
            int remaining = query.Pages;
            while (remaining > 0)
            {
                lock (gate) if (query.Retired || stopping || !provider.More) break;
                var paging = MusicSearchPaging.For(provider.Platform);
                int batch = Math.Min(remaining, paging.PagesPerRequest * query.Concurrency);
                var chunks = new List<Task<(int Page, MusicSearchPage? Result)>>();
                for (int offset = 0; offset < batch; offset += paging.PagesPerRequest)
                {
                    int page = provider.Page + offset, count = Math.Min(paging.PagesPerRequest, batch - offset);
                    chunks.Add(ReadChunkAsync(query, provider.Platform, page, count, refresh));
                }
                var receipts = await Task.WhenAll(chunks).ConfigureAwait(false);
                Exception? firstFailure = null;
                lock (gate)
                {
                    foreach (var (page, receipt) in receipts.OrderBy(receipt => receipt.Page))
                    {
                        if (receipt is null) { firstFailure ??= new InvalidOperationException("Search page failed."); break; }
                        if (!provider.More || page != provider.Page) break;
                        var known = provider.Items.Select(item => item.Key).ToHashSet(StringComparer.Ordinal);
                        provider.Items.AddRange(receipt.Items.Where(item => known.Add(item.Key)));
                        provider.Page = receipt.Next; provider.More = receipt.More;
                        if (query.Kind == MusicSearchKind.Songs)
                            query.Observations.Add(new(provider.Platform, page, query.Pages, MusicSearchPaging.For(provider.Platform).PageSize,
                                DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), query.Revision, false, "", receipt.Items.Select(item => item.Song).OfType<MusicSongRecord>().ToArray()));
                    }
                    if (query.Round == 1)
                    {
                        var candidates = query.Providers.SelectMany(state => state.Items).ToArray();
                        if (query.Kind == MusicSearchKind.Songs) query.Songs = MusicRankFusion.FuseSongs(candidates, query.Order, CancellationToken.None);
                        else query.Playlists = MusicRankFusion.FusePlaylists(candidates, query.Order, CancellationToken.None);
                    }
                }
                if (firstFailure is not null) throw firstFailure;
                remaining -= batch;
                Publish(query);
            }
        }
        catch (Exception error)
        {
            string code = MusicErrors.ErrorCode(error) ?? (error is JsonException ? "INVALID_RESPONSE" : "TRANSPORT_ERROR");
            lock (gate)
            {
                provider.Error = code;
                if (code == "RATE_LIMITED")
                {
                    rateLimitedUntil[provider.Platform] = DateTimeOffset.UtcNow.Add(RateLimitCooldown);
                    provider.More = false;
                }
            }
        }
        finally { lock (gate) provider.Loading = false; }
    }
    private async Task<(int Page, MusicSearchPage? Result)> ReadChunkAsync(Query query, string platform, int page, int count, bool refresh)
    {
        var session = platform is "wy" or "tx" or "kg" ? await sessions.AcquireAsync(platform, CancellationToken.None).ConfigureAwait(false) : null;
        string account = session is null ? "public" : session.Scope + "/" + session.UserId;
        var key = new PageKey(query.Word, query.Kind, platform, page, count, MusicSearchPaging.For(platform).PageSize, query.Signature + "/" + account);
        Task<MusicSearchPage> task;
        lock (gate)
        {
            if (query.Retired || stopping) return (page, null);
            if (!refresh && cache.TryGetValue(key, out var cached) && cached.Expires > DateTimeOffset.UtcNow) return (page, cached.Page);
            if (!flights.TryGetValue(key, out task!)) flights[key] = task = FetchAsync(key, query.CacheMinutes, refresh, session);
        }
        return (page, await task.ConfigureAwait(false));
    }
    private async Task<MusicSearchPage> FetchAsync(PageKey key, int cacheMinutes, bool refresh, MusicPlatformSession? session)
    {
        await Task.Yield();
        try
        {
            var reply = await catalog.SearchAsync(new(key.Platform, key.Query, key.Kind, key.Page, key.Limit, refresh, key.Pages)).ConfigureAwait(false);
            if (key.Kind == MusicSearchKind.Songs) reply = await songs.AdoptAsync(reply, MusicPlatformSongShape.Page).ConfigureAwait(false);
            var page = MusicSearchPage.Read(reply, key.Platform, key.Kind, key.Page);
            lock (gate)
                if (!closed && (session is null || sessions.IsCurrent(session))) cache[key] = new(page, DateTimeOffset.UtcNow.AddMinutes(cacheMinutes));
            return page;
        }
        finally { lock (gate) flights.Remove(key); }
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
    private bool IsRateLimited(string platform)
    {
        if (!rateLimitedUntil.TryGetValue(platform, out var until)) return false;
        if (until > DateTimeOffset.UtcNow) return true;
        rateLimitedUntil.Remove(platform);
        return false;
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
    internal object GetCacheStats() { lock (gate) return new { entryCount = cache.Count, activeQueries = active.Count, closed }; }
}
