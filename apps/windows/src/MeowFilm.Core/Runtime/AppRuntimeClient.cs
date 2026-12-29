using System.Text.Json;
using System.Runtime.CompilerServices;
using MeowFilm.Core.Debug;

namespace MeowFilm.Core.Runtime;

/// <summary>The App's one script runtime connection. The App starts it once after composing
/// its owners; starting the host executes no script. Explicit recovery replaces only a failed
/// transport and never replays a business operation.</summary>
public sealed class AppRuntimeClient : IRuntimeClient, IRuntimeImageClient, IRuntimeRecovery, IRuntimeLifetime, IRuntimeConnectionSource, IRuntimeSettingsNotifications, IDebugRuntimeHost, IAsyncDisposable
{
    private sealed class SessionLease
    {
        internal readonly CancellationTokenSource Cancellation = new();
        internal readonly CancellationToken Token;
        internal readonly TaskCompletionSource<IRuntimeSession> Start = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal Task? Retirement;
        internal CancellationTokenRegistration Disconnected;
        internal bool StartupCleanupFailed;
        internal SessionLease() { Token = Cancellation.Token; }
    }
    private readonly Func<CancellationToken, Task<IRuntimeSession>> factory;
    private readonly CancellationTokenSource lifetime = new();
    private readonly object gate = new();
    private readonly List<IRuntimeRecoveryScope> scopes = [];
    private SessionLease? current;
    private Task? recovery, disposal;
    private bool closed, recoveryFailed;
    private readonly Action<string?, int?>? onRuntimeEndpointChanged;

    public AppRuntimeClient(Func<CancellationToken, Task<IRuntimeSession>> factory,
        Action<string?, int?>? onRuntimeEndpointChanged = null)
    {
        this.factory = factory;
        this.onRuntimeEndpointChanged = onRuntimeEndpointChanged;
    }

