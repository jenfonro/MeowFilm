using MeowFilm.Media;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Capabilities;

internal sealed partial class FilmPlaybackSession
{
    internal async Task WaitForBrowsingAsync(FilmPlaybackPage targetPage,
        Func<FilmPlaybackSnapshot, bool> matches, CancellationToken token)
    {
        RequirePage(targetPage);
        var activeConnection = connection!;
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, activeConnection.Revoked);
        while (true)
        {
            linked.Token.ThrowIfCancellationRequested();
            RequirePage(targetPage);
            if (targetPage.ConnectionFailed) throw new FilmPlaybackException("DISCONNECTED");
            var changed = browseChanged.Task;
            if (snapshot is { } state && !state.DirectoryLoading)
            {
                if (state.DirectoryError is { Length: > 0 } failure)
                    throw new FilmPlaybackException(failure);
                if (matches(state)) return;
            }
            await changed.WaitAsync(linked.Token);
        }
    }

    internal Task CommandAsync(string action, object? parameters = null)
    {
        if (rpc is null || snapshot is null || connection is null || closed || closing is not null)
            return Task.FromException(new FilmPlaybackException("STALE_SESSION"));
        var state = snapshot;
        switch (action)
        {
            case "play": return PlayAsync(page!);
            case "next": return StepAsync(page!, true);
            case "previous": return StepAsync(page!, false);
            case "switch": return SwitchSourceAsync(page!);
            case "pan": return ChangePanAsync(page!, FilmJson.Text(FilmJson.Encode(parameters ?? new { }), "provider"));
            case "quality": return ChangeQualityAsync(page!, FilmJson.Text(FilmJson.Encode(parameters ?? new { }), "quality"));
            case "media.retry": return RetryAsync(page!);
            case "block": return page?.BlockOccurrenceId is { Length: > 0 } occurrence
                ? BlockSourceAsync(page, occurrence, wholeItem: false) : Task.CompletedTask;
            case "stop": return StopAsync(state.SessionId);
            default: break;
        }

        SessionRequest? owner = sessionOwner;
        IReadOnlyDictionary<string, object?>? requestIdentity = playbackRequest;
        var client = rpc;
        var activeConnection = connection;
        return Track(BrowseCommandAsync(client, activeConnection, state.SessionId, owner, requestIdentity,
            action, parameters));
    }

    private async Task BrowseCommandAsync(FilmPlaybackClient client, RuntimeConnection activeConnection,
        Guid sessionId, SessionRequest? owner, IReadOnlyDictionary<string, object?>? requestIdentity, string action, object? parameters)
    {
        var value = await client.CommandAsync(sessionId, action, parameters, activeConnection.Revoked);
        if (!ReferenceEquals(owner, sessionOwner) || !ReferenceEquals(requestIdentity, playbackRequest)) return;
        Apply(new FilmPlaybackSnapshot(value));
    }

    private async Task StopAsync(Guid sessionId)
    {
        if (snapshot is null || rpc is null || connection is null) return;
        var owner = sessionOwner;
        playbackRequest = null;
        pendingPublication?.Cancel();
        var client = rpc;
        var activeConnection = connection;
        await control.WaitAsync(activeConnection.Revoked);
        try
        {
            await FlushProgressLockedAsync();
            var value = await client.CommandAsync(sessionId, "stop", token: activeConnection.Revoked);
            Apply(new FilmPlaybackSnapshot(value));
        }
        finally { control.Release(); }
        await StopNativeAsync(owner);
    }

    internal Task PauseAsync() => SetPausedAsync(!MediaPaused);

    internal Task SetPausedAsync(bool paused) => Track(ControlMediaAsync(async input =>
    {
        await media.SetPausedAsync(input.OccurrenceId, paused);
        await FlushProgressLockedAsync();
        NotifyMedia();
    }));

    internal Task SeekAsync(double position)
    {
        if (!double.IsFinite(position) || position < 0 || Duration > 0 && position > Duration)
            throw new FilmPlaybackException("INVALID_REQUEST");
        return Track(ControlMediaAsync(async input =>
        {
            await media.SeekAsync(input.OccurrenceId, position);
            await FlushProgressLockedAsync();
            NotifyMedia();
        }));
    }

    internal Task RateAsync(double value)
    {
        if (!double.IsFinite(value) || value <= 0) throw new FilmPlaybackException("INVALID_REQUEST");
        return Track(ControlMediaAsync(async input =>
        {
            await media.RateAsync(input.OccurrenceId, value);
            rate = value; NotifyMedia();
        }));
    }

    internal Task AspectAsync(string? value)
    {
        if (value is not (null or "16:9" or "4:3")) throw new FilmPlaybackException("INVALID_REQUEST");
        return Track(ControlMediaAsync(async input =>
        {
            await media.AspectAsync(input.OccurrenceId, value);
            aspect = value; NotifyMedia();
        }));
    }

    internal Task SetMutedAsync(bool muted) => Track(ControlMediaAsync(async input =>
    {
        await media.SetMutedAsync(input.OccurrenceId, muted);
        NotifyMedia();
    }));

    internal Task<FilmMediaTracks> ReadTracksAsync() =>
        ControlMediaResultAsync(input => media.ReadTracksAsync(input.OccurrenceId));

    internal Task<IReadOnlyList<FilmMediaChapter>> ReadChaptersAsync() =>
        ControlMediaResultAsync(async input =>
        {
            var chapters = await media.ReadChaptersAsync(input.OccurrenceId);
            input.Chapters = chapters;
            if (snapshot is { } state && rpc is { } client && connection is { Revoked.IsCancellationRequested: false } active)
            {
                var segments = await client.RecognizeChaptersAsync(state.SessionId, input.OccurrenceId, chapters, active.Revoked);
                page?.ApplyChapterSegments(segments);
            }
            return chapters;
        });

    internal Task<MpvDiagnostics> ReadDiagnosticsAsync() =>
        ControlMediaResultAsync(async input =>
        {
            var diagnostics = await media.ReadDiagnosticsAsync(input.OccurrenceId);
            page?.ApplyDiagnostics(diagnostics);
            return diagnostics;
        });

    internal Task SelectVideoTrackAsync(int index) => Track(ControlMediaAsync(async input =>
    {
        await media.SelectVideoTrackAsync(input.OccurrenceId, index); NotifyMedia();
    }));

    internal Task SelectAudioTrackAsync(int index) => Track(ControlMediaAsync(async input =>
    {
        await media.SelectAudioTrackAsync(input.OccurrenceId, index); NotifyMedia();
    }));

    internal Task SelectSubtitleTrackAsync(int? index) => Track(ControlMediaAsync(async input =>
    {
        await media.SelectSubtitleTrackAsync(input.OccurrenceId, index); NotifyMedia();
    }));

    private async Task<T> ControlMediaResultAsync<T>(Func<Input, Task<T>> operation)
    {
        var input = current ?? throw new FilmPlaybackException("STALE_SESSION");
        SessionRequest? owner = sessionOwner;
        await control.WaitAsync();
        try
        {
            if (!ReferenceEquals(owner, sessionOwner) || closing is not null || !ReferenceEquals(current, input) || !HasOutput)
                throw new FilmPlaybackException("STALE_SESSION");
            return await operation(input);
        }
        finally { control.Release(); }
    }

    private async Task ControlMediaAsync(Func<Input, Task> operation)
    {
        var input = current ?? throw new FilmPlaybackException("STALE_SESSION");
        SessionRequest? owner = sessionOwner;
        await control.WaitAsync();
        try
        {
            if (!ReferenceEquals(owner, sessionOwner) || closing is not null || !ReferenceEquals(current, input) || !HasOutput)
                throw new FilmPlaybackException("STALE_SESSION");
            await operation(input);
        }
        finally { control.Release(); }
    }
}
