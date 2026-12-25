using System.Text.Json;
using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities.Sync;

public enum MusicSyncEnableMode { Merge, OverwriteRemote }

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
    private readonly IMusicPlatformSessionSource sessions;
    private readonly MusicPlatformClient client;
    private readonly object gate = new();
    private readonly SemaphoreSlim controls = new(1, 1);
    private readonly HashSet<Task> localEditTasks = [];
    private CancellationTokenSource? schedulerCancellation, roundCancellation;
    private Task? scheduler, abortion;
    private Task<MusicLibrarySyncResult>? round;
    private bool closed, stopping, started, controlling, roundActive, localEditPending;
    public event Action? StateChanged;

    internal MusicLibrarySyncService(MusicCollectionService library, MusicSongService songs, MusicExclusionService exclusions, IMusicPlatformSessionSource sessions,
        MusicPlatformClient client)
    {
        this.library = library; this.songs = songs; this.exclusions = exclusions; this.sessions = sessions; this.client = client;
        library.LocalCollectionsChanged += RequestLocalEditSync;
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
            catch { /* Background follow-up failures are logged inside RunScheduledOnceCore. */ }
            finally
            {
                lock (gate) localEditTasks.Remove(completion.Task);
                completion.TrySetResult();
            }
        });
    }

    private void RequestLocalEditSync()
    {
        lock (gate)
        {
            if (closed || stopping || !started) return;
            localEditPending = true;
            MaybeSchedulePendingLocalEditLocked();
        }
    }

    private void MaybeSchedulePendingLocalEditLocked()
    {
        if (!localEditPending || closed || stopping || !started || schedulerCancellation is null) return;
        if (controlling || roundActive) return;
        localEditPending = false;
        var token = schedulerCancellation.Token;
        TrackLocalEditLocked(async () =>
        {
            try
            {
                var (_, result) = await RunScheduledOnceCore(token).ConfigureAwait(false);
                if (result is { Ok: false, Code: "SYNC_BUSY" })
                {
                    lock (gate)
                    {
                        if (!closed && !stopping)
                        {
                            localEditPending = true;
                            MaybeSchedulePendingLocalEditLocked();
                        }
                    }
                }
            }
            catch (OperationCanceledException) { }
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

    private async Task<(bool Continue, MusicLibrarySyncResult? Result)> RunScheduledOnceCore(CancellationToken cancellationToken)
    {
        try
        {
            var snapshot = await library.ReadLibrarySyncAsync(cancellationToken).ConfigureAwait(false);
            if (!MusicLibrarySyncEngine.CanRunScheduled(snapshot)) return (true, null);
            var result = await RunOnce(cancellationToken).ConfigureAwait(false);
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

    public async Task<MusicNetworkPlaylistSyncStatus> RunNetworkPlaylistsAsync(string platform, CancellationToken cancellationToken)
    {
        try
        {
            lock (gate) MusicRules.Require(!closed && !stopping, "CLOSED");
            MusicRules.Require(await controls.WaitAsync(0, cancellationToken).ConfigureAwait(false), "SYNC_BUSY");
            Task<MusicLibrarySyncResult> work;
            MusicLibrarySyncResult result;
            try
            {
                lock (gate) { MusicRules.Require(!closed && !stopping, "CLOSED"); controlling = true; }
                Invalidate(); await DrainRound(cancellationToken).ConfigureAwait(false);
                work = RunOnce(cancellationToken, platform, hasControl: true);
                result = await work.ConfigureAwait(false);
            }
            finally
            {
                lock (gate) { controlling = false; MaybeSchedulePendingLocalEditLocked(); }
                controls.Release();
            }
            if (!result.Ok) return new MusicNetworkPlaylistSyncStatus(false, Code: result.Code);
            string? firstIssue = result.Issues.Count > 0 ? result.Issues[0].Code : null;
            return new MusicNetworkPlaylistSyncStatus(true, State: result.LocalOnly ? "local-only" : "synced",
                Phase: result.Phase, FirstIssueCode: firstIssue);
        }
        catch (Exception error) { return new MusicNetworkPlaylistSyncStatus(false, Code: MusicLibrarySyncEngine.Error(error)); }
    }

    private Task<MusicLibrarySyncResult> RunOnce(CancellationToken cancellationToken, string? networkPlatform = null, bool hasControl = false, bool downloadOnly = false)
    {
        lock (gate)
        {
            if (closed || stopping) return Task.FromResult(MusicLibrarySyncResult.Failed("CLOSED"));
            if (!hasControl && controlling || roundActive)
                return Task.FromResult(MusicLibrarySyncResult.Failed("SYNC_BUSY"));
            var source = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            roundCancellation = source; roundActive = true;
            round = Task.Run(async () =>
            {
                try
                {
                    void Check() { lock (gate) MusicRules.Require(!closed && !stopping && ReferenceEquals(roundCancellation, source), "STALE_SESSION"); }
                    return await new MusicLibrarySyncEngine(library, songs, exclusions, sessions, client, Check, source.Token)
                        .RunAsync(networkPlatform, downloadOnly).ConfigureAwait(false);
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
            return await RunOnce(ct, platform, hasControl: true, downloadOnly: true).ConfigureAwait(false);
        }
        finally { lock (gate) { controlling = false; MaybeSchedulePendingLocalEditLocked(); } controls.Release(); }
    }

    public async Task<bool> RequiresEnableSyncChoiceAsync(string kind, CancellationToken ct = default)
    {
        MusicRules.Require(kind is "favorites" or "playlists", "INVALID_REQUEST");
        var snapshot = await library.ReadLibrarySyncAsync(ct).ConfigureAwait(false);
        return kind == "favorites"
            ? snapshot.Library.Collections.Any(c => c.CollectionId == "favorites" && c.Order.Length > 0)
            : snapshot.Library.Collections.Any(c => c.Kind == "playlist" && !c.Deleted && c.Order.Length > 0)
              || snapshot.Library.NetworkPlaylists.Any(p => p.Present && p.SongCount.GetValueOrDefault() > 0);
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

    public Task<MusicLibrarySyncResult> SetPlatformAsync(string platform, bool favorites, bool playlists,
        long ifRevision, bool confirm, CancellationToken cancellationToken = default, MusicSyncEnableMode mode = MusicSyncEnableMode.Merge) =>
        MutateControlAsync(ifRevision, confirm, async (data, state, token) =>
        {
            MusicRules.Require(MusicCollectionService.SyncPlatforms.Contains(platform), "INVALID_REQUEST");
            var platforms = new Dictionary<string, MusicSyncPlatformRecord>(state.Platforms, StringComparer.Ordinal);
            var currentSettings = platforms.TryGetValue(platform, out var ps) ? ps : new MusicSyncPlatformRecord(false, false, "");
            string accountId = currentSettings.AccountId;
            if (favorites || playlists)
            {
                var lease = await sessions.AcquireAsync(platform, token).ConfigureAwait(false);
                MusicRules.Require(lease is not null && lease.Platform == platform && sessions.IsCurrent(lease), "AUTH_REQUIRED");
                string account = data.Accounts.TryGetValue(platform, out var acc) ? acc : "";
                MusicRules.Require(account.Length == 0 || account == lease.UserId, "ACCOUNT_REBIND_REQUIRED");
                MusicRules.Require(data.NetworkPlaylists.Where(r => r.Platform == platform).All(r =>
                {
                    string? relAcc = r.IntentAccountId ?? r.SubAccountId;
                    return relAcc is null || relAcc == lease.UserId;
                }), "ACCOUNT_REBIND_REQUIRED");
                accountId = lease.UserId;
            }
            bool overwriteFavorites = mode == MusicSyncEnableMode.OverwriteRemote && favorites && !currentSettings.Favorites;
            bool overwritePlaylists = mode == MusicSyncEnableMode.OverwriteRemote && playlists && !currentSettings.Playlists;
            platforms[platform] = new MusicSyncPlatformRecord(favorites, playlists, accountId,
                overwriteFavorites || currentSettings.OverwriteFavorites,
                overwritePlaylists || currentSettings.OverwritePlaylists);
            return (data, state with { Platforms = platforms, Approved = null, Confirmation = null });
        }, cancellationToken);

    public Task<MusicLibrarySyncResult> ConfirmAsync(string confirmationToken, long ifRevision, bool confirm,
        CancellationToken cancellationToken = default) =>
        MutateControlAsync(ifRevision, confirm, (data, state, _) =>
        {
            MusicRules.Require(MusicRules.IsValidId(confirmationToken, 64), "INVALID_REQUEST");
            MusicRules.Require(state.Confirmation is { } conf && conf.Token == confirmationToken, "CONFIRMATION_EXPIRED");
            return Task.FromResult((data, state with { Approved = state.Confirmation, Confirmation = null }));
        }, cancellationToken);

    public Task<MusicLibrarySyncResult> ResetAccountAsync(string platform, long ifRevision, bool confirm,
        CancellationToken cancellationToken = default) =>
        MutateControlAsync(ifRevision, confirm, (data, state, _) =>
        {
            MusicRules.Require(MusicCollectionService.SyncPlatforms.Contains(platform), "INVALID_REQUEST");
            // Reset never deletes local songs/playlists or touches a remote account. Re-enable is a separate consent.
            var platforms = new Dictionary<string, MusicSyncPlatformRecord>(state.Platforms, StringComparer.Ordinal)
            {
                [platform] = new MusicSyncPlatformRecord(false, false, "")
            };
            var nextAccounts = new Dictionary<string, string>(data.Accounts, StringComparer.Ordinal);
            nextAccounts.Remove(platform);
            var nextNetwork = data.NetworkPlaylists.Select(r => r.Platform == platform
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
                var keys = removed.Select(b => MusicCollectionService.BindingKey(platform, b.AccountId, b.RemoteId))
                    .ToHashSet(StringComparer.Ordinal);
                var keptBindings = c.Bindings.Where(b => b.Platform != platform).ToArray();
                var nextIntents = new Dictionary<string, MusicCollectionIntentRecord>(c.Intents.Count, StringComparer.Ordinal);
                foreach (var (songId, intent) in c.Intents)
                {
                    nextIntents[songId] = intent with
                    {
                        Acknowledged = (intent.Acknowledged ?? []).Where(k => !keys.Contains(k)).ToArray()
                    };
                }
                return c with { Bindings = keptBindings, Intents = nextIntents };
            }).ToArray();
            var nextPending = state.Pending is { } pen && pen.Platform == platform ? null : state.Pending;
            var nextData = data with { Accounts = nextAccounts, NetworkPlaylists = nextNetwork, Collections = nextCollections };
            var nextState = state with { Platforms = platforms, Pending = nextPending, Approved = null, Confirmation = null };
            return Task.FromResult((nextData, nextState));
        }, cancellationToken);

    private async Task<MusicLibrarySyncResult> MutateControlAsync(
        long ifRevision,
        bool confirm,
        Func<MusicLibraryAreaRecord, MusicLibrarySyncStateRecord, CancellationToken, Task<(MusicLibraryAreaRecord Data, MusicLibrarySyncStateRecord State)>> transform,
        CancellationToken cancellationToken)
    {
        bool entered = false;
        try
        {
            lock (gate) MusicRules.Require(!closed && !stopping, "CLOSED");
            MusicRules.Require(await controls.WaitAsync(0, cancellationToken).ConfigureAwait(false), "SYNC_BUSY");
            entered = true;
            lock (gate) { MusicRules.Require(!closed && !stopping, "CLOSED"); controlling = true; }
            MusicRules.Require(confirm, "CONFIRMATION_REQUIRED");
            MusicRules.Require(ifRevision is >= 0 and <= MusicRules.MaxInteger, "INVALID_REQUEST");
            Invalidate();
            await DrainRound(cancellationToken).ConfigureAwait(false);
            var before = await library.ReadLibrarySyncAsync(cancellationToken).ConfigureAwait(false);
            var state = before.State;
            var data = before.Library;
            MusicRules.Require(state.Revision == ifRevision, "REVISION_CONFLICT");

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
            return MusicLibrarySyncResult.FromSnapshot(saved);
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
            stopping = true; localEditPending = false;
            cts = schedulerCancellation; timer = scheduler;
        }
        Invalidate();
        try { cts?.Cancel(); } catch (ObjectDisposedException) { } catch (AggregateException) { }
        await DrainLocalEdits(cancellationToken).ConfigureAwait(false);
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
            library.LocalCollectionsChanged -= RequestLocalEditSync;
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
    public async Task ImportTransferJsonAsync(JsonElement block, CancellationToken ct = default)
    {
        foreach (string platform in MusicCollectionService.SyncPlatforms)
        {
            var state = await GetStateAsync(ct);
            if (!state.Ok) throw new MusicOperationException(string.IsNullOrEmpty(state.Code) ? "STORAGE" : state.Code);
            if (!TryGetObject(block, platform, out var value)) continue;
            bool favorites = TryGetBool(value, "favorites", out bool f) && f;
            bool playlists = TryGetBool(value, "playlists", out bool p) && p;
            var current = state.Platforms?.GetValueOrDefault(platform);
            if (current is not null && current.Favorites == favorites && current.Playlists == playlists) continue;
            var saved = await SetPlatformAsync(platform, favorites, playlists, state.Revision, confirm: true, ct);
            if (!saved.Ok) throw new MusicOperationException(string.IsNullOrEmpty(saved.Code) ? "STORAGE" : saved.Code);
        }
    }
}
