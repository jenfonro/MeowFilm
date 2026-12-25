using MeowFilm.Core.Debug;

namespace MeowFilm.Media;

public sealed partial class FilmPlayback
{
    public void SetShortVideoEnabled(bool enabled)
    {
        shortVideo = enabled;
        if (!enabled) _ = Task.Run(DrainShortVideoRingAsync);
    }

    public Task PrebufferShortVideoAsync(string occurrenceId, IReadOnlyList<FilmPlaybackCandidate> candidates, CancellationToken token = default) => Task.Run(async () =>
    {
        if (!shortVideo || disposed || string.IsNullOrWhiteSpace(occurrenceId) || candidates.Count == 0) return;
        var activeTarget = Volatile.Read(ref target); if (activeTarget is null) return;
        lock (ringGate)
        {
            if (Volatile.Read(ref current)?.Identity == occurrenceId || Volatile.Read(ref pending)?.Identity == occurrenceId || shortVideoRing.ContainsKey(occurrenceId) || shortVideoPrebuffering.ContainsKey(occurrenceId)) return;
            shortVideoPrebuffering[occurrenceId] = CancellationTokenSource.CreateLinkedTokenSource(token);
        }
        Session? session = null; CancellationTokenSource? prebufferCts;
        lock (ringGate) prebufferCts = shortVideoPrebuffering[occurrenceId];
        try
        {
            session = CreateSession(occurrenceId, activeTarget, CancellationToken.None);
            using var waitCts = CancellationTokenSource.CreateLinkedTokenSource(session.Token, prebufferCts.Token);
            foreach (var candidate in candidates)
            {
                await InitializeSessionAsync(session, activeTarget, candidate, 0);
                session.SelectedCandidate = candidate; session.Loaded = false;
                session.Renderer!.ResetFirstPresent(); StartEventLoop(session);
                Command(session.Handle, "loadfile", candidate.Address.AbsoluteUri, "replace");
                await session.FirstFrame.Task.WaitAsync(TimeSpan.FromSeconds(30), waitCts.Token);
                session.Loaded = true; break;
            }
            bool keep = shortVideo && !disposed && Volatile.Read(ref current)?.Identity != occurrenceId && Volatile.Read(ref pending)?.Identity != occurrenceId;
            if (keep)
            {
                Session? evicted = null; lock (ringGate) { shortVideoRing[occurrenceId] = session; if (shortVideoRing.Count > 2) { var x=shortVideoRing.First(); shortVideoRing.Remove(x.Key); evicted=x.Value; } }
                if (evicted is not null) await RetireAsync(evicted); session = null;
            }
        }
        catch (Exception error)
        {
            if (DebugLog.IsEnabled)
                DebugLog.Warn(DebugCategories.FilmPlayback, "mpv", "shortvideo.prebuffer_failed",
                    new { identity = occurrenceId }, error: error);
        }
        finally { if (session is not null) await RetireAsync(session); lock (ringGate) { shortVideoPrebuffering.Remove(occurrenceId); prebufferCts.Dispose(); } }
    }, token);

    private Session? TakeShortVideoSession(string id)
    {
        lock (ringGate)
        {
            if (shortVideoPrebuffering.TryGetValue(id, out var cts)) { cts.Cancel(); return null; }
            if (!shortVideoRing.Remove(id, out var session)) return null; return session;
        }
    }

    private async Task RetainPreviousAsync(Session session)
    {
        if (session.SelectedCandidate is null || session.Renderer is null || session.Renderer.RenderFailure is not null || !session.Loaded || session.Error is not null || string.IsNullOrWhiteSpace(session.Identity)) { await RetireAsync(session); return; }
        await commands.WaitAsync(); try { if (session.Handle != 0) { SetProperty(session.Handle,"pause","yes"); SetProperty(session.Handle,"mute","yes"); SetProperty(session.Handle,"time-pos","0"); } } finally { commands.Release(); }
        Session? evicted = null; lock (ringGate) { shortVideoRing[session.Identity] = session; if (shortVideoRing.Count > 2) { var x=shortVideoRing.First(); shortVideoRing.Remove(x.Key); evicted=x.Value; } }
        if (evicted is not null) await RetireAsync(evicted);
    }

    private async Task DrainShortVideoRingAsync()
    {
        Session[] sessions; CancellationTokenSource[] cts; lock (ringGate) { cts=shortVideoPrebuffering.Values.ToArray(); foreach(var c in cts)c.Cancel(); shortVideoPrebuffering.Clear(); sessions=shortVideoRing.Values.ToArray(); shortVideoRing.Clear(); }
        await Task.WhenAll(sessions.Select(RetireAsync)); foreach(var c in cts)c.Dispose();
    }
}
