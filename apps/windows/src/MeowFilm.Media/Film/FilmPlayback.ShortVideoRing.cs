using MeowFilm.Core.Debug;

namespace MeowFilm.Media;

public sealed partial class FilmPlayback
{
    private sealed record SlotEntry(string OccurrenceId, Session Session, bool IsLocalComplete);
    private readonly Dictionary<int, SlotEntry> shortVideoSlots = [];
    private readonly Dictionary<int, (CancellationTokenSource Cts, Task Done)> shortVideoPrebuffering = [];

    public void SetShortVideoEnabled(bool enabled)
    {
        if (shortVideo == enabled) return;
        shortVideo = enabled;
        if (!enabled) _ = Task.Run(async () =>
        {
            await operations.WaitAsync();
            try { if (!shortVideo) await DrainShortVideoRingAsync(); }
            finally { operations.Release(); }
        });
    }

    public Task PrebufferShortVideoAsync(int direction, string occurrenceId,
        IReadOnlyList<FilmPlaybackCandidate> candidates, bool isLocalComplete, CancellationToken token = default,
        double startPosition = 0) => Task.Run(async () =>
    {
        await operations.WaitAsync(token);
        bool held = true;
        CancellationTokenSource prebufferCts;
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        IFilmVideoTarget? previewTarget = null;
        try
        {
            if (!shortVideo || disposed || direction is not (-1 or 1) ||
                TargetForDirection(direction) is not { } videoTarget ||
                current?.Identity == occurrenceId) return;
            previewTarget = videoTarget;
            lock (ringGate)
                if (shortVideoSlots.TryGetValue(direction, out var existing) &&
                    existing.OccurrenceId == occurrenceId &&
                    ReferenceEquals(existing.Session.Target, previewTarget)) return;
            await CancelShortVideoPrebufferingAsync(direction);
            SlotEntry? removed;
            lock (ringGate) shortVideoSlots.Remove(direction, out removed);
            if (removed is not null) await RetireAsync(removed.Session);
            token.ThrowIfCancellationRequested();
            prebufferCts = CancellationTokenSource.CreateLinkedTokenSource(token);
            lock (ringGate) shortVideoPrebuffering[direction] = (prebufferCts, done.Task);
            held = false;
            operations.Release();
        }
        finally
        {
            if (held)
            {
                held = false;
                operations.Release();
            }
        }

        Session? session = null;
        try
        {
            prebufferCts.Token.ThrowIfCancellationRequested();
            var prebufferSession = CreateSession(occurrenceId, previewTarget!, CancellationToken.None);
            session = prebufferSession;
            using var waitCts = CancellationTokenSource.CreateLinkedTokenSource(prebufferSession.Token, prebufferCts.Token);
            double initialPos = double.IsFinite(startPosition) && startPosition > 0 ? startPosition : 0;
            foreach (var candidate in candidates)
            {
                waitCts.Token.ThrowIfCancellationRequested();
                try
                {
                    prebufferSession.FirstFrame = new(TaskCreationOptions.RunContinuationsAsynchronously);
                    prebufferSession.Loaded = prebufferSession.VideoConfigured = prebufferSession.HasPresentedFrame = prebufferSession.EventDisposed = false;
                    prebufferSession.Error = null;
                    await InitializeSessionAsync(prebufferSession, previewTarget!, candidate, initialPos, isPrebuffer: true);
                    prebufferSession.SelectedCandidate = candidate;
                    prebufferSession.Renderer!.ResetFirstPresent();
                    StartEventLoop(prebufferSession);
                    Command(prebufferSession.Handle, "loadfile", candidate.Address.AbsoluteUri, "replace");
                    await prebufferSession.FirstFrame.Task.WaitAsync(TimeSpan.FromSeconds(30), waitCts.Token);
                    await prebufferSession.Renderer!.CommitToTargetAsync(waitCts.Token, previewTarget);
                    prebufferSession.Loaded = true;
                    prebufferSession.IsLocalComplete = isLocalComplete;
                    prebufferSession.RetainedPosition = TryReadNumber(prebufferSession.Handle, "time-pos") is >= 0 and var pos ? pos : initialPos;
                    prebufferSession.RetainedDuration = TryReadNumber(prebufferSession.Handle, "duration") is >= 0 and var dur ? dur : 0;
                    lock (ringGate)
                    {
                        if (shortVideo && !disposed && !waitCts.IsCancellationRequested &&
                            (ReferenceEquals(TargetForDirection(direction), previewTarget) ||
                             ReferenceEquals(Volatile.Read(ref target), previewTarget)))
                        {
                            shortVideoSlots[direction] = new(occurrenceId, prebufferSession, isLocalComplete);
                            session = null;
                        }
                    }
                    break;
                }
                catch (Exception) when (!waitCts.IsCancellationRequested)
                {
                    await CloseAttemptAsync(session!);
                    if (candidate == candidates[^1]) throw;
                }
            }
        }
        catch (OperationCanceledException) when (prebufferCts.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (DebugLog.IsEnabled)
                DebugLog.Warn(DebugCategories.FilmPlayback, "mpv", "shortvideo.prebuffer_failed",
                    new { identity = occurrenceId }, error: error);
            throw;
        }
        finally
        {
            try { if (session is not null) await RetireAsync(session); }
            finally
            {
                lock (ringGate)
                {
                    shortVideoPrebuffering.Remove(direction);
                    prebufferCts.Dispose();
                    done.TrySetResult();
                }
            }
        }
    }, token);

