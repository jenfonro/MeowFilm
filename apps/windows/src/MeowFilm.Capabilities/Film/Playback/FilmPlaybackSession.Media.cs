using System.Text.Json;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;
using MeowFilm.Core.Runtime;
using MeowFilm.Media;

namespace MeowFilm.Capabilities;

internal sealed partial class FilmPlaybackSession
{
    internal Task PlayAsync(FilmPlaybackPage targetPage) => ScheduleSmartAsync(targetPage, "play");

    internal Task PlayEpisodeAsync(FilmPlaybackPage targetPage, int season, int episode) =>
        ScheduleSmartAsync(targetPage, "play", new { season, episode });

    internal Task PlayEpisodeAsync(FilmPlaybackPage targetPage, int season, int episode, int globalEpisode) =>
        ScheduleSmartAsync(targetPage, "play", new { season, episode, globalEpisode });

    internal Task ResolveDirectAsync(FilmPlaybackPage targetPage, string itemId)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(itemId);
        string candidateId = itemId.StartsWith("cand:", StringComparison.Ordinal) ? itemId[5..] : itemId;
        return ScheduleResolve(targetPage, new Dictionary<string, object?>
        {
            ["mode"] = "direct",
            ["itemId"] = candidateId
        });
    }

    internal Task ResolveDirectAsync(FilmPlaybackPage targetPage, JsonElement direct)
    {
        if (direct.ValueKind != JsonValueKind.Object) throw new FilmPlaybackException("INVALID_REQUEST");
        return ScheduleResolve(targetPage, new Dictionary<string, object?>
        {
            ["mode"] = "direct",
            ["direct"] = direct.Clone()
        });
    }

    internal Task ChangePanAsync(FilmPlaybackPage targetPage, string provider) =>
        ScheduleSmartAsync(targetPage, "pan", new { pan = provider });

    internal Task ChangeQualityAsync(FilmPlaybackPage targetPage, string quality) =>
        ScheduleSmartAsync(targetPage, "quality", new { quality });

    internal Task SwitchSourceAsync(FilmPlaybackPage targetPage) => ScheduleSmartAsync(targetPage, "switch");

    internal Task BlockSourceAsync(FilmPlaybackPage targetPage, string occurrenceId, bool wholeItem) =>
        Track(BlockAndResolveAsync(targetPage, occurrenceId, wholeItem));

    internal Task RetryAsync(FilmPlaybackPage targetPage) => ScheduleSmartAsync(targetPage, "retry");

    internal Task StepAsync(FilmPlaybackPage targetPage, bool next) =>
        ScheduleSmartAsync(targetPage, next ? "next" : "previous");

    private Task ScheduleSmartAsync(FilmPlaybackPage targetPage, string action, object? parameters = null)
    {
        var request = new Dictionary<string, object?> { ["mode"] = "smart", ["action"] = action };
        if (parameters is not null)
        {
            foreach (var property in FilmJson.Encode(parameters).EnumerateObject())
                request[property.Name] = ToObject(property.Value);
        }
        return ScheduleResolve(targetPage, request);
    }

    private static object? ToObject(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.String => value.GetString(),
        JsonValueKind.Number when value.TryGetInt64(out long number) => number,
        JsonValueKind.Number when value.TryGetDouble(out double number) => number,
        JsonValueKind.True => true,
        JsonValueKind.False => false,
        JsonValueKind.Null => null,
        _ => value.Clone()
    };

    private Task ScheduleResolve(FilmPlaybackPage targetPage, IReadOnlyDictionary<string, object?> input)
    {
        if (!IsCurrentPage(targetPage) || !HasSession || rpc is null || snapshot is null || connection is null)
            return Task.FromException(new FilmPlaybackException("STALE_SESSION"));
        SetExecutionError("");
        intentGeneration++;
        pendingPublication?.Cancel();
        var request = new Dictionary<string, object?>(input, StringComparer.Ordinal);
        if (!request.ContainsKey("paused") && media.HasOutput) request["paused"] = media.IsPaused;
        return Track(ResolveAndPlayAsync(targetPage, request, intentGeneration));
    }

    private async Task ResolveAndPlayAsync(FilmPlaybackPage targetPage,
        IReadOnlyDictionary<string, object?> request, long ticket)
    {
        var client = rpc ?? throw new FilmPlaybackException("STALE_SESSION");
        var capturedConnection = connection ?? throw new FilmPlaybackException("STALE_SESSION");
        var initialSnapshot = snapshot ?? throw new FilmPlaybackException("STALE_SESSION");
        long generation = ownerGeneration;
        using var publication = CancellationTokenSource.CreateLinkedTokenSource(capturedConnection.Revoked);
        pendingPublication = publication;
        string requestId = Guid.NewGuid().ToString("N");
        processingId = requestId;
        playbackCommands++;
        if (playbackAdmission is null)
            playbackAdmission = new(TaskCreationOptions.RunContinuationsAsynchronously);
        bool entered = false;
        Input? preparing = null;
        try
        {
            await nativeWork.WaitAsync(publication.Token);
            entered = true;
            if (generation != ownerGeneration || ticket != intentGeneration || !IsCurrentPage(targetPage))
                throw new OperationCanceledException(publication.Token);
            FilmPlayResolution resolution = await client.ResolvePlayAsync(initialSnapshot.SessionId, request, publication.Token);
            while (true)
            {
                RequireResolution(resolution, initialSnapshot.SessionId);
                if (generation != ownerGeneration || ticket != intentGeneration || !IsCurrentPage(targetPage))
                    throw new OperationCanceledException(publication.Token);
                var input = new Input(resolution.OccurrenceId, resolution.CandidateId,
                    resolution.SourceInfo);
                preparing = input;
                pending = input;
                snapshot = resolution.Snapshot;
                page?.Apply(resolution.Snapshot);
                bool outputReady = false;
                Exception? candidateFailure = null;
                try
                {
                    await media.PlayAsync(resolution.OccurrenceId, resolution.Candidates,
                        resolution.ResumePosition, resolution.Paused, publication.Token);
                    if (!media.HasOutput || media.Identity != resolution.OccurrenceId)
                        throw new FilmPlaybackException(PlaybackError.OpenFailed);
                    outputReady = true;
                }
                catch (OperationCanceledException) { throw; }
                catch (Exception error) { candidateFailure = error; }

                if (!outputReady)
                {
                    if (generation != ownerGeneration || ticket != intentGeneration || publication.IsCancellationRequested)
                        throw candidateFailure!;
                    if (resolution.Mode == "direct") throw candidateFailure!;
                    rate = media.Rate;
                    aspect = media.Aspect;
                    resolution = await client.SwitchAsync(initialSnapshot.SessionId,
                        resolution.CandidateId, resolution.Paused, publication.Token);
                    RequireResolution(resolution, initialSnapshot.SessionId);
                    preparing = new Input(resolution.OccurrenceId, resolution.CandidateId, resolution.SourceInfo);
                    pending = preparing;
                    snapshot = resolution.Snapshot;
                    page?.Apply(resolution.Snapshot);
                    continue;
                }
                string occurrenceId = resolution.OccurrenceId;
                await media.RateAsync(occurrenceId, rate);
                await media.AspectAsync(occurrenceId, aspect);

                await control.WaitAsync(publication.Token);
                try
                {
                    if (generation != ownerGeneration || ticket != intentGeneration || !IsCurrentPage(targetPage))
                        throw new OperationCanceledException(publication.Token);
                    current = input;
                    pending = null;
                    current.LastConfirmedPosition = Math.Max(0, media.LastConfirmedPosition);
                    current.Started = true;
                    snapshot = resolution.Snapshot;
                    Apply(resolution.Snapshot, scheduleMedia: false);
                    var chapters = await media.ReadChaptersAsync(current.OccurrenceId);
                    current.Chapters = chapters;
                    var segments = await client.RecognizeChaptersAsync(initialSnapshot.SessionId,
                        current.OccurrenceId, chapters, capturedConnection.Revoked);
                    page?.ApplyChapterSegments(segments);
                    await client.ReportProgressAsync(initialSnapshot.SessionId, current.OccurrenceId,
                        Position, Duration, MediaPaused, capturedConnection.Revoked);
                    QueueProgress(immediate: true);
                    NotifyMedia();
                    break;
                }
                finally { control.Release(); }
            }
        }
        catch (OperationCanceledException) when (publication.IsCancellationRequested ||
            generation != ownerGeneration || ticket != intentGeneration)
        {
            if (preparing is not null && ReferenceEquals(pending, preparing))
            {
                if (media.Identity == preparing.OccurrenceId)
                    await media.StopAsync(preparing.OccurrenceId);
                pending = null;
            }
        }
        catch (Exception error)
        {
            var attempted = preparing;
            if (attempted is not null && media.Identity == attempted.OccurrenceId)
                await media.StopAsync(attempted.OccurrenceId);
            if (attempted is not null && ReferenceEquals(pending, attempted)) pending = null;
            if (generation == ownerGeneration && ticket == intentGeneration &&
                !capturedConnection.Revoked.IsCancellationRequested)
            {
                try
                {
                    var latest = new FilmPlaybackSnapshot(await client.CallAsync("session.snapshot",
                        new { sessionId = initialSnapshot.SessionId.ToString() }, capturedConnection.Revoked));
                    Apply(latest, scheduleMedia: false);
                }
                catch { }
                SetExecutionError(Code(error));
                OperationFailed?.Invoke(this, Code(error));
            }
        }
        finally
        {
            if (ReferenceEquals(pendingPublication, publication)) pendingPublication = null;
            if (processingId == requestId) processingId = "";
            if (playbackCommands > 0 && --playbackCommands == 0)
            {
                playbackAdmission?.TrySetResult();
                playbackAdmission = null;
            }
            if (entered) nativeWork.Release();
            NotifyMedia();
        }
    }

    private async Task BlockAndResolveAsync(FilmPlaybackPage targetPage, string occurrenceId, bool wholeItem)
    {
        var client = rpc ?? throw new FilmPlaybackException("STALE_SESSION");
        var state = snapshot ?? throw new FilmPlaybackException("STALE_SESSION");
        var active = current ?? throw new FilmPlaybackException("STALE_SESSION");
        if (active.OccurrenceId != occurrenceId) throw new FilmPlaybackException("STALE_SESSION");
        var capturedConnection = connection ?? throw new FilmPlaybackException("STALE_SESSION");
        long generation = ownerGeneration;
        long ticket = ++intentGeneration;
        pendingPublication?.Cancel();
        var blocked = await client.BlockSourceAsync(
            state.SessionId, active.OccurrenceId, wholeItem, capturedConnection.Revoked);
        var blockedSnapshot = new FilmPlaybackSnapshot(FilmJson.Member(blocked, "snapshot"));
        if (blockedSnapshot.SessionId != state.SessionId) throw new FilmPlaybackException("INVALID_RESPONSE");
        if (generation != ownerGeneration || ticket != intentGeneration ||
            !IsCurrentPage(targetPage) || !ReferenceEquals(current, active)) return;
        Apply(blockedSnapshot, scheduleMedia: false);
        if (!await StopNativeAsync(generation, ticket)) return;
        if (generation != ownerGeneration || ticket != intentGeneration ||
            !IsCurrentPage(targetPage)) return;
        await ScheduleResolve(targetPage, new Dictionary<string, object?>
        {
            ["mode"] = "smart", ["action"] = "switch", ["failedCandidateId"] = active.CandidateId
        });
    }

    private static void RequireResolution(FilmPlayResolution resolution, Guid sessionId)
    {
        if (resolution.SessionId != sessionId || resolution.Snapshot.SessionId != sessionId ||
            resolution.OccurrenceId.Length == 0 || resolution.CandidateId.Length == 0 || resolution.Candidates.Count == 0)
            throw new FilmPlaybackException("INVALID_RESPONSE");
    }

    private void MediaStateChangedHandler(object? sender, EventArgs args)
    {
        if (dispatcher.HasThreadAccess)
        {
            OnMediaStateChanged();
            return;
        }
        if (!dispatcher.IsClosing)
            _ = dispatcher.EnqueueAsync(OnMediaStateChanged);
    }

    private void MediaProgressChangedHandler(object? sender, EventArgs args)
    {
        if (dispatcher.HasThreadAccess)
        {
            OnMediaProgressChanged();
            return;
        }
        if (Interlocked.Exchange(ref progressQueued, 1) != 0 || dispatcher.IsClosing) return;
        _ = dispatcher.EnqueueAsync(() =>
        {
            Interlocked.Exchange(ref progressQueued, 0);
            OnMediaProgressChanged();
        });
    }

    private void OnMediaStateChanged()
    {
        if (closed) return;
        if (current is { } input && HasOutput)
        {
            double confirmed = media.LastConfirmedPosition;
            if (double.IsFinite(confirmed) && confirmed >= 0)
                input.LastConfirmedPosition = confirmed;
            if (MediaPaused != lastProgressPaused)
                QueueProgress(immediate: true);
        }
        NotifyMedia();
    }

    private void OnMediaProgressChanged()
    {
        if (closed) return;
        if (current is { } input && HasOutput)
        {
            double confirmed = media.LastConfirmedPosition;
            if (double.IsFinite(confirmed) && confirmed >= 0)
                input.LastConfirmedPosition = confirmed;
            QueueProgress(immediate: false);
        }
        NotifyMedia();
    }

    private void MediaFailed(object? sender, FilmPlaybackFailedEventArgs args)
    {
        if (dispatcher.HasThreadAccess)
        {
            Track(ReportTerminalAsync(failed: true, args.ErrorCode, args.DuringUserSeek), notifyError: false);
            return;
        }
        if (!dispatcher.IsClosing)
            _ = dispatcher.EnqueueAsync(() => Track(ReportTerminalAsync(failed: true, args.ErrorCode, args.DuringUserSeek), notifyError: false));
    }

    private void MediaEnded(object? sender, EventArgs args)
    {
        if (dispatcher.HasThreadAccess)
        {
            Track(ReportTerminalAsync(failed: false, null, duringUserSeek: false), notifyError: false);
            return;
        }
        if (!dispatcher.IsClosing)
            _ = dispatcher.EnqueueAsync(() => Track(ReportTerminalAsync(failed: false, null, duringUserSeek: false), notifyError: false));
    }

    private async Task ReportTerminalAsync(bool failed, string? code, bool duringUserSeek)
    {
        if (current is not { Started: true } input || snapshot is not { } state || rpc is not { } client ||
            connection is not { Revoked.IsCancellationRequested: false } activeConnection ||
            media.Identity != input.OccurrenceId || input.TerminalReported) return;
        double position = duringUserSeek ? input.LastConfirmedPosition : media.PositionSeconds;
        double duration = media.DurationSeconds;
        bool paused = media.IsPaused;
        input.TerminalReported = true;
        long generation = ownerGeneration;
        long ticket = intentGeneration;
        try
        {
            await client.ReportProgressAsync(state.SessionId, input.OccurrenceId,
                position, duration, paused, activeConnection.Revoked);
            var targetPage = page;
            if (targetPage is null || generation != ownerGeneration || ticket != intentGeneration ||
                !IsCurrentPage(targetPage) || !ReferenceEquals(current, input)) return;
            if (failed && duringUserSeek)
            {
                string seekError = code ?? PlaybackError.ReadSeekFailed;
                SetExecutionError(seekError);
                OperationFailed?.Invoke(this, seekError);
                return;
            }
            if (failed && state.Mode == "direct")
                throw new FilmPlaybackException(code ?? PlaybackError.PlaybackFailed);
            var request = new Dictionary<string, object?>
            {
                ["mode"] = "smart",
                ["action"] = failed ? "switch" : "next",
                ["paused"] = failed && paused
            };
            if (failed) request["failedCandidateId"] = input.CandidateId;
            await ScheduleResolve(targetPage, request);
        }
        catch (OperationCanceledException) when (activeConnection.Revoked.IsCancellationRequested ||
            generation != ownerGeneration || ticket != intentGeneration)
        {
        }
        catch (Exception error) when (generation == ownerGeneration && ticket == intentGeneration)
        {
            if (ReferenceEquals(current, input))
            {
                if (media.Identity == input.OccurrenceId)
                    await media.StopAsync(input.OccurrenceId);
                current = null;
            }
            SetExecutionError(Code(error));
            OperationFailed?.Invoke(this, Code(error));
        }
        finally
        {
            NotifyMedia();
        }
    }

    private void QueueProgress(bool immediate = false)
    {
        if (!HasOutput || current is not { Started: true } || rpc is null || snapshot is null || connection is null) return;
        long now = Environment.TickCount64;
        if (!immediate && MediaPaused == lastProgressPaused && now - lastProgressSentTick < ProgressIntervalMs)
            return;
        progressDirty = true;
        if (progress is null || progress.IsCompleted) progress = Track(ProgressCoreAsync(), notifyError: false);
    }

    private async Task FlushProgressLockedAsync()
    {
        progressDirty = false;
        if (current is not { Started: true } input || snapshot is not { } state || rpc is not { } client ||
            connection is not { Revoked.IsCancellationRequested: false } activeConnection || !HasOutput) return;
        lastProgressSentTick = Environment.TickCount64;
        lastProgressPaused = MediaPaused;
        await client.ReportProgressAsync(state.SessionId, input.OccurrenceId,
            Position, Duration, MediaPaused, activeConnection.Revoked);
    }

    private async Task ProgressCoreAsync()
    {
        while (progressDirty)
        {
            var activeConnection = connection;
            if (activeConnection is null || activeConnection.Revoked.IsCancellationRequested)
            {
                progressDirty = false;
                return;
            }
            await control.WaitAsync(activeConnection.Revoked);
            try
            {
                if (!progressDirty || current is not { Started: true } input || snapshot is not { } state ||
                    rpc is not { } client || !ReferenceEquals(connection, activeConnection) || !HasOutput)
                {
                    progressDirty = false;
                    return;
                }
                progressDirty = false;
                lastProgressSentTick = Environment.TickCount64;
                lastProgressPaused = MediaPaused;
                await client.ReportProgressAsync(state.SessionId, input.OccurrenceId,
                    Position, Duration, MediaPaused, activeConnection.Revoked);
            }
            finally { control.Release(); }
        }
    }

    internal Task SkipSegmentAsync(FilmPlaybackPage targetPage, double seconds)
    {
        RequirePage(targetPage);
        return SeekAsync(Math.Max(0, seconds));
    }
}
