using System.Text.Json;
using System.Threading.Channels;
using MeowFilm.Core.Debug;
using MeowFilm.Threading;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Capabilities;

/// <summary>Displays Node search snapshots and forwards actions; Node resolves live video sources directly.</summary>
public sealed class FilmSearchService : IAsyncDisposable
{
    private readonly Func<CancellationToken, Task<RuntimeConnection>> capture;
    private readonly OwnerDispatcher dispatcher;
    private readonly List<FilmSearchSession> sessions = [];
    private bool stopping, closed;
    private Task? preparation, disposal;
    public FilmSearchSession? Current { get; private set; }
    public event EventHandler? Changed;

    public FilmSearchService(Func<CancellationToken, Task<RuntimeConnection>> capture, OwnerDispatcher dispatcher)
    {
        this.capture = capture;
        this.dispatcher = dispatcher;
    }

    public FilmSearchSession Start(string query, CancellationToken token = default)
    {
        dispatcher.VerifyAccess();
        ObjectDisposedException.ThrowIf(closed, this);
        if (stopping) throw new InvalidOperationException("SHUTTING_DOWN");
        token.ThrowIfCancellationRequested();
        query = query.Trim();
        ArgumentException.ThrowIfNullOrEmpty(query);
        if (Current is { } retained && retained.Query == query)
        {
            if (retained.Id.Length == 0 && retained.Error.Length > 0)
            {
                Invalidate(retained);
            }
            else
            {
                if (retained.Stopped && !retained.Resuming)
                {
                    retained.ResetStaleReopens();
                    retained.Stopped = false;
                    retained.Resuming = true;
                    retained.Commanding = true;
                    retained.Work = retained.Connection is null || retained.Connection.Revoked.IsCancellationRequested
                        ? RebindAsync(retained, retained.Work)
                        : ResumeAsync(retained, retained.Work);
                }
                return retained;
            }
        }
        Invalidate();
        var session = new FilmSearchSession(this, query);
        sessions.Add(session);
        Current = session;
        session.Changed += SessionChanged;
        DebugLog.Info(DebugCategories.Search, "film.search", "search.start", new { query });
        session.Work = OpenAsync(session);
        Changed?.Invoke(this, EventArgs.Empty);
        return session;
    }

    internal Task SuspendRuntimeAsync()
    {
        dispatcher.VerifyAccess();
        if (Current is not { } session) return Task.CompletedTask;
        session.Resuming = false; session.Commanding = false;
        if (session.Connection is null) return Task.CompletedTask;
        session.Observation?.Cancel();
        return DrainAsync();

        async Task DrainAsync()
        {
            var revoked = session.Connection;
            await session.Work;
            await session.Observing;
            if (ReferenceEquals(revoked, session.Connection)) session.ResetBinding();
        }
    }

    internal void ResumeRuntime()
    {
        if (Current is { Stopped: false, Retired: false, Connection: null } session && session.Work.IsCompleted)
            session.Work = RebindAsync(session, session.Work);
    }

    private async Task RebindAsync(FilmSearchSession session, Task prior, Exception? stale = null)
    {
        await Task.Yield();
        await prior;
        if (session.Retired || closed || stopping) return;
        try
        {
            session.Observation?.Cancel();
            await session.Observing;
            if (session.Retired || closed || stopping) return;
            var connection = session.Connection;
            if (session.Id.Length > 0 && connection is not null && (stale is null || FilmPlaybackError.Code(stale) != "SESSION_NOT_FOUND"))
                await ReleaseAttachmentAsync(session.Client!, connection, session.Id, session.AttachmentId);
            bool reopen = CanPublish(session) && connection?.Revoked.IsCancellationRequested != true;
            session.ResetBinding(reopen);
            if (reopen)
            {
                if (stale is not null)
                {
                    try { await Task.Delay(100, session.Execution.Token); }
                    catch (OperationCanceledException) { return; }
                    catch (ObjectDisposedException) { return; }
                    if (!CanPublish(session)) return;
                }
                await OpenAsync(session);
            }
        }
        catch (Exception error)
        {
            if (CanPublish(session)) session.Fail(error);
        }
        finally
        {
            if (!session.Stopped)
            {
                session.Resuming = false; session.Commanding = false; session.Notify();
            }
        }
    }

