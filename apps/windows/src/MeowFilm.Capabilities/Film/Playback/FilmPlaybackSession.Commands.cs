using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;
using MeowFilm.Media;
using MeowFilm.Capabilities.Film.PlaybackCache;
using CacheSource = MeowFilm.Capabilities.Film.PlaybackCache.FilmVideoSource;
using System.Text.Json;

namespace MeowFilm.Capabilities;

public sealed partial class FilmPlaybackSession
{
    private const long ShortVideoPreloadMaxBytes = 200L * 1024 * 1024;
    private sealed class ShortVideoPrewarm(Input input, CancellationToken connectionToken)
    {
        internal readonly Input Anchor = input;
        internal readonly CancellationTokenSource Lifetime = CancellationTokenSource.CreateLinkedTokenSource(connectionToken);
        internal readonly HashSet<int> CompletedDirections = [];
        internal readonly HashSet<int> FailedDirections = [];
        internal bool Running;
        internal DateTimeOffset RetryAfter;
    }

    private sealed record FilmPrefetchedNeighbor(string OccurrenceId, string CandidateId, string RouteKey, string Mode,
        int Season, int Episode, int GlobalEpisode, string Kind, JsonElement ProbeMeta, FilmSourceInfo SourceInfo,
        IReadOnlyList<FilmPlaybackCandidate> Candidates)
    {
        internal static FilmPrefetchedNeighbor Read(JsonElement raw)
        {
            var intent = FilmJson.Member(raw, "intent");
            return new(FilmJson.RequiredText(raw, "occurrenceId"), FilmJson.RequiredText(raw, "candidateId"),
                FilmJson.Text(raw, "routeKey"), FilmJson.Text(raw, "mode"), FilmJson.Integer(intent, "season") ?? 0,
                FilmJson.Integer(intent, "episode") ?? 0, FilmJson.Integer(intent, "globalEpisode") ?? 0,
                FilmJson.Text(intent, "kind"), FilmJson.Member(raw, "probeMeta"),
                FilmSourceInfo.Read(FilmJson.Member(raw, "sourceInfo")), PlayPayloadResolver.Read(FilmJson.Member(raw, "play")));
        }
    }

    private ShortVideoPrewarm? shortVideoPrewarm;
    private int shortVideoSwipeDirection;
    internal Task TogglePlaybackAsync() => SetDesiredPlayingAsync(!DesiredPlaying);
    internal Task SetDesiredPlayingAsync(bool playing) => SetPausedAsync(!playing);
    internal Task<JsonElement> PrefetchPlayAsync(Guid sessionId, int direction = 1, CancellationToken token = default)
    {
        if (rpc is null || connection is null) return Task.FromException<JsonElement>(new FilmPlaybackException("STALE_SESSION"));
        return rpc.CallAsync("play.prefetch", new { sessionId = sessionId.ToString(), direction }, token);
    }

    private static bool IsLocalProgressiveCenc(Uri address) => address.Scheme == Uri.UriSchemeHttp &&
        address.Host == "127.0.0.1" && address.Port > 0 &&
        System.Text.RegularExpressions.Regex.IsMatch(address.AbsolutePath, @"^/cenc/[A-Za-z0-9_-]{32}/[A-Za-z0-9_-]{32}/stream\.mp4$");

    private bool CanCache(bool direct, JsonElement probe, Uri? address = null) => videoCache.Enabled &&
        (direct && (probe.ValueKind is JsonValueKind.Null or JsonValueKind.Undefined ||
            (FilmJson.Bool(probe, "acceptRanges") && HasPositiveLength(probe))) || address is not null && IsLocalProgressiveCenc(address));

    private static bool HasPositiveLength(JsonElement probe) =>
        FilmJson.Member(probe, "totalBytes") is { ValueKind: JsonValueKind.Number } length &&
        length.TryGetInt64(out long total) && total > 0;

    private static int? ShortVideoDirection(FilmPlaybackSnapshot state, string? action) =>
        state.Player.ShortVideo ? action switch { "next" => 1, "previous" => -1, _ => null } : null;

    private static long? ProbeTotalBytes(JsonElement probe) =>
        FilmJson.Member(probe, "totalBytes") is { ValueKind: JsonValueKind.Number } length &&
        length.TryGetInt64(out long size) && size > 0 ? size : null;

    internal long? TryGetCurrentEpisodeTotalBytes() => current is { } input
        ? input.TotalBytes > 0 ? input.TotalBytes : (input.EntityId is { } id ? videoCache.TryGetTotalBytes(id) : null)
            ?? input.ProbeTotalBytes ?? (media.Identity == input.OccurrenceId ? media.FileSizeBytes : null)
        : null;

