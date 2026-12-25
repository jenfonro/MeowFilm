using System.Text.Json;
namespace MeowFilm.Capabilities;

public sealed partial class FilmPlaybackSession
{
    private CancellationTokenSource? shortVideoPrefetchCts;
    internal Task TogglePlaybackAsync() => SetDesiredPlayingAsync(!DesiredPlaying);
    internal Task SetDesiredPlayingAsync(bool playing)
    {
        Volatile.Write(ref desiredPlaying, playing ? 1 : 0); media.SetDesiredPaused(!playing); NotifyMedia(); return Task.CompletedTask;
    }
    internal Task<JsonElement> PrefetchPlayAsync(Guid sessionId, int direction = 1, CancellationToken token = default)
    {
        if (rpc is null || connection is null) return Task.FromException<JsonElement>(new FilmPlaybackException("STALE_SESSION"));
        return rpc.CallAsync("play.prefetch", new { sessionId = sessionId.ToString(), direction }, token);
    }
    internal void StartShortVideoPrefetch(Guid sessionId, string anchorOccurrenceId)
    {
        CancelShortVideoPrefetch(); var cts = CancellationTokenSource.CreateLinkedTokenSource(connection!.Revoked); shortVideoPrefetchCts = cts;
        _ = Track(PrefetchCoreAsync(cts.Token), notifyError: false);
        async Task PrefetchCoreAsync(CancellationToken ct)
        {
            var raw = await PrefetchPlayAsync(sessionId, direction: 1, ct);
            if (!ct.IsCancellationRequested && snapshot?.Player.ShortVideo == true && current?.OccurrenceId == anchorOccurrenceId && FilmJson.Bool(raw, "available"))
            { string nextOccurrenceId = FilmJson.RequiredText(raw, "occurrenceId"); var candidates = PlayPayloadResolver.Read(FilmJson.Member(raw, "play")); if (nextOccurrenceId.Length > 0 && candidates.Count > 0) await media.PrebufferShortVideoAsync(nextOccurrenceId, candidates, ct); }
        }
    }
    internal void CancelShortVideoPrefetch() { shortVideoPrefetchCts?.Cancel(); shortVideoPrefetchCts?.Dispose(); shortVideoPrefetchCts = null; }
}