    private async Task OpenAsync(FilmSearchSession session)
    {
        await Task.Yield();
        try
        {
            if (!CanPublish(session)) return;
            var connection = session.Connection = await capture(session.Execution.Token);
            if (!CanPublish(session)) return;
            connection.Revoked.ThrowIfCancellationRequested();
            var client = session.Client = new FilmPlaybackSession.Transport(connection.Client);
            var snapshot = await client.CallAsync("search.open",
                new { query = session.Query }, connection.Revoked);
            string id = FilmJson.RequiredText(snapshot, "sessionId");
            string attachment = FilmJson.RequiredText(snapshot, "attachmentId");
            bool adopted = false;
            try
            {
                if (!CanPublish(session)) return;
                var previous = session.Display;
                var prepared = await Task.Run(() => new FilmSearchPreparedSnapshot(session, snapshot, previous));
                connection.Revoked.ThrowIfCancellationRequested();
                if (!CanPublish(session)) return;
                if (prepared.Invalidated) throw new FilmPlaybackException("STALE_SESSION");
                adopted = session.Apply(prepared, attachmentId: attachment);
            }
            finally
            {
                if (!adopted) await ReleaseAttachmentAsync(client, connection, id, attachment);
            }
            if (adopted && CanPublish(session))
            {
                session.Notify();
                if (CanPublish(session)) Observe(session);
            }
        }
        catch (Exception error)
        {
            if (!session.Retired && !closed && !stopping && !session.Stopped && IsStaleSession(error))
            {
                if (session.TryAdvanceStaleReopen()) await RebindAsync(session, Task.CompletedTask, error);
                else session.Fail(error);
            }
            else if (CanPublish(session) && session.Connection?.Revoked.IsCancellationRequested != true && !IsStaleSession(error)) session.Fail(error);
        }
    }

    public Task LoadMoreAsync()
    {
        dispatcher.VerifyAccess();
        if (closed || stopping || Current is not { CanLoadMore: true } session) return Task.CompletedTask;
        session.Commanding = true; session.Notify();
        return session.Work = CommandAsync(session, "more");
    }

    public Task StopAsync()
    {
        dispatcher.VerifyAccess();
        if (Current is not { } session) return Task.CompletedTask;
        if (session.Stopped && !session.Resuming && ReferenceEquals(session.Work, session.Stopping)) return session.Work;
        session.Resuming = false; session.Commanding = false;
        session.Stopped = true; session.Observation?.Cancel(); session.Notify();
        return QueueStop(session);
    }

    private Task QueueStop(FilmSearchSession session)
    {
        if (ReferenceEquals(session.Work, session.Stopping)) return session.Work;
        var work = StopAsync(session, session.Work);
        session.Stopping = work;
        return session.Work = work;
    }

    private async Task StopAsync(FilmSearchSession session, Task prior)
    {
        await prior;
        if (session.Id.Length == 0)
        {
            if (!session.Retired && !closed) session.CancelUnopened();
            return;
        }
        if (session.Connection?.Revoked.IsCancellationRequested != false) return;
        await CommandAsync(session, "stop");
    }

    private async Task ResumeAsync(FilmSearchSession session, Task prior)
    {
        await Task.Yield();
        await prior;
        if (!CanResume()) return;
        try
        {
            if (session.Id.Length == 0)
            {
                session.ResetForRetry();
                await OpenAsync(session);
                return;
            }
            session.Connection!.Revoked.ThrowIfCancellationRequested();
            var snapshot = await session.Client!.CallAsync("search.snapshot", new { sessionId = session.Id }, session.Connection.Revoked);
            if (!CanResume()) return;
            var identity = FilmSearchPreparedSnapshot.ReadIdentity(snapshot);
            session.CheckIdentity(identity.Id, identity.QueryKey);
            if (FilmJson.Bool(snapshot, "invalidated")) throw new FilmPlaybackException("STALE_SESSION");
            await session.Control.WaitAsync();
            try
            {
                if (!CanResume()) return;
                snapshot = await session.Client.CallAsync("search.command", new { sessionId = session.Id, attachmentId = session.AttachmentId, action = "resume" }, session.Connection.Revoked);
                if (!CanResume()) return;
                session.Stopped = false;
                await ApplySnapshotAsync(session, snapshot, refresh: true);
                await session.Observing;
                if (CanPublish(session)) Observe(session);
            }
            finally { session.Control.Release(); }
        }
        catch (Exception error)
        {
            if (CanResume() && IsStaleSession(error))
            {
                if (session.TryAdvanceStaleReopen()) await RebindAsync(session, Task.CompletedTask, error);
                else session.Fail(error);
            }
            else if (CanResume() && session.Connection?.Revoked.IsCancellationRequested != true && !IsStaleSession(error)) session.Fail(error);
        }
        finally
        {
            if (!session.Stopped) { session.Commanding = false; session.Resuming = false; session.Notify(); }
        }
        bool CanResume() => !closed && !stopping && !session.Retired && !session.Stopped;
    }