    internal object GetShortVideoPreloadSnapshot()
    {
        var ring = media.GetShortVideoRingSnapshot();
        return new
        {
            currentEpisodeTotalBytes = TryGetCurrentEpisodeTotalBytes(),
            residentWarmSlotCount = ring.ResidentWarmSlotCount,
            warmSlotOffsets = ring.WarmSlotOffsets,
            evictionContext = videoCache.GetShortVideoEvictionSnapshot()
        };
    }

    private int CurrentEpisodeOrder(FilmPlaybackSnapshot state)
    {
        var item = state.Player.Current;
        var items = page?.Episodes;
        int index = items?.ToList().FindIndex(row => row.IsPlaying) ?? -1;
        if (index < 0) index = items?.ToList().FindIndex(row => row.IsSelected) ?? -1;
        int order = FilmVideoDiskCache.EpisodeOrder(item?.Season ?? state.Player.ActiveSeason ?? 0,
            item?.Episode ?? state.Player.ActiveEpisode ?? 0, item?.GlobalEpisode ?? 0, Math.Max(1, index + 1));
        if (item?.Episode is null && item?.GlobalEpisode is null && index >= 0) return index + 1;
        return order;
    }

    private async Task RegisterCurrentShortVideoEntityAsync(FilmPlaybackSnapshot state, Input input, int episodeOrder,
        int direction, CancellationToken token, string? replacedEntityId = null)
    {
        if (!state.Player.ShortVideo) return;
        if (direction != 0) shortVideoSwipeDirection = direction;
        await videoCache.EnterShortVideoSessionAsync(state.SessionId, state.TargetId, episodeOrder, shortVideoSwipeDirection, token);
        if (!videoCache.Enabled) return;
        if (input.EntityId is { } entityId)
            await videoCache.RegisterShortVideoEntityAsync(state.SessionId, entityId, episodeOrder, true, replacedEntityId, token);
    }

    internal void RecordCurrentShortVideoPausedPosition(bool eofReached = false)
    {
        if (snapshot is not { Player.ShortVideo: true } state || current is not { Started: true } input) return;
        int order = CurrentEpisodeOrder(state);
        double pos = HasOutput ? Position : input.LastConfirmedPosition;
        double dur = HasOutput ? Duration : 0;
        videoCache.RecordShortVideoPausedPosition(state.SessionId, order, input.EntityId, pos, dur, eofReached);
    }

    internal double? TryGetShortVideoResumePosition(int episodeOrder, int? slotDirection = null)
    {
        if (slotDirection is { } dir && media.TryGetShortVideoSlotProgress(dir) is { Position: > 0.5 } slotProgress)
            return slotProgress.Position;
        if (snapshot is { } state && videoCache.TryGetShortVideoPausedPosition(state.SessionId, episodeOrder) is { PositionSeconds: > 0.5 } cached)
            return cached.PositionSeconds;
        return null;
    }

    internal (double Position, double Duration)? TryGetShortVideoSlotDisplayProgress(int direction, int episodeOrder)
    {
        if (media.TryGetShortVideoSlotProgress(direction) is { } slotProgress &&
            (slotProgress.Position > 0 || slotProgress.Duration > 0))
            return slotProgress;
        if (snapshot is { } state && videoCache.TryGetShortVideoPausedPosition(state.SessionId, episodeOrder) is { PositionSeconds: > 0.5 } cached)
            return (cached.PositionSeconds, cached.DurationSeconds);
        return null;
    }

    private int ResolveNeighborEpisodeOrder(FilmPlaybackPage targetPage, FilmPlaybackSnapshot state, int direction)
    {
        var items = targetPage.Episodes;
        int selectedIndex = -1;
        for (int i = 0; i < items.Count; i++)
            if (items[i].IsPlaying) { selectedIndex = i; break; }
        if (selectedIndex < 0)
            for (int i = 0; i < items.Count; i++)
                if (items[i].IsSelected) { selectedIndex = i; break; }
        int targetIndex = selectedIndex + direction;
        if (selectedIndex >= 0 && targetIndex >= 0 && targetIndex < items.Count)
        {
            var neighbor = items[targetIndex];
            int season = neighbor.Season ?? state.Player.ActiveSeason ?? 0;
            int episode = neighbor.Number ?? 0;
            return FilmVideoDiskCache.EpisodeOrder(season, episode, 0, targetIndex + 1);
        }
        return Math.Max(1, CurrentEpisodeOrder(state) + direction);
    }

    private void ExitShortVideoSession(Guid sessionId)
    {
        CancelShortVideoPrefetch();
        shortVideoSwipeDirection = 0;
        _ = Track(videoCache.ExitShortVideoSessionAsync(sessionId));
    }

