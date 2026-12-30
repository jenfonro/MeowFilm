using MeowFilm.Media;
using CacheSource = MeowFilm.Capabilities.Film.PlaybackCache.FilmVideoSource;
using System.Text.Json;
namespace MeowFilm.Capabilities;

public sealed partial class FilmPlaybackSession
{
    private CancellationTokenSource? shortVideoPrefetchCts;
    internal Task TogglePlaybackAsync() => SetDesiredPlayingAsync(!DesiredPlaying);
    internal Task SetDesiredPlayingAsync(bool playing)
    {
        if (HasOutput) return SetPausedAsync(!playing);
        Volatile.Write(ref desiredPlaying, playing ? 1 : 0);
        media.SetDesiredPaused(!playing);
        if (playing && !IsTransitioning && page is { CanPlay: true } activePage) return PlayAsync(activePage);
        NotifyMedia();
        return Task.CompletedTask;
    }
    internal Task<JsonElement> PrefetchPlayAsync(Guid sessionId, int direction = 1, CancellationToken token = default)
    {
        if (rpc is null || connection is null) return Task.FromException<JsonElement>(new FilmPlaybackException("STALE_SESSION"));
        return rpc.CallAsync("play.prefetch", new { sessionId = sessionId.ToString(), direction }, token);
    }
    internal void StartShortVideoPrefetch(Guid sessionId, string anchorOccurrenceId)
    {
        CancelShortVideoPrefetch(); var activeConnection = connection; var owner = sessionOwner;
        if (activeConnection is null || owner is null || !presenting || closing is not null || activeConnection.Revoked.IsCancellationRequested) return;
        var cts = CancellationTokenSource.CreateLinkedTokenSource(activeConnection.Revoked); shortVideoPrefetchCts = cts;
        _ = Track(PrefetchCoreAsync(cts.Token), notifyError: false);
        async Task PrefetchCoreAsync(CancellationToken ct)
        {
            try
            {
                var raw = await PrefetchPlayAsync(sessionId, direction: 1, ct);
                if (!ct.IsCancellationRequested && ReferenceEquals(owner, sessionOwner) && presenting && closing is null &&
                    snapshot?.Player.ShortVideo == true && current?.OccurrenceId == anchorOccurrenceId && FilmJson.Bool(raw, "available"))
                {
                    string nextOccurrenceId = FilmJson.RequiredText(raw, "occurrenceId");
                    var candidates = PlayPayloadResolver.Read(FilmJson.Member(raw, "play"));
                    string routeKey = FilmJson.Text(raw, "routeKey");
                    if (routeKey.Length > 0 && CanCache(IsDirectPlay(raw, candidates), FilmJson.Member(raw, "probeMeta")))
                    {
                        var cached = new List<FilmPlaybackCandidate>(candidates.Count);
                        for (int index = 0; index < candidates.Count; index++)
                        {
                            var candidate = candidates[index];
                            var source = new CacheSource(candidate.Address, candidate.Headers, routeKey);
                            var identity = await TryIdentifyAsync(source, ct, index == 0, allowFailover: false);
                            if (identity is null) { cached.Add(candidate); continue; }
                            cached.Add(candidate with { Address = await videoCache.OpenAsync(identity, source, ct) });
                            if (index == 0)
                            {
                                await rpc!.CallAsync("play.resolve", new Dictionary<string, object?>
                                {
                                    ["sessionId"] = sessionId.ToString(), ["mode"] = "smart", ["action"] = "route.identity",
                                    ["routeKey"] = routeKey, ["entityId"] = identity.EntityId,
                                    ["probeMeta"] = new { contentType = identity.ContentType, totalBytes = identity.TotalBytes, acceptRanges = true }
                                }, ct);
                            }
                        }
                        candidates = cached;
                    }
                    if (nextOccurrenceId.Length > 0 && candidates.Count > 0)
                        await media.PrebufferShortVideoAsync(nextOccurrenceId, candidates, ct);
                }
            }
            catch (Exception error) when (IsInactiveOwner(owner) && IsStaleOrCancelled(Code(error))) { }
        }
    }
    internal void CancelShortVideoPrefetch() { shortVideoPrefetchCts?.Cancel(); shortVideoPrefetchCts?.Dispose(); shortVideoPrefetchCts = null; }
}