    private async Task CommandAsync(FilmSearchSession session, string action)
    {
        await Task.Yield();
        await session.Control.WaitAsync();
        try
        {
            if (action != "stop" && !CanPublish(session)) return;
            var snapshot = await session.Client!.CallAsync("search.command", new { sessionId = session.Id, attachmentId = session.AttachmentId, action },
                session.Connection!.Revoked);
            if (action == "stop")
            {
                var prepared = await Task.Run(() => new FilmSearchPreparedSnapshot(session, snapshot, null, readDisplay: false));
                if (prepared.Invalidated) throw new FilmPlaybackException("STALE_SESSION");
                if (!session.Retired && !closed) session.ApplyStopped(prepared);
            }
            else await ApplySnapshotAsync(session, snapshot);
        }
        catch (Exception error)
        {
            if (IsStaleSession(error) && action == "stop")
            {
                session.Observation?.Cancel();
                await session.Observing;
                try
                {
                    if (FilmPlaybackError.Code(error) != "SESSION_NOT_FOUND")
                        await ReleaseAttachmentAsync(session.Client!, session.Connection!, session.Id, session.AttachmentId);
                    session.ResetBinding();
                }
                catch (Exception releaseError)
                {
                    DebugLog.Warn(DebugCategories.Search, "film.search", "release.failed", error: releaseError);
                }
            }
            else if (CanPublish(session) && IsStaleSession(error))
            {
                if (session.TryAdvanceStaleReopen()) await RebindAsync(session, Task.CompletedTask, error);
                else session.Fail(error);
            }
            else if (CanPublish(session) && session.Connection?.Revoked.IsCancellationRequested != true && !IsStaleSession(error)) session.Fail(error);
        }
        finally
        {
            session.Control.Release();
            if (!session.Stopped) { session.Commanding = false; session.Notify(); }
        }
    }

    private static bool IsStaleSession(Exception error) =>
        (error as FilmPlaybackException)?.Code is "STALE_SESSION" or "SESSION_NOT_FOUND" ||
        (error as BridgeException)?.Code is "STALE_SESSION" or "SESSION_NOT_FOUND";

    private void Observe(FilmSearchSession session)
    {
        session.Observation?.Dispose();
        session.Observation = CancellationTokenSource.CreateLinkedTokenSource(session.Connection!.Revoked);
        session.Observing = ObserveAsync(session, session.Observation.Token);
    }

    private async Task ObserveAsync(FilmSearchSession session, CancellationToken token)
    {
        var activeConnection = session.Connection!;
        try
        {
            var frames = Channel.CreateBounded<JsonElement>(new BoundedChannelOptions(1)
            { SingleWriter = true, SingleReader = true, FullMode = BoundedChannelFullMode.DropOldest });
            var reader = Task.Run(async () =>
            {
                try
                {
                    await foreach (var snapshot in activeConnection.Client.EventsAsync(
                        "film", Guid.Parse(session.Id), Math.Max(0, session.Sequence), token))
                    {
                        token.ThrowIfCancellationRequested();
                        await frames.Writer.WriteAsync(snapshot, token);
                    }
                    frames.Writer.TryComplete();
                }
                catch (Exception error) { frames.Writer.TryComplete(error); }
            }, token);
            await foreach (var snapshot in frames.Reader.ReadAllAsync(token))
                await ApplySnapshotAsync(session, snapshot);
            await reader;
            if (!token.IsCancellationRequested && CanPublish(session))
                ObservationFailed(session, new FilmPlaybackException("DISCONNECTED"));
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
            if (activeConnection.Revoked.IsCancellationRequested && CanPublish(session))
                ObservationFailed(session, new FilmPlaybackException("DISCONNECTED"));
        }
        catch (Exception error) { if (CanPublish(session)) ObservationFailed(session, error); }
    }

    private void ObservationFailed(FilmSearchSession session, Exception error)
    {
        if (session.Retired || session.Stopped || closed || stopping || session.Connection?.Revoked.IsCancellationRequested == true) return;
        bool requestStop = !ReferenceEquals(session.Work, session.Stopping);
        session.Resuming = false; session.Commanding = false;
        if (IsStaleSession(error))
        {
            if (requestStop && session.TryAdvanceStaleReopen()) session.Work = RebindAsync(session, session.Work, error);
            else if (requestStop) session.Fail(error);
            return;
        }
        session.Fail(error);
        if (requestStop) QueueStop(session);
    }