    private void ConsiderShortVideoPrewarm()
    {
        if (snapshot is not { Player.ShortVideo: true } state || current is not { Started: true } input ||
            connection is not { Revoked.IsCancellationRequested: false } activeConnection || rpc is not { } client ||
            page is not { } activePage || !presenting || closing is not null || !HasOutput ||
            state.Player.Current?.OccurrenceId != input.RuntimeOccurrenceId) return;
        if (TryGetCurrentEpisodeTotalBytes() is > ShortVideoPreloadMaxBytes) return;
        var work = shortVideoPrewarm;
        if (work is not null && !ReferenceEquals(work.Anchor, input)) { CancelShortVideoPrefetch(); work = null; }
        if (work is null) shortVideoPrewarm = work = new(input, activeConnection.Revoked);
        if (work.Running || work.CompletedDirections.Count + work.FailedDirections.Count == 2 || work.RetryAfter > DateTimeOffset.UtcNow) return;
        work.Running = true;
        _ = Track(StartShortVideoPrefetch(work, state, activePage, client, activeConnection), notifyError: false);
    }

    private async Task StartShortVideoPrefetch(ShortVideoPrewarm work, FilmPlaybackSnapshot state,
        FilmPlaybackPage activePage, Transport client, RuntimeConnection activeConnection)
    {
        var token = work.Lifetime.Token;
        int activeDirection = 0;
        try
        {
            int currentOrder = CurrentEpisodeOrder(state);
            await RegisterCurrentShortVideoEntityAsync(state, work.Anchor, currentOrder, 0, token);
            token.ThrowIfCancellationRequested();
            var currentSize = TryGetCurrentEpisodeTotalBytes();
            if (currentSize is null || currentSize > ShortVideoPreloadMaxBytes) return;
            int first = shortVideoSwipeDirection < 0 ? -1 : 1;
            foreach (int direction in new[] { first, -first })
            {
                token.ThrowIfCancellationRequested();
                activeDirection = direction;
                if (work.CompletedDirections.Contains(direction) || work.FailedDirections.Contains(direction)) continue;
                if (direction > 0 ? !activePage.CanNext : !activePage.CanPrevious)
                {
                    work.CompletedDirections.Add(direction);
                    continue;
                }
                var items = activePage.Episodes;
                int index = items.ToList().FindIndex(row => row.IsPlaying);
                if (index < 0) index = items.ToList().FindIndex(row => row.IsSelected);
                int neighborIndex = index + direction;
                var neighbor = index >= 0 && neighborIndex >= 0 && neighborIndex < items.Count ? items[neighborIndex] : null;
                string kind = state.Work.Kind == "movie" ? "movie" : "tv";
                bool allowLocalCache = !(state.Player.Current is null && state.Player.History is { HasSourceBinding: false });
                if (allowLocalCache && neighbor?.Number is int episode && episode > 0)
                {
                    int season = neighbor.Season ?? state.Player.ActiveSeason ?? 0;
                    var fullyCached = await videoCache.TryFindFullyCachedEpisodeEntityAsync(state.TargetId, kind, season,
                        episode, 0, ShortVideoPreloadMaxBytes, token, state.Player.Current?.CandidateId, business.CachedPreferences);
                    if (fullyCached is { } local)
                    {
                        if (local.Identity.EntityId != work.Anchor.EntityId)
                        {
                            int neighborOrder = FilmVideoDiskCache.EpisodeOrder(season, episode, local.Record.GlobalEpisode, neighborIndex + 1);
                            await videoCache.RegisterShortVideoEntityAsync(state.SessionId, local.Identity.EntityId,
                                neighborOrder, false, null, token);
                            var address = await videoCache.OpenPendingAsync(local, activeConnection.Revoked, null, null);
                            videoCache.InstallStandbyDeferred(local.Identity.EntityId);
                            var candidate = new FilmPlaybackCandidate(local.Record.CandidateId, address,
                                new Dictionary<string, string>(), new Uri(local.Record.DisplayUrl));
                            double savedPos = videoCache.TryGetShortVideoPausedPosition(state.SessionId, neighborOrder)?.PositionSeconds ?? 0;
                            await media.PrebufferShortVideoAsync(direction, local.Identity.EntityId, [candidate], true, token, savedPos);
                        }
                        work.CompletedDirections.Add(direction);
                        continue;
                    }
                }
                var raw = await PrefetchPlayAsync(state.SessionId, direction, activeConnection.Revoked);
                token.ThrowIfCancellationRequested();
                if (!FilmJson.Bool(raw, "available"))
                {
                    work.CompletedDirections.Add(direction);
                    continue;
                }
                var prefetched = FilmPrefetchedNeighbor.Read(raw);
                var candidates = prefetched.Candidates;
                FilmVideoIdentity? boundedIdentity = null;
                CacheSource? boundedSource = null;
                if (candidates.Count > 0 && CanCache(IsDirectPlay(raw, candidates), prefetched.ProbeMeta, candidates[0].Address))
                {
                    var firstCandidate = candidates[0];
                    bool localCenc = IsLocalProgressiveCenc(firstCandidate.Address);
                    bool associate = !localCenc && prefetched.RouteKey.Length > 0;
                    var source = new CacheSource(firstCandidate.Address, firstCandidate.Headers, localCenc ? "" : prefetched.RouteKey, firstCandidate.DisplayAddress);
                    var identity = await TryIdentifyAsync(source, activeConnection.Revoked, associate, allowFailover: true);
                    token.ThrowIfCancellationRequested();
                    if (identity is not null)
                    {
                        boundedIdentity = identity;
                        boundedSource = source;
                        int order = FilmVideoDiskCache.EpisodeOrder(prefetched.Season, prefetched.Episode,
                            prefetched.GlobalEpisode, currentOrder + direction);
                        string scope = prefetched.Mode == "direct" ? $"direct:{prefetched.CandidateId}" : kind == "movie"
                            ? "movie" : $"tv:s{prefetched.Season}:e{prefetched.Episode}";
                        await videoCache.RecordEpisodeEntityAsync(new(state.TargetId, scope, identity.EntityId, kind,
                            prefetched.Season, prefetched.Episode, prefetched.GlobalEpisode, prefetched.CandidateId, source.RouteKey,
                            prefetched.SourceInfo.Quality, prefetched.SourceInfo.Pan ?? "", prefetched.SourceInfo.SourceKey,
                            prefetched.SourceInfo.SourceLabel, "", "", neighbor?.Path ?? "", neighbor?.OriginalName ?? "",
                            (firstCandidate.DisplayAddress ?? firstCandidate.Address).AbsoluteUri, 0, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()), token);
                        await videoCache.RegisterShortVideoEntityAsync(state.SessionId, identity.EntityId, order, false, null, token);
                        if (associate)
                            await client.CallAsync("play.resolve", new Dictionary<string, object?>
                            {
                                ["sessionId"] = state.SessionId.ToString(), ["mode"] = "smart", ["action"] = "route.identity",
                                ["routeKey"] = source.RouteKey, ["entityId"] = identity.EntityId,
                                ["probeMeta"] = new { contentType = identity.ContentType, totalBytes = identity.TotalBytes, acceptRanges = true }
                            }, activeConnection.Revoked);
                        var cached = new List<FilmPlaybackCandidate>(candidates.Count)
                        {
                            firstCandidate with { Address = await videoCache.OpenAsync(identity, source, token) }
                        };
                        for (int i = 1; i < candidates.Count; i++) cached.Add(candidates[i]);
                        candidates = cached;
                    }
                }
                if (candidates.Count == 0) continue;
                string occurrenceId = boundedIdentity is not null && IsLocalProgressiveCenc(prefetched.Candidates[0].Address)
                    ? boundedIdentity.EntityId : prefetched.OccurrenceId;
                int prefetchedOrder = FilmVideoDiskCache.EpisodeOrder(prefetched.Season, prefetched.Episode,
                    prefetched.GlobalEpisode, currentOrder + direction);
                double prefetchedSavedPos = videoCache.TryGetShortVideoPausedPosition(state.SessionId, prefetchedOrder)?.PositionSeconds ?? 0;
                await media.PrebufferShortVideoAsync(direction, occurrenceId, candidates, false, token, prefetchedSavedPos);
                if (boundedIdentity is not null && boundedSource is not null &&
                    !videoCache.IsFullyCached(boundedIdentity.EntityId))
                    await videoCache.PrefetchBoundedAsync(boundedIdentity, boundedSource, token: token);
                work.CompletedDirections.Add(direction);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error) when (IsStaleOrCancelled(Code(error)) || token.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (error is HttpRequestException or IOException || Code(error) is "NETWORK_ERROR" or "UPSTREAM_UNAVAILABLE")
                work.RetryAfter = DateTimeOffset.UtcNow.AddSeconds(3);
            else if (activeDirection != 0)
                work.FailedDirections.Add(activeDirection);
            DebugLog.Warn(DebugCategories.FilmPlayback, "session", "shortvideo.prebuffer_failed", error: error);
        }
        finally { work.Running = false; }
    }

    internal void CancelShortVideoPrefetch()
    {
        var work = shortVideoPrewarm;
        shortVideoPrewarm = null;
        if (work is not null)
        {
            work.Lifetime.Cancel();
            work.Lifetime.Dispose();
        }
    }

    internal void MuteShortVideoOutputForSlide(string? occurrenceId) =>
        media.MuteOutputForShortVideoSlide(occurrenceId);
}