    /// <summary>Begins the single start attempt. Recovery scopes register before this call;
    /// the result is observed through State and through each request.</summary>
    public async Task StartAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        SessionLease lease;
        lock (gate)
        {
            if (closed) throw new BridgeException("CLOSED");
            if (current is not null) throw new BridgeException("INVALID_MESSAGE");
            current = lease = NewSessionLease();
        }
        await StartSessionAsync(lease).ConfigureAwait(false);
        cancellationToken.ThrowIfCancellationRequested();
    }
    public bool HasStarted { get { lock (gate) return current is not null; } }
    public Task? ShutdownCompletion { get { lock (gate) return disposal; } }
    public RuntimeConnectionState State
    {
        get
        {
            lock (gate)
            {
                if (closed) return RuntimeConnectionState.Closed;
                if (recovery is { IsCompleted: false }) return RuntimeConnectionState.Recovering;
                if (recoveryFailed) return RuntimeConnectionState.Failed;
                if (current is null) return RuntimeConnectionState.Dormant;
                if (!current.Start.Task.IsCompleted) return RuntimeConnectionState.Starting;
                return current.Start.Task.IsCompletedSuccessfully && current.Start.Task.Result.IsConnected
                    ? RuntimeConnectionState.Ready : RuntimeConnectionState.Failed;
            }
        }
    }
    public bool CanRetry => State == RuntimeConnectionState.Failed;
    private IRuntimeSession? ConnectedSession
    {
        get
        {
            lock (gate) return !closed && current?.Start.Task is { IsCompletedSuccessfully: true } start &&
                start.Result.IsConnected ? start.Result : null;
        }
    }
    public bool IsConnected => ConnectedSession is not null;
    public string? BaseUrl => ConnectedSession?.BaseUrl;
    public int? RuntimePid => ConnectedSession?.ProcessId;
    public async Task<DebugNodeInvokeResult> InvokeDebugAsync(string path, JsonElement? input, TimeSpan timeout, CancellationToken cancellationToken)
    { var session = await WaitForSessionAsync(cancellationToken).ConfigureAwait(false); return await session.InvokeDebugRawAsync(path, input, timeout, cancellationToken).ConfigureAwait(false); }
    public async Task<DebugNodeForwardResult> SendNodeDebugRequestAsync(HttpMethod method, string path, object? body, TimeSpan timeout, CancellationToken cancellationToken)
    { var session = await WaitForSessionAsync(cancellationToken).ConfigureAwait(false); return await session.SendNodeDebugRequestAsync(method, path, body, timeout, cancellationToken).ConfigureAwait(false); }
    private async Task<IRuntimeSession> WaitForSessionAsync(CancellationToken token)
    {
        SessionLease lease; lock (gate) { if (closed || current is null) throw DebugApiException.RuntimeUnavailable("Node runtime is not connected."); lease = current; }
        try { var session = await lease.Start.Task.WaitAsync(token).ConfigureAwait(false); if (!session.IsConnected) throw DebugApiException.RuntimeUnavailable("Node runtime is not connected."); return session; }
        catch (BridgeException) { throw; } catch (OperationCanceledException) { throw; } catch { throw DebugApiException.RuntimeUnavailable("Node runtime is not connected."); }
    }
    public Task<RuntimeConnection> CaptureConnectionAsync(CancellationToken cancellationToken = default) =>
        ExecuteAsync((session, token) => session.CaptureConnectionAsync(token), cancellationToken);
    public async IAsyncEnumerable<JsonElement> EventsAsync(string module, Guid sessionId, long after = 0,
        [EnumeratorCancellation] CancellationToken cancellationToken = default)
    {
        var connection = await CaptureConnectionAsync(cancellationToken).ConfigureAwait(false);
        using var observation = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, connection.Revoked);
        await foreach (var value in connection.Client.EventsAsync(module, sessionId, after, observation.Token).ConfigureAwait(false))
            yield return value;
    }
    public async Task NotifySettingsChangedAsync(RuntimeSettingsChange change, CancellationToken cancellationToken = default)
    {
        if (State is not (RuntimeConnectionState.Starting or RuntimeConnectionState.Ready)) return;
        var reply = await CallAsync("runtime.settings.changed", change.ToWirePayload(),
            TimeSpan.FromSeconds(5), cancellationToken).ConfigureAwait(false);
        if (!reply.TryGetProperty("ok", out var okProp) || okProp.ValueKind != JsonValueKind.True)
        {
            var code = reply.TryGetProperty("code", out var codeProp) && codeProp.ValueKind == JsonValueKind.String
                ? codeProp.GetString()
                : null;
            throw new BridgeException(string.IsNullOrEmpty(code) ? "INVALID_RESPONSE" : code);
        }
    }
    public async Task<RuntimeSettingsDelivery> NotifySettingsChangedWithResultAsync(RuntimeSettingsChange change, CancellationToken cancellationToken = default)
    {
        var state = State;
        if (state is RuntimeConnectionState.Dormant or RuntimeConnectionState.Closed)
            return new RuntimeSettingsDelivery.RuntimeNotStarted();
        if (state is RuntimeConnectionState.Failed or RuntimeConnectionState.Recovering)
            return new RuntimeSettingsDelivery.Failed("RUNTIME_UNAVAILABLE");
        try
        {
            var reply = await CallAsync("runtime.settings.changed", change.ToWirePayload(),
                TimeSpan.FromSeconds(5), cancellationToken).ConfigureAwait(false);
            if (reply.TryGetProperty("ok", out var okProp) && okProp.ValueKind == JsonValueKind.True)
                return new RuntimeSettingsDelivery.Delivered();
            var code = reply.TryGetProperty("code", out var codeProp) && codeProp.ValueKind == JsonValueKind.String
                ? codeProp.GetString() : null;
            var failure = new RuntimeSettingsDelivery.Failed(string.IsNullOrEmpty(code) ? "INVALID_RESPONSE" : code);
            DebugLog.Warn(DebugCategories.RuntimeBridge, "settings", "notify.failed", new { block = change.Block, code = failure.ErrorCode });
            return failure;
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception error)
        {
            var code = error is BridgeException bridge ? bridge.Code : "RUNTIME_UNAVAILABLE";
            DebugLog.Warn(DebugCategories.RuntimeBridge, "settings", "notify.failed", new { block = change.Block, code }, error: error);
            return new RuntimeSettingsDelivery.Failed(code);
        }
    }
    public void NotifySettingsChanged(RuntimeSettingsChange change) => _ = ObserveSettingsChangedAsync(change);
    private async Task ObserveSettingsChangedAsync(RuntimeSettingsChange change)
    {
        try { await NotifySettingsChangedAsync(change).ConfigureAwait(false); }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.RuntimeBridge, "settings", "notify.failed", new { block = change.Block }, error: error);
        }
    }
    public void RegisterRecoveryScope(IRuntimeRecoveryScope scope)
    {
        ArgumentNullException.ThrowIfNull(scope);
        lock (gate)
        {
            if (closed) throw new BridgeException("CLOSED");
            if (current is not null || scopes.Any(item => ReferenceEquals(item, scope)))
                throw new BridgeException("INVALID_MESSAGE");
            scopes.Add(scope);
        }
    }
    public Task<JsonElement> CallAsync(string method, object? parameters = null,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (!RuntimeHttpProtocol.ValidMethod(method)) throw new BridgeException("INVALID_MESSAGE");
        // Rule consumers own cancellation and must drain their accepted exchange
        // before retiring a book, browser interaction or native module.
        return ExecuteAsync((session, token) => session.CallAsync(method, parameters, token), cancellationToken);
    }
    public Task<JsonElement> CallAsync(string method, object? parameters, TimeSpan timeout,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (!RuntimeHttpProtocol.ValidMethod(method)) throw new BridgeException("INVALID_MESSAGE");
        return ExecuteAsync((session, token) => session.CallAsync(method, parameters, timeout, token), cancellationToken);
    }
    public Task<JsonElement> UploadSourceAsync(string module, string installationId, long sourceRevision,
        ReadOnlyMemory<byte> source, string? basename = null, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        return ExecuteAsync((session, token) => session.UploadSourceAsync(module, installationId,
            sourceRevision, source, basename, token), cancellationToken);
    }
    public Task<byte[]> ReadImageAsync(string reference, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (!RuntimeHttpProtocol.ValidImageReference(reference)) throw new BridgeException("INVALID_REQUEST");
        return ExecuteAsync((session, token) => session.ReadImageAsync(reference, token),
            cancellationToken);
    }
    private async Task<T> ExecuteAsync<T>(Func<IRuntimeSession, CancellationToken, Task<T>> invoke,
        CancellationToken cancellationToken)
    {
        SessionLease lease;
        lock (gate)
        {
            if (closed || recoveryFailed || recovery is { IsCompleted: false } || current is null)
                throw new BridgeException("CLOSED");
            lease = current;
        }
        CancellationTokenSource request;
        lock (gate)
        {
            if (closed || !ReferenceEquals(current, lease)) throw new BridgeException("CLOSED");
            request = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, lease.Token);
        }
        using (request)
        {
            var session = await lease.Start.Task.ConfigureAwait(false);
            request.Token.ThrowIfCancellationRequested();
            return await invoke(session, request.Token).ConfigureAwait(false);
        }
    }
    private SessionLease NewSessionLease()
    {
        var lease = new SessionLease(); Observe(lease.Start.Task); return lease;
    }
    private async Task StartSessionAsync(SessionLease lease)
    {
        IRuntimeSession? session = null;
        try
        {
            var task = factory(lease.Cancellation.Token) ?? throw new BridgeException("INTERNAL");
            Observe(task);
            session = await task.ConfigureAwait(false) ?? throw new BridgeException("INTERNAL");
            var connection = await session.CaptureConnectionAsync(lease.Token).ConfigureAwait(false);
            onRuntimeEndpointChanged?.Invoke(session.BaseUrl, session.ProcessId);
            lease.Disconnected = connection.Revoked.Register(() => onRuntimeEndpointChanged?.Invoke(null, null));
            lease.Start.TrySetResult(session);
        }
        catch (Exception error)
        {
            lease.StartupCleanupFailed = error is RuntimeStartupCleanupException;
            if (session is not null)
            {
                try { await session.DisposeAsync().ConfigureAwait(false); }
                catch (Exception cleanupError)
                {
                    lease.StartupCleanupFailed = true;
                    DebugLog.Warn(DebugCategories.RuntimeBridge, "runtime.start", "cleanup.failed", error: cleanupError);
                }
            }
            onRuntimeEndpointChanged?.Invoke(null, null);
            DebugLog.Warn(DebugCategories.RuntimeBridge, "runtime.start", "failed", error: error);
            lease.Start.TrySetException(new BridgeException(error is BridgeException known ? known.Code :
                error is OperationCanceledException ? (lease.Token.IsCancellationRequested ? "CLOSED" : "CANCELLED") : "INTERNAL"));
        }
    }
    public Task RetryAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        Task work; TaskCompletionSource? completion = null; SessionLease? previous = null;
        IRuntimeRecoveryScope[] selected = [];
        lock (gate)
        {
            if (closed) throw new BridgeException("CLOSED");
            if (recovery is { IsCompleted: false }) work = recovery;
            else
            {
                if (!CanRetry || current is null) throw new BridgeException("INVALID_MESSAGE");
                previous = current; selected = scopes.ToArray();
                completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
                recovery = work = completion.Task; Observe(work);
            }
        }
        if (completion is not null) _ = RecoverAsync(previous!, selected, completion);
        // Only the caller's wait is cancelled; retiring ownership is never abandoned.
        return cancellationToken.CanBeCanceled ? work.WaitAsync(cancellationToken) : work;
    }
    private async Task RecoverAsync(SessionLease previous, IRuntimeRecoveryScope[] selected, TaskCompletionSource completion)
    {
        try
        {
            await RetireAsync(previous).ConfigureAwait(false);
            lifetime.Token.ThrowIfCancellationRequested();
            foreach (var scope in selected)
                await scope.PrepareRuntimeRecoveryAsync(lifetime.Token).ConfigureAwait(false);
            SessionLease next;
            lock (gate)
            {
                if (closed) throw new BridgeException("CLOSED");
                next = NewSessionLease(); current = next;
            }
            await StartSessionAsync(next).ConfigureAwait(false);
            var session = await next.Start.Task.ConfigureAwait(false);
            lock (gate) { if (closed || !session.IsConnected) throw new BridgeException("CLOSED"); recoveryFailed = false; }
            foreach (var scope in selected) scope.ResumeAfterRuntimeRecovery();
            completion.TrySetResult();
        }
        catch (Exception error)
        {
            lock (gate) recoveryFailed = true;
            completion.TrySetException(new BridgeException(error is BridgeException known ? known.Code :
                lifetime.IsCancellationRequested ? "CLOSED" : "INTERNAL"));
        }
    }
    private Task RetireAsync(SessionLease lease)
    {
        TaskCompletionSource completion;
        lock (gate)
        {
            if (lease.Retirement is not null) return lease.Retirement;
            completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
            lease.Retirement = completion.Task; Observe(completion.Task);
        }
        // Cancellation invokes borrowed-token callbacks, which may reenter this owner.
        _ = RetireCoreAsync(lease, completion); return completion.Task;
    }
    private async Task RetireCoreAsync(SessionLease lease, TaskCompletionSource completion)
    {
        Exception? firstFailure = null;
        try { onRuntimeEndpointChanged?.Invoke(null, null); } catch (Exception error) { firstFailure ??= error; }
        // Propagate revocation through linked capabilities before the first await.
        Task? cancellation = null;
        try { cancellation = lease.Cancellation.CancelAsync(); } catch (Exception error) { firstFailure ??= error; }
        IRuntimeSession? session = null;
        try { session = await lease.Start.Task.ConfigureAwait(false); }
        catch (Exception error) { if (lease.StartupCleanupFailed) firstFailure ??= error; }
        if (session is not null)
        { try { await session.DisposeAsync().ConfigureAwait(false); } catch (Exception error) { firstFailure ??= error; } }
        if (cancellation is not null)
        { try { await cancellation.ConfigureAwait(false); } catch (Exception error) { firstFailure ??= error; } }
        try { lease.Disconnected.Dispose(); } catch (Exception error) { firstFailure ??= error; }
        try { lock (gate) lease.Cancellation.Dispose(); } catch (Exception error) { firstFailure ??= error; }
        if (firstFailure is not null) completion.TrySetException(firstFailure);
        else completion.TrySetResult();
    }
    public ValueTask DisposeAsync()
    {
        TaskCompletionSource completion; Task? recovering;
        lock (gate)
        {
            if (disposal is not null) return new(disposal);
            closed = true; recovering = recovery;
            completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
            disposal = completion.Task; Observe(disposal);
        }
        _ = DisposeCoreAsync(recovering, completion); return new(disposal);
    }
    private async Task DisposeCoreAsync(Task? recovering, TaskCompletionSource completion)
    {
        Exception? firstFailure = null;
        Task? cancellation = null;
        try { cancellation = lifetime.CancelAsync(); } catch (Exception error) { firstFailure ??= error; }
        SessionLease? lease; lock (gate) lease = current;
        Task? retiring = lease is null ? null : RetireAsync(lease);
        // Pending recovery callbacks must not postpone the current lease's revocation.
        if (cancellation is not null) { try { await cancellation.ConfigureAwait(false); } catch (Exception error) { firstFailure ??= error; } }
        if (recovering is not null) { try { await recovering.ConfigureAwait(false); } catch (Exception error) { firstFailure ??= error; } }
        if (retiring is not null) { try { await retiring.ConfigureAwait(false); } catch (Exception error) { firstFailure ??= error; } }
        try { lock (gate) scopes.Clear(); } catch (Exception error) { firstFailure ??= error; }
        try { lifetime.Dispose(); } catch (Exception error) { firstFailure ??= error; }
        if (firstFailure is not null) completion.TrySetException(firstFailure);
        else completion.TrySetResult();
    }
    private static void Observe(Task task) => _ = task.ContinueWith(done => { _ = done.Exception; },
        CancellationToken.None, TaskContinuationOptions.OnlyOnFaulted | TaskContinuationOptions.ExecuteSynchronously,
        TaskScheduler.Default);
}
