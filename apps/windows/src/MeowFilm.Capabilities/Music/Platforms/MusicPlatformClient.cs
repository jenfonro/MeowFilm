// SPDX-License-Identifier: GPL-3.0-only
using System.Text.Json;
using System.Text.Json.Serialization;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Capabilities.Platforms;

/// <summary>Borrows the App runtime. Native leases authorize publication; Node owns protocols and physical reads.</summary>
internal sealed class MusicPlatformClient(IRuntimeClient runtime) : IAsyncDisposable, IRuntimeRecoveryScope
{
    private sealed class Scope
    {
        internal CancellationTokenSource Reads = new();
        internal readonly SemaphoreSlim Publication = new(1, 1);
        internal Task Reset = Task.CompletedTask;
        internal MusicPlatformSession? Published;
        internal bool Initialized;
        internal RuntimeConnection? PublishedConnection;
        internal Exception? PublicationFailure;
    }
    private static readonly JsonSerializerOptions Json = new()
    { PropertyNamingPolicy = JsonNamingPolicy.CamelCase, DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull };
    private readonly object gate = new();
    private readonly Dictionary<string, Scope> scopes = new(StringComparer.Ordinal);
    private readonly Dictionary<Task, Scope?> active = [];
    private IMusicPlatformSessionSource? sessions;
    private bool closed;
    private Task? disposal;
    private Action<MusicPlatformSession>? dispatched;
    internal void BindSessions(IMusicPlatformSessionSource source, Action<MusicPlatformSession> onRequest) =>
        (sessions, dispatched) = (source, onRequest);
    public Task PrepareRuntimeRecoveryAsync(CancellationToken token)
    {
        // The previous transport has already retired. Never publish into recovery.
        lock (gate)
        {
            foreach (var scope in scopes.Values)
            {
                scope.Initialized = false;
                scope.PublishedConnection = null;
                scope.Published = null;
                scope.PublicationFailure = null;
            }
        }
        return Task.CompletedTask;
    }
    public void ResumeAfterRuntimeRecovery() { }

