using System.Text.Json;
using System.Text.Json.Nodes;
using MeowFilm.Capabilities.Accounts;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Core.Debug;
using MeowFilm.Core;

namespace MeowFilm.Capabilities.Sync;

public sealed record MusicLibrarySyncResult(
    bool Ok,
    string Code,
    string Phase,
    long Revision,
    IReadOnlyDictionary<string, MusicSyncPlatformRecord>? Platforms,
    MusicSyncConfirmationRecord? Confirmation,
    IReadOnlyList<MusicSyncIssueRecord> Issues,
    bool LocalOnly = false)
{
    internal static MusicLibrarySyncResult FromSnapshot(MusicCollectionSyncSnapshot snapshot)
    {
        var s = snapshot.State;
        return new(true, s.StatusCode, s.StatusPhase, s.Revision, s.Platforms, s.Confirmation, s.Issues);
    }

    internal static MusicLibrarySyncResult Failed(string code, string phase = "", MusicSyncConfirmationRecord? confirmation = null) =>
        new(false, code, phase, 0, null, confirmation, []);
}

/// <summary>One coordinator per library owner. Borrows owners/transport/runtime; no account writer or second library store.</summary>
public sealed class MusicLibrarySyncService : IAsyncDisposable
{
    public const string ContractVersion = "1.1.0";
    public static readonly TimeSpan Interval = TimeSpan.FromMinutes(5);
    private readonly MusicCollectionService library;
    private readonly MusicSongService songs;
    private readonly MusicExclusionService exclusions;
    private readonly MusicAccountOwner sessions;
    private readonly MusicPlatformClient client;
    private readonly object gate = new();
    private readonly SemaphoreSlim controls = new(1, 1);
    private readonly HashSet<Task> localEditTasks = [];
    private CancellationTokenSource? schedulerCancellation, roundCancellation;
    private Task? scheduler, abortion;
    private Task<MusicLibrarySyncResult>? round;
    private bool closed, stopping, started, controlling, roundActive, localEditScheduled;
    private MusicSyncTriggerScope? localEditPending;
    private readonly HashSet<Task> transitionTasks = [];
    public event Action? StateChanged;

    internal MusicLibrarySyncService(MusicCollectionService library, MusicSongService songs, MusicExclusionService exclusions, MusicAccountOwner sessions,
        MusicPlatformClient client)
    {
        this.library = library; this.songs = songs; this.exclusions = exclusions; this.sessions = sessions; this.client = client;
        library.LocalEditRecorded += RequestLocalEditSync;
    }