    private bool CanPublish(FilmSearchSession session) => !session.Retired && !session.Stopped && !closed && !stopping;

    private async Task ApplySnapshotAsync(FilmSearchSession session, JsonElement snapshot,
        bool refresh = false)
    {
        dispatcher.VerifyAccess();
        bool readDisplay = CanPublish(session);
        var previous = session.Display;
        while (true)
        {
            var prepared = await Task.Run(() => new FilmSearchPreparedSnapshot(session, snapshot, previous, readDisplay));
            dispatcher.VerifyAccess();
            if (session.Retired || closed || stopping) return;
            session.CheckIdentity(prepared.Id, prepared.QueryKey);
            if (prepared.Invalidated) throw new FilmPlaybackException("STALE_SESSION");
            session.Connection!.Revoked.ThrowIfCancellationRequested();
            if (readDisplay && !session.Stopped && CanPublish(session) &&
                (prepared.Sequence > session.Sequence || refresh && prepared.Sequence == session.Sequence))
            {
                if (!ReferenceEquals(previous, session.Display))
                {
                    previous = session.Display;
                    continue;
                }
                session.Apply(prepared, refresh);
            }
            return;
        }
    }

    public void InvalidateQuery(string query)
    {
        dispatcher.VerifyAccess();
        if (Current is { } session && session.Query != query) Invalidate();
    }

    public void InvalidateMetadata() { dispatcher.VerifyAccess(); Invalidate(); }

    private void Invalidate()
    {
        if (Current is { } session) Invalidate(session);
    }

    private void Invalidate(FilmSearchSession session)
    {
        if (session.Retired) return;
        session.Resuming = false; session.Commanding = false;
        session.Retired = true; session.Stopped = true;
        session.Changed -= SessionChanged;
        session.Observation?.Cancel();
        QueueStop(session);
        if (ReferenceEquals(Current, session)) Current = null;
        _ = ReleaseAsync(session);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private Task ReleaseAsync(FilmSearchSession session) => session.Releasing ??= ReleaseCoreAsync(session);

    private static async Task ReleaseAttachmentAsync(FilmPlaybackSession.Transport client, RuntimeConnection connection,
        string sessionId, string attachmentId)
    {
        if (connection.Revoked.IsCancellationRequested) return;
        try { await client.CallAsync("search.release", new { sessionId, attachmentId }, connection.Revoked); }
        catch (Exception error) when (connection.Revoked.IsCancellationRequested || IsStaleSession(error)) { }
    }

    private async Task ReleaseCoreAsync(FilmSearchSession session)
    {
        await session.Work;
        session.Observation?.Cancel();
        await session.Observing;
        try
        {
            if (session.Id.Length > 0 && session.Connection is { } connection)
                await ReleaseAttachmentAsync(session.Client!, connection, session.Id, session.AttachmentId);
        }
        catch (Exception error) { if (!IsStaleSession(error)) session.Fail(error); }
        finally
        {
            session.Changed -= SessionChanged;
            session.Observation?.Dispose();
            session.Observation = null;
            session.Execution.Dispose();
            session.Control.Dispose();
            sessions.Remove(session);
        }
    }

    private void SessionChanged(object? sender, EventArgs e)
    {
        if (!closed && ReferenceEquals(Current, sender)) Changed?.Invoke(this, EventArgs.Empty);
    }

    public Task PrepareShutdownAsync()
    {
        dispatcher.VerifyAccess();
        if (preparation is not null) return preparation;
        stopping = true;
        return preparation = DrainAsync();
    }

    private async Task DrainAsync()
    {
        var active = sessions.ToArray();
        foreach (var session in active)
        {
            session.Observation?.Cancel();
            if (session.Releasing is not null || ReferenceEquals(session.Work, session.Stopping)) continue;
            session.Resuming = false; session.Commanding = false;
            session.Stopped = true;
            _ = QueueStop(session);
        }
        await Task.WhenAll(active.Select(session => session.Work));
        foreach (var session in active) session.Observation?.Cancel();
        await Task.WhenAll(active.Select(session => session.Observing));
        await Task.WhenAll(active.Select(session => session.Releasing ?? Task.CompletedTask));
    }

    public ValueTask DisposeAsync()
    {
        dispatcher.VerifyAccess();
        if (disposal is not null) return new(disposal);
        var drained = PrepareShutdownAsync();
        closed = true;
        return new(disposal = CloseAsync(drained));
    }

    private async Task CloseAsync(Task drained)
    {
        await drained;
        foreach (var session in sessions.ToArray()) await ReleaseAsync(session);
    }
}