    private Scope State(string platform)
    {
        lock (gate)
        {
            if (closed) throw new MusicPlatformException("CLOSED");
            if (!scopes.TryGetValue(platform, out var scope)) scopes[platform] = scope = new();
            return scope;
        }
    }
    private static bool Same(MusicPlatformSession? left, MusicPlatformSession? right) =>
        left?.Scope == right?.Scope && left?.Generation == right?.Generation &&
        left?.UserId == right?.UserId && left?.Cookie == right?.Cookie;
    private void Current(MusicPlatformSession? session)
    {
        lock (gate)
            if (closed) throw new MusicPlatformException("CLOSED");
        if (session is not null && sessions is not null && !sessions.IsCurrent(session))
            throw new MusicPlatformException("STALE_SESSION");
    }
    private static JsonElement Value(JsonElement reply)
    {
        if (!reply.GetProperty("ok").GetBoolean())
        {
            string? code = reply.GetProperty("code").GetString();
            if (string.IsNullOrEmpty(code)) throw new JsonException();
            int? retry = null;
            if (reply.TryGetProperty("details", out var details) && details.ValueKind == JsonValueKind.Object &&
                details.TryGetProperty("retryAfterSeconds", out var retryValue) && retryValue.TryGetInt32(out var seconds)) retry = seconds;
            throw new MusicPlatformException(code, retryAfterSeconds: retry);
        }
        return reply.GetProperty("value").Clone();
    }
    private async Task<JsonElement> Call(string method, object parameters, CancellationToken token, TimeSpan? timeout = null,
        bool smsSend = false, IRuntimeClient? client = null)
    {
        try
        {
            return Value(await (timeout is { } deadline
                ? (client ?? runtime).CallAsync(method, parameters, deadline, token)
                : (client ?? runtime).CallAsync(method, parameters, token)).ConfigureAwait(false));
        }
        catch (MusicPlatformException) { throw; } // A received Node error is a definite protocol result.
        catch (Exception) when (smsSend) { throw new MusicPlatformException("SMS_SEND_UNCONFIRMED"); }
        catch (BridgeException error) { throw new MusicPlatformException(error.Code); }
        catch (Exception error) when (error is JsonException or InvalidOperationException or KeyNotFoundException)
        { throw new MusicPlatformException("INVALID_RESPONSE"); }
    }
    private static JsonElement WriteFailure(string status, string code) =>
        JsonSerializer.SerializeToElement(new { status, errorCode = code });
    private static void Published(JsonElement receipt)
    {
        if (!receipt.TryGetProperty("published", out var published) || published.ValueKind != JsonValueKind.True)
            throw new MusicPlatformException("COMMIT_UNKNOWN");
    }
    private async Task<JsonElement> CallWrite(object parameters, IRuntimeClient client)
    {
        try
        {
            var reply = await client.CallAsync("music.platform.request", parameters, CancellationToken.None).ConfigureAwait(false);
            // Node's write operations return a receipt once dispatched. An envelope
            // rejection is therefore before that boundary, unlike a lost exchange.
            if (reply.GetProperty("ok").GetBoolean()) return reply.GetProperty("value").Clone();
            string? code = reply.GetProperty("code").GetString();
            if (string.IsNullOrEmpty(code)) throw new JsonException();
            return WriteFailure("notSent", code);
        }
        catch (BridgeException error) { return WriteFailure("unknown", error.Code); }
        catch (OperationCanceledException) { return WriteFailure("unknown", "CANCELLED"); }
        catch (Exception error) when (error is JsonException or InvalidOperationException or KeyNotFoundException)
        { return WriteFailure("unknown", "INVALID_RESPONSE"); }
    }
    private async Task<IRuntimeClient> Publish(string platform, Scope scope, MusicPlatformSession? session, CancellationToken token)
    {
        await scope.Publication.WaitAsync(token).ConfigureAwait(false);
        try
        {
            token.ThrowIfCancellationRequested();
            Current(session);
            var connection = runtime is IRuntimeConnectionSource source
                ? await source.CaptureConnectionAsync(token).ConfigureAwait(false) : null;
            var client = connection?.Client ?? runtime;
            lock (gate)
            {
                connection?.Revoked.ThrowIfCancellationRequested();
                if (scope.Initialized && scope.PublishedConnection == connection && Same(scope.Published, session))
                    return client;
                scope.Initialized = false;
            }
            Current(session);
            token.ThrowIfCancellationRequested();
            var receipt = await Call("music.platform.session.update", new
            { platform, session = session is null ? null : new
                { scope = session.Scope, userId = session.UserId, cookie = session.Cookie }
            }, token, client: client).ConfigureAwait(false);
            Published(receipt);
            Current(session);
            lock (gate)
            {
                token.ThrowIfCancellationRequested();
                if (closed) throw new MusicPlatformException("CLOSED");
                connection?.Revoked.ThrowIfCancellationRequested();
                scope.Published = session; scope.Initialized = true; scope.PublishedConnection = connection; scope.PublicationFailure = null;
            }
            return client;
        }
        catch (BridgeException error) { throw new MusicPlatformException(error.Code); }
        finally { scope.Publication.Release(); }
    }
    private Task<JsonElement> Start(Func<Task<JsonElement>> action, Scope? scope = null)
    {
        Task<JsonElement> work;
        lock (gate)
        {
            if (closed) throw new MusicPlatformException("CLOSED");
            async Task<JsonElement> Run() { await Task.Yield(); return await action().ConfigureAwait(false); }
            work = Run(); active.Add(work, scope);
        }
        _ = work.ContinueWith(done =>
        { _ = done.Exception; lock (gate) active.Remove(work); }, CancellationToken.None,
            TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
        return work;
    }
    internal async Task<JsonElement> ReadAsync(string platform, string operation, object parameters, CancellationToken token)
    {
        var session = platform is "wy" or "tx" or "kg" && sessions is not null
            ? await sessions.AcquireAsync(platform, token).ConfigureAwait(false) : null;
        return await RequestAsync(platform, operation, parameters, session, token).ConfigureAwait(false);
    }
    internal Task<JsonElement> RequestAsync(string platform, string operation, object parameters,
        MusicPlatformSession? session, CancellationToken token, Action? authority = null)
    {
        if (token.IsCancellationRequested)
            return RequestAsync(platform, operation, static () => default, session, token, authority);
        var input = JsonSerializer.SerializeToElement(parameters, Json);
        return RequestAsync(platform, operation, () => input, session, token, authority);
    }
    // Official recordings are projected after account publication, at actual dispatch.
    internal Task<JsonElement> RequestAsync(string platform, string operation, Func<JsonElement> parameters,
        MusicPlatformSession? session, CancellationToken token, Action? authority = null)
    {
        bool write = operation is "sync.write" or "dailyStyle.save" or "feedback.send" or "feedback.upload" or "vip.checkIn";
        if (token.IsCancellationRequested)
            return write ? Task.FromResult(WriteFailure("notSent", "CANCELLED")) : Task.FromCanceled<JsonElement>(token);
        var scope = State(platform);
        CancellationToken revoked; Task reset;
        lock (gate)
        {
            if (closed) throw new MusicPlatformException("CLOSED");
            revoked = scope.Reads.Token; reset = scope.Reset;
        }
        var account = session?.UserId == "0" ? null : session;
        return Start(async () =>
        {
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, revoked);
            IRuntimeClient client;
            try
            {
                linked.Token.ThrowIfCancellationRequested(); authority?.Invoke();
                await reset.WaitAsync(linked.Token).ConfigureAwait(false);
                client = await Publish(platform, scope, account, linked.Token).ConfigureAwait(false);
                Current(account); authority?.Invoke(); linked.Token.ThrowIfCancellationRequested();
            }
            catch (Exception error) when (write)
            {
                return WriteFailure("notSent", error switch
                {
                    MusicPlatformException known => known.Code,
                    MeowFilm.Capabilities.Accounts.MusicAccountException known => known.Code,
                    MeowFilm.Capabilities.Library.MusicLibraryException known => known.Code,
                    OperationCanceledException => "CANCELLED", _ => "INVALID_RESPONSE"
                });
            }
            if (account is not null && operation != "account.profile") dispatched?.Invoke(account);
            var input = parameters();
            var envelope = new { platform, operation, @params = input };
            if (write) return await CallWrite(envelope, client).ConfigureAwait(false);
            // The existing token worker owns a 45s budget. Only its preparation
            // request borrows the original 60s transport deadline.
            TimeSpan? timeout = platform == "wy" && operation == "sync.prepare" ? TimeSpan.FromSeconds(65) :
                operation == "sync.read" ? TimeSpan.FromSeconds(120) : null;
            JsonElement value;
            try { value = await Call("music.platform.request", envelope, linked.Token, timeout, client: client).ConfigureAwait(false); }
            catch (MusicPlatformException error) when ((error.Code is "CLOSED" or "DISCONNECTED") &&
                (operation is "search" or "song" or "playlists" or "playlist" or "playlist.complete" or "home" or "channels" or
                    "channel" or "personalPlaylists" or "daily" or "dailyStyle.get" or "fm" or "heartbeat" or
                    "similar" or "queueRecommendations" or "album" or "artist" or
                    "charts" or "chorus" or "lyrics" or "audio" or "account.profile" or "sync.read") &&
                !linked.IsCancellationRequested && runtime is IRuntimeRecovery { State: not RuntimeConnectionState.Closed })
            {
                Current(account); authority?.Invoke();
                client = await Publish(platform, scope, account, linked.Token).ConfigureAwait(false);
                value = await Call("music.platform.request", envelope, linked.Token, timeout, client: client).ConfigureAwait(false);
            }
            Current(account); authority?.Invoke();
            return value;
        }, scope);
    }
    internal Task<JsonElement> CandidateAsync(string platform, string operation, object parameters,
        string? cookie, string userId, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        var scope = State(platform);
        CancellationToken revoked; Task reset;
        lock (gate)
        {
            if (closed) throw new MusicPlatformException("CLOSED");
            revoked = scope.Reads.Token; reset = scope.Reset;
        }
        var input = JsonSerializer.SerializeToElement(parameters, Json);
        return Start(async () =>
        {
            // QR cancellation is the control operation that drains a retired
            // challenge. The session invalidation it accompanies cannot cancel it.
            using var linked = operation == "qr.cancel"
                ? CancellationTokenSource.CreateLinkedTokenSource(token)
                : CancellationTokenSource.CreateLinkedTokenSource(token, revoked);
            linked.Token.ThrowIfCancellationRequested();
            if (operation == "qr.cancel")
            { lock (gate) if (closed) throw new MusicPlatformException("CLOSED"); }
            else
            {
                await reset.WaitAsync(linked.Token).ConfigureAwait(false);
                Current(null);
                Exception? failure; lock (gate) failure = scope.PublicationFailure;
                if (failure is not null) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failure).Throw();
            }
            return await Call("music.platform.request", new
            { platform, operation, @params = input, candidate = cookie is null ? null : new { cookie, userId }
            }, operation == "sms.send" ? CancellationToken.None : linked.Token,
                smsSend: operation == "sms.send").ConfigureAwait(false);
        }, scope);
    }
    internal async Task RevokePlatformAsync(string platform, CancellationToken token = default)
    {
        await ResetPlatform(platform, State(platform)).WaitAsync(token).ConfigureAwait(false);
    }

    internal void Invalidate(string? platform = null)
    {
        KeyValuePair<string, Scope>[] targets;
        lock (gate) targets = scopes.Where(pair => platform is null || pair.Key == platform).ToArray();
        foreach (var (target, scope) in targets) _ = ResetPlatform(target, scope);
    }

    private Task ResetPlatform(string platform, Scope scope)
    {
        CancellationTokenSource previousReads;
        Task reset;
        lock (gate)
        {
            if (closed) return disposal ?? Task.CompletedTask;
            previousReads = scope.Reads;
            scope.Reads = new();
            scope.Initialized = false;
            scope.Published = null;
            scope.PublishedConnection = null;
            var previousReset = scope.Reset;
            var retiring = active.Where(pair => pair.Value == scope).Select(pair => pair.Key).ToArray();
            reset = Start(async () =>
            {
                await previousReset.ConfigureAwait(false);
                try
                {
                    // Node acknowledges session removal only after this platform has drained.
                    await Publish(platform, scope, null, CancellationToken.None).ConfigureAwait(false);
                }
                catch (Exception error)
                {
                    lock (gate) scope.PublicationFailure = error;
                    throw;
                }
                finally
                {
                    // Callers own individual errors. Revocation also waits for already-dispatched writes.
                    await Task.WhenAll(retiring).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
                }
                return default;
            });
            scope.Reset = reset.ContinueWith(done => { _ = done.Exception; }, CancellationToken.None,
                TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
        }
        try { previousReads.Cancel(); }
        finally { previousReads.Dispose(); }
        return reset;
    }
    internal Task<JsonElement> ClearAsync(string? platform, CancellationToken token) =>
        Start(() => Call("music.platform.cache.clear", new { platform }, token));
    internal async Task DrainAsync()
    {
        try { await DrainActiveAsync().ConfigureAwait(false); }
        finally
        {
            Task? closing; lock (gate) closing = disposal;
            if (closing is not null) await closing.ConfigureAwait(false);
        }
    }
    private async Task DrainActiveAsync()
    {
        while (true)
        {
            Task[] work; lock (gate) work = active.Keys.ToArray();
            if (work.Length == 0)
            {
                Exception? failure;
                lock (gate) failure = scopes.Values.Select(scope => scope.PublicationFailure).FirstOrDefault(error => error is not null);
                if (failure is not null) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failure).Throw();
                return;
            }
            try { await Task.WhenAll(work).ConfigureAwait(false); } catch { }
        }
    }
    public ValueTask DisposeAsync()
    {
        CancellationTokenSource[] toCancel;
        TaskCompletionSource cancelDone;
        Task task;
        lock (gate)
        {
            if (disposal is not null) return new(disposal);
            closed = true;
            toCancel = new CancellationTokenSource[scopes.Count];
            int index = 0;
            foreach (var scope in scopes.Values)
            {
                toCancel[index++] = scope.Reads;
            }
            cancelDone = new(TaskCreationOptions.RunContinuationsAsynchronously);
            task = disposal = Close(cancelDone.Task);
        }
        try
        {
            foreach (var reads in toCancel)
            {
                try { reads.Cancel(); }
                catch (AggregateException) { }
                catch (ObjectDisposedException) { }
            }
        }
        finally { cancelDone.TrySetResult(); }
        return new(task);
    }
    private async Task Close(Task cancellationSettled)
    {
        await Task.Yield();
        await cancellationSettled.ConfigureAwait(false);
        // Publication acknowledgements include Node's physical cancellation drain.
        var resets = scopes.Select(async pair =>
        {
            await pair.Value.Publication.WaitAsync().ConfigureAwait(false);
            try
            {
                if (runtime is IRuntimeLifetime { ShutdownCompletion: { } shutdown })
                    await shutdown.ConfigureAwait(false);
                else
                {
                    try
                    {
                        Published(await Call("music.platform.session.update",
                            new { platform = pair.Key, session = (object?)null }, CancellationToken.None).ConfigureAwait(false));
                    }
                    catch (MusicPlatformException error) when (error.Code == "CLOSED" &&
                        runtime is IRuntimeLifetime { ShutdownCompletion: not null })
                    {
                        await ((IRuntimeLifetime)runtime).ShutdownCompletion!.ConfigureAwait(false);
                    }
                }
                pair.Value.PublicationFailure = null;
            }
            finally { pair.Value.Publication.Release(); }
        }).ToArray();
        try { await Task.WhenAll(resets).ConfigureAwait(false); }
        finally
        {
            try { await DrainActiveAsync().ConfigureAwait(false); }
            finally { foreach (var scope in scopes.Values) { scope.Reads.Dispose(); scope.Publication.Dispose(); } }
        }
    }
}