    private void Changed()
    {
        foreach (Action listener in StateChanged?.GetInvocationList() ?? [])
        {
            try { listener(); }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.MusicLibrary, "sync", "sync_state_listener_failed",
                    new { error = error.Message });
            }
        }
    }

    public Task StartAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        lock (gate)
        {
            MusicRules.Require(!closed && !stopping, "CLOSED");
            if (started) return Task.CompletedTask;
            started = true; schedulerCancellation = new(); var token = schedulerCancellation.Token;
            scheduler = RunSchedulerAsync(new PeriodicTimer(Interval), token);
        }
        return Task.CompletedTask;
    }

    private void TrackLocalEditLocked(Func<Task> work)
    {
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        localEditTasks.Add(completion.Task);
        _ = Task.Run(async () =>
        {
            try { await work().ConfigureAwait(false); }
            catch (OperationCanceledException) { }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.MusicLibrary, "sync", "local_edit_failed",
                    new { code = MusicLibrarySyncEngine.Error(error) });
            }
            finally
            {
                lock (gate) localEditTasks.Remove(completion.Task);
                completion.TrySetResult();
            }
        });
    }

    private void RequestLocalEditSync(MusicSyncTriggerScope trigger)
    {
        lock (gate)
        {
            if (closed || stopping || !started) return;
            localEditPending = MusicSyncTriggerScope.Combine(localEditPending, trigger);
            MaybeSchedulePendingLocalEditLocked();
        }
    }

    private void MaybeSchedulePendingLocalEditLocked()
    {
        if (localEditPending is null || closed || stopping || !started || schedulerCancellation is null) return;
        if (controlling || roundActive || localEditScheduled || transitionTasks.Count != 0) return;
        localEditScheduled = true;
        var token = schedulerCancellation.Token;
        TrackLocalEditLocked(async () =>
        {
            MusicSyncTriggerScope? scope;
            lock (gate) { scope = localEditPending; localEditPending = null; }
            try
            {
                if (scope is null) return;
                var (_, result) = await RunScheduledOnceCore(token, scope).ConfigureAwait(false);
                if (result is { Ok: false, Code: "SYNC_BUSY" or "SYNC_SUPERSEDED" })
                    lock (gate) localEditPending = MusicSyncTriggerScope.Combine(localEditPending, scope);
            }
            finally
            {
                lock (gate) { localEditScheduled = false; MaybeSchedulePendingLocalEditLocked(); }
            }
        });
    }

    private async Task RunSchedulerAsync(PeriodicTimer timer, CancellationToken token)
    {
        using (timer)
        {
            try
            {
                while (await timer.WaitForNextTickAsync(token).ConfigureAwait(false))
                    if (!(await RunScheduledOnceCore(token).ConfigureAwait(false)).Continue) break;
            }
            catch (OperationCanceledException) { }
        }
    }

    private async Task<(bool Continue, MusicLibrarySyncResult? Result)> RunScheduledOnceCore(CancellationToken cancellationToken, MusicSyncTriggerScope? trigger = null)
    {
        try
        {
            var snapshot = await library.ReadLibrarySyncAsync(cancellationToken).ConfigureAwait(false);
            if (!MusicLibrarySyncEngine.CanRunScheduled(snapshot)) return (true, null);
            var result = await RunOnce(cancellationToken, trigger).ConfigureAwait(false);
            return (true, result);
        }
        catch (OperationCanceledException) { throw; }
        catch (Exception error)
        {
            // A deterministic local-state failure retires this scheduler.
            // Explicit reads retain the real error; background work must not retry-loop.
            DebugLog.Warn(DebugCategories.MusicLibrary, "sync", "sync_scheduler_retired",
                new { code = MusicLibrarySyncEngine.Error(error), error = error.Message });
            Changed();
            return (false, null);
        }
    }

    public void Invalidate(string? platform = null)
    {
        if (platform is not null && !MusicCollectionService.SyncPlatforms.Contains(platform)) return;
        CancellationTokenSource? cts;
        lock (gate) { cts = roundCancellation; }
        try { cts?.Cancel(); } catch (ObjectDisposedException) { } catch (AggregateException) { }
    }

    internal void EnqueueAccountTransition(MusicAccountSessionTransition transition)
    {
        lock (gate)
        {
            if (closed || stopping) return;
            // Reserve the serial slot in commit order before yielding the account writer.
            var task = ApplyTransitionAsync(transition, controls.WaitAsync());
            transitionTasks.Add(task);
            _ = task.ContinueWith(done =>
            {
                if (done.Exception is { } error)
                    DebugLog.Warn(DebugCategories.MusicLibrary, "sync", "account_transition_failed",
                        new { transition.Platform, code = MusicLibrarySyncEngine.Error(error.GetBaseException()) });
                lock (gate) { transitionTasks.Remove(done); MaybeSchedulePendingLocalEditLocked(); }
            }, TaskScheduler.Default);
        }
        Invalidate(transition.Platform);
    }

    private async Task ApplyTransitionAsync(MusicAccountSessionTransition transition, Task admission)
    {
        await Task.Yield();
        await admission.ConfigureAwait(false);
        try
        {
            lock (gate) controlling = true;
            Invalidate();
            await DrainRound(CancellationToken.None).ConfigureAwait(false);
            await library.ApplySyncTransitionAsync((data, state) =>
            {
                string platform = transition.Platform;
                string? user = transition.CurrentUserId;
                var bound = data.Accounts.GetValueOrDefault(platform);
                if (user is not null && !string.IsNullOrEmpty(bound) && bound != user)
                    return Reset(platform, data, state);

                var row = state.Platforms[platform];
                var pending = state.Pending;
                if (user is null || row.AccountScope != transition.CurrentScope)
                {
                    row = MusicLibrarySyncEngine.RevokeOverwrite(platform, row, pending) with { ApprovedConfirmationToken = null };
                    if (user is not null && row.AccountId == user) row = row with { AccountScope = transition.CurrentScope! };
                    state = UpdatePlatform(state, platform, row);
                }
                if (user is not null && pending?.Platform == platform && pending.AccountId == user)
                    state = state with { Pending = pending with { AccountScope = transition.CurrentScope! } };
                return (data, state);
            }).ConfigureAwait(false);
            Changed();
        }
        finally
        {
            lock (gate) { controlling = false; MaybeSchedulePendingLocalEditLocked(); }
            controls.Release();
        }
    }

    private Task<MusicLibrarySyncResult> RunOnce(CancellationToken cancellationToken, MusicSyncTriggerScope? trigger = null, bool hasControl = false, string? download = null)
    {
        lock (gate)
        {
            if (closed || stopping) return Task.FromResult(MusicLibrarySyncResult.Failed("CLOSED"));
            if (!hasControl && (controlling || transitionTasks.Any(task => !task.IsCompleted)) || roundActive)
                return Task.FromResult(MusicLibrarySyncResult.Failed("SYNC_BUSY"));
            var source = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            roundCancellation = source; roundActive = true;
            round = Task.Run(async () =>
            {
                try
                {
                    void Check() { lock (gate) MusicRules.Require(!closed && !stopping && ReferenceEquals(roundCancellation, source), "STALE_SESSION"); }
                    return await new MusicLibrarySyncEngine(library, songs, exclusions, sessions, client, Check, source.Token)
                        .RunAsync(trigger, download).ConfigureAwait(false);
                }
                catch (Exception e) { return MusicLibrarySyncResult.Failed(MusicLibrarySyncEngine.Error(e)); }
                finally
                {
                    lock (gate) if (ReferenceEquals(roundCancellation, source)) roundCancellation = null;
                    source.Dispose();
                    Changed();
                    lock (gate)
                    {
                        roundActive = false;
                        MaybeSchedulePendingLocalEditLocked();
                    }
                }
            }, CancellationToken.None);
            return round;
        }
    }

    public async Task<MusicLibrarySyncResult> DownloadPlatformPlaylistsAsync(string platform, CancellationToken ct = default)
    {
        MusicRules.Require(MusicCollectionService.SyncPlatforms.Contains(platform), "INVALID_REQUEST");
        lock (gate) MusicRules.Require(!closed && !stopping, "CLOSED");
        MusicRules.Require(await controls.WaitAsync(0, ct).ConfigureAwait(false), "SYNC_BUSY");
        try
        {
            lock (gate) controlling = true;
            Invalidate(); await DrainRound(ct).ConfigureAwait(false);
            return await RunOnce(ct, hasControl: true, download: platform).ConfigureAwait(false);
        }
        finally { lock (gate) { controlling = false; MaybeSchedulePendingLocalEditLocked(); } controls.Release(); }
    }

    public async Task<MusicLibrarySyncResult> GetStateAsync(CancellationToken cancellationToken = default)
    {
        try
        {
            lock (gate) MusicRules.Require(!closed && !stopping, "CLOSED");
            return MusicLibrarySyncResult.FromSnapshot(await library.ReadLibrarySyncAsync(cancellationToken).ConfigureAwait(false));
        }
        catch (Exception e) { return MusicLibrarySyncResult.Failed(MusicLibrarySyncEngine.Error(e)); }
    }

    public Task<MusicLibrarySyncResult> RunAsync(CancellationToken cancellationToken = default)
    {
        lock (gate) if (closed || stopping) return Task.FromResult(MusicLibrarySyncResult.Failed("CLOSED"));
        return RunOnce(cancellationToken);
    }

    internal static bool HasContent(MusicLibraryAreaRecord data, string platform, string kind) =>
        kind == "favorites" ? data.Collections.Any(c => c.Kind == "favorites" && c.Order.Length > 0)
            : data.Collections.Any(c => c.Kind == "playlist" && !c.Deleted) ||
              data.NetworkPlaylists.Any(p => p.Platform == platform && p.Present);

    public async Task<bool> RequiresEnableSyncChoiceAsync(string platform, string kind, CancellationToken ct = default)
    {
        MusicRules.Require(MusicCollectionService.SyncPlatforms.Contains(platform) && kind is "favorites" or "playlists");
        return HasContent((await library.ReadLibrarySyncAsync(ct)).Library, platform, kind);
    }

    public Task<MusicSyncConfirmationPreview> PrepareOverwritePreviewAsync(string platform, string kind, CancellationToken ct = default) =>
        PreviewAsync(platform, kind, ct);

    public Task<MusicSyncConfirmationPreview> LoadConfirmationPreviewAsync(CancellationToken ct = default) =>
        PreviewAsync(null, null, ct);

    private async Task<MusicSyncConfirmationPreview> PreviewAsync(string? platform, string? kind, CancellationToken ct)
    {
        MusicRules.Require(await controls.WaitAsync(0, ct).ConfigureAwait(false), "SYNC_BUSY");
        using var source = CancellationTokenSource.CreateLinkedTokenSource(ct);
        try
        {
            lock (gate)
            {
                MusicRules.Require(!closed && !stopping, "CLOSED");
                MusicRules.Require(!roundActive, "SYNC_BUSY");
                controlling = true;
                roundCancellation = source;
            }
            var engine = new MusicLibrarySyncEngine(library, songs, exclusions, sessions, client,
                source.Token.ThrowIfCancellationRequested, source.Token);
            return await engine.PreviewAsync(platform, kind).ConfigureAwait(false);
        }
        catch (MusicLibraryException error) when (error.Code == "CONFIRMATION_EXPIRED")
        {
            Changed();
            throw;
        }
        finally
        {
            lock (gate)
            {
                if (ReferenceEquals(roundCancellation, source)) roundCancellation = null;
                controlling = false;
                MaybeSchedulePendingLocalEditLocked();
            }
            controls.Release();
        }
    }

    private async Task<MusicPlatformSession> ValidatedSession(string platform, MusicLibraryAreaRecord data, CancellationToken token)
    {
        var lease = await sessions.AcquireSettledAsync(platform, token).ConfigureAwait(false);
        MusicRules.Require(lease is not null && lease.Platform == platform && sessions.IsCurrent(lease), "AUTH_REQUIRED");
        MusicRules.Require(lease.IsValidated, "VERIFICATION_REQUIRED");
        MusicRules.Require(!data.Accounts.TryGetValue(platform, out var bound) || bound == lease.UserId, "ACCOUNT_REBIND_REQUIRED");
        return lease;
    }

    private static MusicLibrarySyncStateRecord UpdatePlatform(MusicLibrarySyncStateRecord state, string platform, MusicSyncPlatformRecord row) =>
        state with
        {
            Platforms = new Dictionary<string, MusicSyncPlatformRecord>(state.Platforms) { [platform] = row },
            Confirmation = state.Confirmation?.Platform == platform ? null : state.Confirmation
        };

    private static MusicLibraryAreaRecord Bind(MusicLibraryAreaRecord data, MusicPlatformSession lease) =>
        data with { Accounts = new Dictionary<string, string>(data.Accounts) { [lease.Platform] = lease.UserId } };

    public Task<MusicLibrarySyncResult> ApproveAndEnableOverwriteAsync(MusicSyncConfirmationPreview preview,
        long ifRevision, CancellationToken ct = default) =>
        MutateControlAsync(ifRevision, true, async (data, state, token) =>
        {
            string platform = preview.Platform;
            MusicRules.Require(preview.Mode == MusicSyncConfirmationMode.OverwriteRemote &&
                preview.Kind is "favorites" or "playlists" && preview.Revision == ifRevision, "CONFIRMATION_EXPIRED");
            MusicRules.Require(state.Pending is null, "PENDING_WRITE");
            MusicRules.Require(state.Confirmation is null, "CONFIRMATION_REQUIRED");
            MusicRules.Require(!state.Platforms.Values.Any(p => p.OverwriteFavoritesDigest != null || p.OverwritePlaylistsDigest != null), "SYNC_BUSY");
            var lease = await ValidatedSession(platform, data, token);
            var row = state.Platforms[platform];
            bool favorites = preview.Kind == "favorites";
            MusicRules.Require(lease.UserId == preview.AccountId && lease.Scope == preview.AccountScope &&
                !(favorites ? row.Favorites : row.Playlists), "CONFIRMATION_EXPIRED");
            var enabled = new MusicSyncPlatformRecord(favorites || row.Favorites, !favorites || row.Playlists, lease.UserId, lease.Scope,
                favorites ? preview.PlanDigest : null, favorites ? null : preview.PlanDigest);
            return (Bind(data, lease), UpdatePlatform(state, platform, enabled));
        }, ct, run: true);

    public Task<MusicLibrarySyncResult> SetPlatformAsync(string platform, bool favorites, bool playlists,
        long ifRevision, bool confirm, CancellationToken ct = default) =>
        MutateControlAsync(ifRevision, confirm, async (data, state, token) =>
        {
            MusicRules.Require(MusicCollectionService.SyncPlatforms.Contains(platform));
            var row = state.Platforms[platform];
            if (favorites && !row.Favorites || playlists && !row.Playlists)
            {
                var lease = await ValidatedSession(platform, data, token);
                data = Bind(data, lease);
                row = new(favorites, playlists, lease.UserId, lease.Scope);
            }
            else row = new(favorites, playlists, row.AccountId, row.AccountScope);
            return (data, UpdatePlatform(state, platform, row));
        }, ct);

    public Task<MusicLibrarySyncResult> ConfirmAsync(string confirmationToken, long ifRevision, bool confirm, CancellationToken ct = default) =>
        MutateControlAsync(ifRevision, confirm, async (data, state, token) =>
        {
            var conf = state.Confirmation;
            MusicRules.Require(conf is not null && conf.Token == confirmationToken, "CONFIRMATION_EXPIRED");
            var lease = await ValidatedSession(conf.Platform, data, token);
            var row = state.Platforms[conf.Platform];
            MusicRules.Require(lease.UserId == conf.AccountId && lease.Scope == conf.AccountScope &&
                row.AccountId == conf.AccountId && row.AccountScope == conf.AccountScope, "CONFIRMATION_EXPIRED");
            return (data, UpdatePlatform(state, conf.Platform, row with { ApprovedConfirmationToken = conf.Token }));
        }, ct);

    public Task<MusicLibrarySyncResult> ResetAccountAsync(string platform, long ifRevision, bool confirm, CancellationToken ct = default) =>
        MutateControlAsync(ifRevision, confirm, (data, state, _) => Task.FromResult(Reset(platform, data, state)), ct);

    private static (MusicLibraryAreaRecord Data, MusicLibrarySyncStateRecord State) Reset(
        string platform, MusicLibraryAreaRecord data, MusicLibrarySyncStateRecord state)
    {
        MusicRules.Require(MusicCollectionService.SyncPlatforms.Contains(platform));
        var nextAccounts = new Dictionary<string, string>(data.Accounts, StringComparer.Ordinal);
        nextAccounts.Remove(platform);
        var nextNetwork = data.NetworkPlaylists.Where(r => r.Platform != platform || r.Present).Select(r => r.Platform == platform
            ? r with
            {
                SubAccountId = null, SubPresent = null, SubListId = null, SubCreatorId = null, SubCreatorListId = null,
                IntentAccountId = null, IntentPresent = null, Revision = checked(r.Revision + 1)
            }
            : r).ToArray();
        var nextCollections = data.Collections.Select(c =>
        {
            var removed = c.Bindings.Where(b => b.Platform == platform).ToArray();
            if (removed.Length == 0) return c;
            var keys = removed.Select(b => MusicCollectionService.BindingKey(platform, b.AccountId, b.RemoteId)).ToHashSet();
            var kept = c.Bindings.Where(b => b.Platform != platform).ToArray();
            var intents = c.Intents.Where(e => e.Value.Present || kept.Any(b => b.Writable)).ToDictionary(e => e.Key,
                e => e.Value with { Acknowledged = (e.Value.Acknowledged ?? []).Where(k => !keys.Contains(k)).ToArray() });
            return c with { Bindings = kept, Intents = intents };
        }).ToArray();
        var nextData = data with
        {
            Accounts = nextAccounts, NetworkPlaylists = nextNetwork, Collections = nextCollections,
            SuppressedRemoteCollections = data.SuppressedRemoteCollections.Where(s => s.Platform != platform).ToArray()
        };
        var nextState = UpdatePlatform(state, platform, new(false, false, ""));
        if (state.Pending?.Platform == platform) nextState = nextState with { Pending = null };
        return (nextData, nextState);
    }

    private async Task<MusicLibrarySyncResult> MutateControlAsync(
        long? ifRevision,
        bool confirm,
        Func<MusicLibraryAreaRecord, MusicLibrarySyncStateRecord, CancellationToken, Task<(MusicLibraryAreaRecord Data, MusicLibrarySyncStateRecord State)>> transform,
        CancellationToken cancellationToken, bool run = false)
    {
        bool entered = false;
        try
        {
            lock (gate) MusicRules.Require(!closed && !stopping, "CLOSED");
            MusicRules.Require(await controls.WaitAsync(ifRevision is null ? Timeout.Infinite : 0, cancellationToken).ConfigureAwait(false), "SYNC_BUSY");
            entered = true;
            lock (gate) { MusicRules.Require(!closed && !stopping, "CLOSED"); controlling = true; }
            MusicRules.Require(confirm, "CONFIRMATION_REQUIRED");
            MusicRules.Require(ifRevision is null or >= 0 and <= MusicRules.MaxInteger, "INVALID_REQUEST");
            Invalidate();
            await DrainRound(cancellationToken).ConfigureAwait(false);
            var before = await library.ReadLibrarySyncAsync(cancellationToken).ConfigureAwait(false);
            var state = before.State;
            var data = before.Library;
            MusicRules.Require(ifRevision is null || state.Revision == ifRevision, "REVISION_CONFLICT");

            (data, state) = await transform(data, state, cancellationToken).ConfigureAwait(false);

            state = state with
            {
                StatusPhase = "idle",
                StatusCode = "",
                StatusAtMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                Issues = []
            };
            var saved = await library.CommitLibrarySyncAsync(before, data, state, cancellationToken).ConfigureAwait(false);
            Changed();
            // Authorization is durable; page cancellation does not undo it or create a second scheduler.
            if (!run) return MusicLibrarySyncResult.FromSnapshot(saved);
            var result = await RunOnce(CancellationToken.None, hasControl: true).ConfigureAwait(false);
            if (result is { Ok: false, Code: "CLOSED", Platforms: null })
            {
                // Shutdown won between durable approval and admission of its round.
                await library.SaveSyncLedgerAsync(saved.State.Revision, ledger => ledger with
                {
                    Platforms = ledger.Platforms.ToDictionary(p => p.Key,
                        p => MusicLibrarySyncEngine.RevokeOverwrite(p.Key, p.Value, ledger.Pending)),
                    StatusPhase = "blocked", StatusCode = "CLOSED"
                });
            }
            return result;
        }
        catch (Exception e) { return MusicLibrarySyncResult.Failed(MusicLibrarySyncEngine.Error(e)); }
        finally
        {
            if (entered)
            {
                lock (gate) { controlling = false; MaybeSchedulePendingLocalEditLocked(); }
                controls.Release();
            }
        }
    }

    private async Task DrainRound(CancellationToken token)
    { Task? task; lock (gate) task = round; if (task is not null) await task.WaitAsync(token).ConfigureAwait(false); }

    private async Task DrainLocalEdits(CancellationToken token)
    {
        while (true)
        {
            Task[] pending;
            lock (gate) pending = localEditTasks.ToArray();
            if (pending.Length == 0) return;
            await Task.WhenAll(pending).WaitAsync(token).ConfigureAwait(false);
        }
    }

    public async Task PrepareShutdownAsync(CancellationToken cancellationToken = default)
    {
        Task? timer; CancellationTokenSource? cts;
        lock (gate)
        {
            if (closed) return;
            stopping = true; localEditPending = null;
            cts = schedulerCancellation; timer = scheduler;
        }
        Invalidate();
        try { cts?.Cancel(); } catch (ObjectDisposedException) { } catch (AggregateException) { }
        await DrainLocalEdits(cancellationToken).ConfigureAwait(false);
        Task[] transitions;
        lock (gate) transitions = transitionTasks.ToArray();
        await Task.WhenAll(transitions).ConfigureAwait(false);
        if (timer is not null) await timer.WaitAsync(cancellationToken).ConfigureAwait(false);
        await DrainRound(cancellationToken).ConfigureAwait(false);
        await controls.WaitAsync(cancellationToken).ConfigureAwait(false); controls.Release();
    }

    public Task AbortAsync(CancellationToken cancellationToken = default)
    {
        Task task;
        lock (gate) task = abortion ??= AbortCoreAsync();
        return cancellationToken.CanBeCanceled ? task.WaitAsync(cancellationToken) : task;
    }

    private async Task AbortCoreAsync()
    {
        await PrepareShutdownAsync(CancellationToken.None).ConfigureAwait(false);
        lock (gate)
        {
            closed = true; schedulerCancellation?.Dispose(); schedulerCancellation = null; StateChanged = null;
            library.LocalEditRecorded -= RequestLocalEditSync;
        }
        controls.Dispose();
    }

    public async ValueTask DisposeAsync() => await AbortAsync().ConfigureAwait(false);
    public async Task<JsonObject> ExportTransferJsonAsync(CancellationToken ct = default)
    {
        var state = await GetStateAsync(ct); var result = new JsonObject();
        foreach (string platform in MusicCollectionService.SyncPlatforms)
        {
            var value = state.Platforms?.GetValueOrDefault(platform);
            result[platform] = new JsonObject { ["favorites"] = value?.Favorites ?? false, ["playlists"] = value?.Playlists ?? false };
        }
        return result;
    }
    public async Task<SettingsTransferGroupResult> ImportTransferJsonAsync(JsonElement block, CancellationToken ct = default)
    {
        var group = new SettingsTransferGroupResult("music", "sync");
        if (block.ValueKind is not (JsonValueKind.Object or JsonValueKind.Null)) return group.AddUnadopted("invalid_sync");
        int applied = 0, unchanged = 0, skipped = 0;
        var currentState = await GetStateAsync(ct).ConfigureAwait(false);
        if (!currentState.Ok) throw new MusicOperationException(string.IsNullOrEmpty(currentState.Code) ? "STORAGE" : currentState.Code);
        var currentPlatforms = currentState.Platforms;
        var relevant = new HashSet<string>(StringComparer.Ordinal);
        if (block.ValueKind == JsonValueKind.Null)
        {
            foreach (string platform in MusicCollectionService.SyncPlatforms)
                if (currentPlatforms?.GetValueOrDefault(platform) is { } current && (current.Favorites || current.Playlists)) relevant.Add(platform);
        }
        else foreach (string platform in MusicCollectionService.SyncPlatforms)
        {
            if (!block.TryGetProperty(platform, out var value)) continue;
            if (value.ValueKind == JsonValueKind.Null) { if (currentPlatforms?.GetValueOrDefault(platform) is { } current && (current.Favorites || current.Playlists)) relevant.Add(platform); continue; }
            if (value.ValueKind != JsonValueKind.Object) { skipped++; continue; }
            var existing = currentPlatforms?.GetValueOrDefault(platform);
            if (value.TryGetProperty("favorites", out var favoriteValue))
                if (favoriteValue.ValueKind is JsonValueKind.True or JsonValueKind.False) { if (favoriteValue.GetBoolean() != existing?.Favorites) relevant.Add(platform); } else skipped++;
            if (value.TryGetProperty("playlists", out var playlistValue))
                if (playlistValue.ValueKind is JsonValueKind.True or JsonValueKind.False) { if (playlistValue.GetBoolean() != existing?.Playlists) relevant.Add(platform); } else skipped++;
        }
        if (relevant.Count == 0) { group.Unchanged = skipped == 0 ? 1 : 0; group.Unadopted = skipped; return group; }
        var result = await MutateControlAsync(null, true, async (data, state, token) =>
        {
            foreach (string platform in MusicCollectionService.SyncPlatforms)
            {
                if (!relevant.Contains(platform)) continue;
                var value = block;
                if (block.ValueKind != JsonValueKind.Null && !block.TryGetProperty(platform, out value)) continue;
                if (value.ValueKind is not (JsonValueKind.Object or JsonValueKind.Null)) continue;
                var previous = state.Platforms[platform];
                bool favorites = previous.Favorites, playlists = previous.Playlists;
                if (value.ValueKind == JsonValueKind.Null) { favorites = playlists = false; }
                else
                {
                    if (value.TryGetProperty("favorites", out var favoriteValue)) { if (favoriteValue.ValueKind is JsonValueKind.True or JsonValueKind.False) favorites = favoriteValue.GetBoolean(); else { } }
                    if (value.TryGetProperty("playlists", out var playlistValue)) { if (playlistValue.ValueKind is JsonValueKind.True or JsonValueKind.False) playlists = playlistValue.GetBoolean(); else { } }
                }
                bool needFavorites = favorites && !previous.Favorites, needPlaylists = playlists && !previous.Playlists;
                MusicPlatformSession? lease = null;
                if (needFavorites || needPlaylists)
                {
                    lease = await sessions.AcquireSettledAsync(platform, token).ConfigureAwait(false);
                    bool authorized = lease is { IsValidated: true } && sessions.IsCurrent(lease) &&
                        (!data.Accounts.TryGetValue(platform, out var bound) || bound == lease.UserId);
                    if (!authorized) { if (needFavorites) { favorites = false; skipped++; } if (needPlaylists) { playlists = false; skipped++; } }
                    else
                    {
                        if (needFavorites && HasContent(data, platform, "favorites") && !previous.Favorites) { favorites = false; skipped++; }
                        if (needPlaylists && HasContent(data, platform, "playlists") && !previous.Playlists) { playlists = false; skipped++; }
                        if (favorites || playlists) data = Bind(data, lease!);
                    }
                }
                if (favorites || playlists)
                {
                    state = UpdatePlatform(state, platform, new(favorites, playlists, lease?.UserId ?? previous.AccountId, lease?.Scope ?? previous.AccountScope));
                }
                else
                {
                    state = UpdatePlatform(state, platform, new(false, false, ""));
                    data = data with { Accounts = data.Accounts.Where(pair => pair.Key != platform).ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal) };
                }
                if (favorites != previous.Favorites || playlists != previous.Playlists) applied++; else unchanged++;
            }
            return (data, state);
        }, ct).ConfigureAwait(false);
        if (!result.Ok) throw new MusicOperationException(result.Code);
        group.Applied = applied; group.Unchanged = unchanged; group.Unadopted = skipped;
        return group;
    }
}