    private async Task CancelShortVideoPrebufferingAsync(int? direction = null)
    {
        (CancellationTokenSource Cts, Task Done)[] entries;
        lock (ringGate)
        {
            entries = shortVideoPrebuffering.Where(pair => direction is null || direction == pair.Key)
                .Select(pair => pair.Value).ToArray();
            foreach (var entry in entries) entry.Cts.Cancel();
        }
        await Task.WhenAll(entries.Select(entry => entry.Done));
    }

    private async Task<Session?> TakeShortVideoSessionAsync(int direction, string occurrenceId,
        IReadOnlyList<FilmPlaybackCandidate> candidates, IFilmVideoTarget activeTarget)
    {
        while (true)
        {
            (CancellationTokenSource Cts, Task Done)? pendingEntry;
            lock (ringGate)
                pendingEntry = shortVideoPrebuffering.TryGetValue(direction, out var entry) ? entry : null;
            if (pendingEntry is not { } work) break;
            await work.Done;
        }
        SlotEntry? slot;
        lock (ringGate)
        {
            if (!shortVideoSlots.TryGetValue(direction, out slot) ||
                !ReferenceEquals(slot.Session.Target, activeTarget) ||
                !candidates.Any(candidate => candidate.Id == slot.Session.SelectedCandidate?.Id &&
                    candidate.Address == slot.Session.SelectedCandidate?.Address) ||
                (slot.OccurrenceId != occurrenceId && !slot.IsLocalComplete)) return null;
            shortVideoSlots.Remove(direction);
        }
        slot.Session.Identity = occurrenceId;
        return slot.Session;
    }

    private async Task RetainPreviousAsync(Session session, int direction, IFilmVideoTarget expectedTarget)
    {
        if (session.EventDisposed || session.EventTask is not { IsCompleted: false } || session.SelectedCandidate is null ||
            session.Renderer is not { RenderFailure: null } || !session.Loaded || session.Error is not null ||
            !ReferenceEquals(session.Target, expectedTarget))
        {
            await RetireAsync(session);
            return;
        }
        session.Renderer.SetActivePlayback(false);
        await commands.WaitAsync();
        try
        {
            ApplyBufferOptions(session.Handle, true);
            SetProperty(session.Handle, "pause", "yes");
            SetProperty(session.Handle, "mute", "yes");
            session.RetainedPosition = TryReadNumber(session.Handle, "time-pos") is >= 0 and var pos
                ? pos : Volatile.Read(ref position);
            session.RetainedDuration = TryReadNumber(session.Handle, "duration") is >= 0 and var dur
                ? dur : Volatile.Read(ref duration);
        }
        finally { commands.Release(); }
        SlotEntry? removed;
        lock (ringGate)
        {
            shortVideoSlots.Remove(direction, out removed);
            shortVideoSlots[direction] = new(session.Identity, session, session.IsLocalComplete);
        }
        if (removed is not null) await RetireAsync(removed.Session);
    }

    public (double Position, double Duration)? TryGetShortVideoSlotProgress(int direction)
    {
        lock (ringGate)
        {
            if (!shortVideoSlots.TryGetValue(direction, out var slot) || !slot.Session.Loaded) return null;
            return (slot.Session.RetainedPosition, slot.Session.RetainedDuration);
        }
    }

    public int[] GetPreviewSlotDirections()
    {
        lock (ringGate)
        {
            return shortVideoSlots
                .Where(pair => pair.Value.Session.Loaded && ReferenceEquals(pair.Value.Session.Target, TargetForDirection(pair.Key)))
                .Select(pair => pair.Key)
                .Order()
                .ToArray();
        }
    }

    private async Task DrainShortVideoRingAsync(SlotEntry? keep = null)
    {
        await CancelShortVideoPrebufferingAsync();
        SlotEntry[] slots;
        lock (ringGate)
        {
            slots = shortVideoSlots.Values.Where(slot => keep is null || !ReferenceEquals(slot, keep)).ToArray();
            foreach (var slot in slots)
                foreach (var key in shortVideoSlots.Where(pair => ReferenceEquals(pair.Value, slot)).Select(pair => pair.Key).ToArray())
                    shortVideoSlots.Remove(key);
        }
        await Task.WhenAll(slots.Select(slot => RetireAsync(slot.Session)));
    }

    public (int ResidentWarmSlotCount, int[] WarmSlotOffsets) GetShortVideoRingSnapshot()
    {
        lock (ringGate) return (shortVideoSlots.Count, shortVideoSlots.Keys.Order().ToArray());
    }
}
