using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.ExceptionServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using MeowFilm.Capabilities;
using MeowFilm.Capabilities.Library;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;
using MeowFilm.Desktop;
using MeowFilm.Platform.Storage;

namespace MeowFilm.App;

/// <summary>
/// App-level multi-backend sync coordinator implementing IDesktopSyncService and IMusicSharedVipLeaseProvider.
/// Owns G6-fix2 single-flight outbox projection/push, remote apply dispatch (11-domain frozen contract),
/// shared VIP pool &amp; expiry, and cross-device music queue push/handoff.
/// </summary>
internal sealed class SyncCoordinator : IDesktopSyncService, IMusicSharedVipLeaseProvider, IAsyncDisposable
{
    private const long HandoffActiveWindowMs = 10L * 60 * 1000;
    private const int QueuePushDebounceMs = 300;
    private const int QueuePlayingRenewIntervalMs = 5 * 60 * 1000;
    private static readonly string[] AdminSharedConfigKeys =
    [
        "film_scraper",
        "film_cat_sources",
        "film_pan_accounts",
        "music_sources",
        "novel_sources",
    ];

    private readonly SyncRuntimeClient client;
    private readonly IStorageDatabase dataStorage;
    private readonly MusicCapability music;
    private readonly FilmCapability film;
    private readonly PanAccounts panAccounts;
    private readonly NovelCapability novel;
    private readonly SemaphoreSlim pushGate = new(1, 1);
    private readonly SemaphoreSlim pullGate = new(1, 1);
    private readonly SemaphoreSlim queueGate = new(1, 1);
    private readonly CancellationTokenSource lifetime = new();
    private readonly object vipGate = new();
    private readonly object timerGate = new();
    private readonly object handoffGate = new();

    private Dictionary<string, List<MusicSharedVipLease>> sharedVipByPlatform = new(StringComparer.Ordinal);
    private CancellationTokenSource vipSessionCts = new();
    private Timer? vipExpiryTimer;
    private Timer? queueDebounceTimer;
    private Timer? queueRenewTimer;
    private Timer? outboxDebounceTimer;
    private Timer? delayedOutboxWakeTimer;
    private long scheduledDelayedWakeAtMs;
    private string? consumedHandoffKey;
    private bool handoffProbeInFlight;
    private SyncProfileSnapshot? profile;
    private long clockSkewMs;
    private bool isBusy;
    private string statusText = "";
    private bool lastPublishedPlaying;
    private bool disposed;
    private Task? disposal;

    public SyncCoordinator(
        IRuntimeClient runtime,
        IStorageDatabase dataStorage,
        MusicCapability music,
        FilmCapability film,
        PanAccounts panAccounts,
        NovelCapability novel)
    {
        client = new SyncRuntimeClient(runtime);
        this.dataStorage = dataStorage;
        this.music = music;
        this.film = film;
        this.panAccounts = panAccounts;
        this.novel = novel;

        this.music.AttachSharedVipProvider(this);
        SyncOutboxHelper.SetOutboxCommittedCallback(OnLocalOutboxCommitted);

        this.music.Application.Accounts.ShareChanged += OnMusicAccountsChanged;
        this.music.Application.Accounts.SessionChanged += OnMusicAccountsChanged;
        this.music.Application.Queue.QueueChanged += OnMusicQueueChanged;
        this.music.Playback.CurrentChanged += OnMusicPlaybackChanged;
        this.music.Playback.PropertyChanged += OnMusicPlaybackPropertyChanged;
    }

    public SyncProfileSnapshot? Profile => profile;
    public bool IsBusy => isBusy;
    public bool IsServerStandardUser => profile?.IsServerStandardUser == true;
    public bool IsServerAdmin => profile?.IsServerAdmin == true;
    public string StatusText => statusText;

    public event PropertyChangedEventHandler? PropertyChanged;
    public event EventHandler<SyncProfileSnapshot>? ProfileChanged;
    public event Action<string?>? SharedPoolChanged;

    private void Changed([CallerMemberName] string? name = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));

    private static bool ConnectionIdentityChanged(SyncProfileSnapshot? a, SyncProfileSnapshot b)
    {
        if (a is null) return false;
        return !string.Equals(a.ProviderKind, b.ProviderKind, StringComparison.Ordinal) ||
               !string.Equals(a.Mode, b.Mode, StringComparison.Ordinal) ||
               !string.Equals(a.Endpoint, b.Endpoint, StringComparison.Ordinal) ||
               !string.Equals(a.BasePath, b.BasePath, StringComparison.Ordinal) ||
               !string.Equals(a.Username, b.Username, StringComparison.Ordinal) ||
               !string.Equals(a.ServerUsername, b.ServerUsername, StringComparison.Ordinal) ||
               !string.Equals(a.EffectiveUsername, b.EffectiveUsername, StringComparison.Ordinal);
    }

    private void PublishProfile(SyncProfileSnapshot next)
    {
        var previous = profile;
        profile = next;
        clockSkewMs = next.ClockSkewMs;
        film.SetServerStandardUser(next.IsServerStandardUser);
        bool identityReset = !next.Enabled || ConnectionIdentityChanged(previous, next);
        if (identityReset)
            ClearConsumedHandoff();
        if (identityReset || next.Mode != "server")
            ClearSharedVipPool();
        Changed(nameof(Profile));
        Changed(nameof(IsServerStandardUser));
        Changed(nameof(IsServerAdmin));
        ProfileChanged?.Invoke(this, next);
    }

    private void ClearConsumedHandoff()
    {
        lock (handoffGate)
            consumedHandoffKey = null;
    }

    private void SetBusy(bool value, string? status = null)
    {
        isBusy = value;
        if (status is not null) statusText = status;
        Changed(nameof(IsBusy));
        Changed(nameof(StatusText));
    }

    private async Task HandleIdentityChangedAsync()
    {
        ClearConsumedHandoff();
        ClearSharedVipPool();
        StopQueueTimers();
        await music.WaitSharedRevocationSettledAsync(CancellationToken.None).ConfigureAwait(false);
        try
        {
            var reloaded = await client.GetProfileAsync(CancellationToken.None).ConfigureAwait(false);
            PublishProfile(reloaded);
        }
        catch { }
    }

    private async Task RefreshProfileForMigrationStateAsync()
    {
        try
        {
            var reloaded = await client.GetProfileAsync(CancellationToken.None).ConfigureAwait(false);
            PublishProfile(reloaded);
        }
        catch { }
    }

    private async Task<T> RunWithIdentityGuardAsync<T>(Func<Task<T>> action)
    {
        try
        {
            return await action().ConfigureAwait(false);
        }
        catch (BridgeException ex) when (ex.Code == "ACCOUNT_IDENTITY_CHANGED")
        {
            await HandleIdentityChangedAsync().ConfigureAwait(false);
            throw;
        }
        catch (BridgeException ex) when (ex.Code is "MIGRATION_IN_PROGRESS" or "MIGRATION_PAUSED")
        {
            // UI-03: immediately reload profile & emit ProfileChanged so SyncSettingsView displays MigrationBanner.
            await RefreshProfileForMigrationStateAsync().ConfigureAwait(false);
            throw;
        }
    }

    // -------------------------------------------------------------------------
    // IDesktopSyncService (lifecycle RPCs serialized with TriggerSync on pullGate, #17)
    // -------------------------------------------------------------------------

    public async Task<SyncProfileSnapshot> LoadProfileAsync(CancellationToken token = default)
    {
        var loaded = await client.GetProfileAsync(token).ConfigureAwait(false);
        PublishProfile(loaded);
        if (loaded.Enabled && !loaded.PendingInitialConnection && !loaded.MigrationPaused)
            _ = ObserveBackgroundAsync(() => ScheduleNextDelayedOutboxWakeAsync(lifetime.Token));
        return loaded;
    }

    public async Task<SyncProfileSaveResult> SaveProfileAsync(SyncProfileSaveRequest request, CancellationToken token = default)
    {
        SetBusy(true);
        await pullGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            var previous = profile;
            var res = await RunWithIdentityGuardAsync(() => client.SaveProfileAsync(request, token)).ConfigureAwait(false);

            bool cleared = !res.Profile.Enabled || res.Profile.Mode != "server" || ConnectionIdentityChanged(previous, res.Profile);
            PublishProfile(res.Profile);
            if (cleared)
                await music.WaitSharedRevocationSettledAsync(CancellationToken.None).ConfigureAwait(false);

            // R3-09 + #16: empty personal remote returns needsInitialUpload -> upload local records & queue,
            // then immediately pull existing server shared configs + VIP pool (NEVER blindly overwrite shared configs!).
            if (res.NeedsInitialUpload && !res.NeedsInitialResolution && !res.NeedsServerSetup && !res.MigrationPaused)
            {
                await ResolveInitialCoreAsync("use_local", token).ConfigureAwait(false);
                await TriggerSyncLockedAsync(includeShared: true, includeCookies: true, token).ConfigureAwait(false);
                var refreshed = profile ?? res.Profile;
                res = res with { Enabled = refreshed.Enabled, Profile = refreshed, NeedsInitialUpload = false };
                if (refreshed.Mode == "server")
                    _ = ObserveBackgroundAsync(() => PublishOwnValidVipMusicCookiesAsync(lifetime.Token));
                _ = ObserveBackgroundAsync(() => ScheduleNextDelayedOutboxWakeAsync(lifetime.Token));
                return res;
            }

            if (res.Enabled && !res.NeedsInitialResolution && !res.NeedsServerSetup && !res.MigrationPaused)
                _ = ObserveBackgroundAsync(() => PostConnectBootstrapAsync(lifetime.Token));
            return res;
        }
        finally
        {
            pullGate.Release();
            SetBusy(false);
        }
    }

    public async Task<SyncServerSetupResult> SetupServerAsync(string mode, string? username = null, string? password = null, CancellationToken token = default)
    {
        SetBusy(true);
        await pullGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            var res = await RunWithIdentityGuardAsync(() => client.SetupServerAsync(mode, username, password, token)).ConfigureAwait(false);
            PublishProfile(res.Profile);

            // G1R3-O3-2: finalize initial upload first so profile.enabled == true before publishing admin shared configs!
            if (res.NeedsInitialUpload)
            {
                var uploaded = await ResolveInitialCoreAsync("use_local", token).ConfigureAwait(false);
                res = res with { Profile = uploaded.Profile, NeedsInitialUpload = false };
            }

            // #16: ONLY cold server setup publishes all 5 admin shared configs (propagating any CAS/publish error faithfully).
            if (res.Profile.Enabled && res.Profile.Mode == "server" && res.Profile.ServerRole == "admin")
            {
                await RunWithIdentityGuardAsync(async () =>
                {
                    await PublishAllAdminSharedConfigsAsync(res.Profile, token).ConfigureAwait(false);
                    return true;
                }).ConfigureAwait(false);
            }

            if (res.Profile.Enabled)
                _ = ObserveBackgroundAsync(() => PostConnectBootstrapAsync(lifetime.Token));
            return res;
        }
        finally
        {
            pullGate.Release();
            SetBusy(false);
        }
    }

    public async Task<SyncResolveInitialResult> ResolveInitialAsync(string strategy, CancellationToken token = default)
    {
        SetBusy(true);
        await pullGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            var res = await ResolveInitialCoreAsync(strategy, token).ConfigureAwait(false);
            if (strategy == "use_local" && res.Profile.Enabled && res.Profile.Mode == "server")
            {
                // #16: joining an existing server with use_local must pull existing shared configs & VIP pool.
                await TriggerSyncLockedAsync(includeShared: true, includeCookies: true, token).ConfigureAwait(false);
                res = res with { Profile = profile ?? res.Profile };
            }
            return res;
        }
        finally
        {
            pullGate.Release();
            SetBusy(false);
        }
    }

    private async Task<SyncResolveInitialResult> ResolveInitialCoreAsync(string strategy, CancellationToken token)
    {
        return await RunWithIdentityGuardAsync(async () =>
        {
            if (strategy == "use_local")
            {
                var localRecords = await CollectAllLocalRecordsAsync(token).ConfigureAwait(false);
                var localQueue = await BuildOwnQueuePutRequestAsync(music.Playback.IsPlaying, token).ConfigureAwait(false);
                var res = await client.ResolveInitialAsync("use_local", localRecords, localQueue, token).ConfigureAwait(false);
                PublishProfile(res.Profile);
                if (res.Profile.Mode == "server")
                    await PublishOwnValidVipMusicCookiesAsync(token).ConfigureAwait(false);
                return res;
            }
            else
            {
                var res = await client.ResolveInitialAsync("use_remote", token: token).ConfigureAwait(false);
                PublishProfile(res.Profile);
                // #3 + G1R2-O3-2: apply native records, shared configs, AND own queue BEFORE acking with finalizeInitial: true!
                await ApplyRemoteBundleAsync(
                    res.PendingNativeApply,
                    res.PendingSharedApply,
                    res.SharedCursors,
                    res.SharedMusicCookies,
                    forceOverwrite: true,
                    deferAck: true,
                    token).ConfigureAwait(false);
                if (res.RemoteOwnQueue is { } ownQueue)
                    await RestoreRemoteQueueAsync(ownQueue, autoPlay: false, allowEmptyClear: true, token).ConfigureAwait(false);

                long? ackSeq = res.PendingNativeApply?.NextSeq ?? res.PendingNativeApply?.SnapshotBaseSeq;
                await client.AckPullAsync(new SyncPullAckRequest(
                    ackSeq,
                    res.PendingNativeApply?.NextPeerCursors,
                    res.PendingNativeApply?.NextReplaceEpoch,
                    res.SharedCursors,
                    ResetPeerCursors: res.PendingNativeApply?.ResetPeerCursors == true,
                    FinalizeInitial: true), token).ConfigureAwait(false);

                var finalizedProfile = await client.GetProfileAsync(token).ConfigureAwait(false);
                PublishProfile(finalizedProfile);
                if (finalizedProfile.Mode == "server")
                    await PublishOwnValidVipMusicCookiesAsync(token).ConfigureAwait(false);
                return res with { Profile = finalizedProfile };
            }
        }).ConfigureAwait(false);
    }

    public async Task<SyncProfileSnapshot> CancelPendingConnectAsync(CancellationToken token = default)
    {
        await pullGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            ClearConsumedHandoff();
            ClearSharedVipPool();
            await music.WaitSharedRevocationSettledAsync(CancellationToken.None).ConfigureAwait(false);
            var next = await client.CancelPendingConnectAsync(token).ConfigureAwait(false);
            PublishProfile(next);
            return next;
        }
        finally { pullGate.Release(); }
    }

    public Task<bool> ChangePasswordAsync(string oldPassword, string newPassword, CancellationToken token = default) =>
        RunWithIdentityGuardAsync(() => client.ChangePasswordAsync(oldPassword, newPassword, token));

    public Task<IReadOnlyList<SyncServerUser>> ListUsersAsync(CancellationToken token = default) =>
        RunWithIdentityGuardAsync(() => client.ListUsersAsync(token));

    public Task<SyncServerUser> CreateUserAsync(string username, string password, string role = "user", CancellationToken token = default) =>
        RunWithIdentityGuardAsync(() => client.CreateUserAsync(username, password, role, token));

    public Task<SyncServerUser> UpdateUserAsync(string username, string? password = null, string? role = null, CancellationToken token = default) =>
        RunWithIdentityGuardAsync(() => client.UpdateUserAsync(username, password, role, token));

    public Task<bool> DeleteUserAsync(string username, CancellationToken token = default) =>
        RunWithIdentityGuardAsync(() => client.DeleteUserAsync(username, token));

    public Task<SyncPackageExportResult> ExportPackageAsync(string username, string? password, SyncPackagePresets presets, CancellationToken token = default) =>
        RunWithIdentityGuardAsync(() => client.ExportPackageAsync(username, password, presets, token));

    public async Task<SyncPackageImportResult> ImportPackageAsync(string text, bool applyDraft = true, CancellationToken token = default)
    {
        await pullGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            var result = await client.ImportPackageAsync(text, applyDraft, token).ConfigureAwait(false);
            if (applyDraft)
            {
                ClearConsumedHandoff();
                ClearSharedVipPool();
                await music.WaitSharedRevocationSettledAsync(CancellationToken.None).ConfigureAwait(false);
                var loaded = await client.GetProfileAsync(token).ConfigureAwait(false);
                PublishProfile(loaded);
            }
            return result;
        }
        finally { pullGate.Release(); }
    }

    public async Task<SyncSubdirMigrateResult> MigrateSubdirAsync(string newBasePath, CancellationToken token = default)
    {
        SetBusy(true);
        await pullGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            var res = await RunWithIdentityGuardAsync(() => client.MigrateSubdirAsync(newBasePath, token)).ConfigureAwait(false);
            PublishProfile(res.Profile);
            return res;
        }
        finally
        {
            pullGate.Release();
            SetBusy(false);
        }
    }

    public async Task<SyncTriggerResult> TriggerSyncAsync(bool includeShared = true, bool includeCookies = true, CancellationToken token = default)
    {
        await pullGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            return await TriggerSyncLockedAsync(includeShared, includeCookies, token).ConfigureAwait(false);
        }
        finally { pullGate.Release(); }
    }

    private async Task<SyncTriggerResult> TriggerSyncLockedAsync(bool includeShared, bool includeCookies, CancellationToken token)
    {
        var currentProfile = profile ?? await LoadProfileAsync(token).ConfigureAwait(false);
        if (!currentProfile.Enabled || currentProfile.PendingInitialConnection)
        {
            return new SyncTriggerResult(false, currentProfile.PendingInitialConnection, false, "", null, [], new(), null, [], DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), 0);
        }

        return await RunWithIdentityGuardAsync(async () =>
        {
            // 1. Flush ready native outbox keys (G6-fix2 single-flight).
            await FlushNativeOutboxAsync(token).ConfigureAwait(false);

            // 2. Pull remote personal + shared + VIP cookies.
            var res = await client.TriggerAsync(includeShared, includeCookies, token).ConfigureAwait(false);
            clockSkewMs = res.ClockSkewMs;

            if (res.MigrationPaused)
            {
                await LoadProfileAsync(token).ConfigureAwait(false);
                return res;
            }

            await ApplyRemoteBundleAsync(
                res.PendingNativeApply,
                res.PendingSharedApply,
                res.SharedCursors,
                res.SharedMusicCookies,
                forceOverwrite: false,
                deferAck: false,
                token).ConfigureAwait(false);

            // 3. Flush any remaining ready outbox candidates.
            if (res.PendingOutboxCandidates is { Length: > 0 })
                await FlushNativeOutboxAsync(token).ConfigureAwait(false);

            await LoadProfileAsync(token).ConfigureAwait(false);
            return res;
        }).ConfigureAwait(false);
    }

    public async Task<SyncProfileSnapshot> DisconnectAsync(CancellationToken token = default)
    {
        await pullGate.WaitAsync(token).ConfigureAwait(false);
        SetBusy(true);
        try { return await DisconnectLockedAsync(token).ConfigureAwait(false); }
        finally { pullGate.Release(); SetBusy(false); }
    }

    private async Task<SyncProfileSnapshot> DisconnectLockedAsync(CancellationToken token)
    {
        ClearConsumedHandoff();
        ClearSharedVipPool();
        StopQueueTimers();
        await music.WaitSharedRevocationSettledAsync(CancellationToken.None).ConfigureAwait(false);
        var next = await client.DisconnectAsync(token).ConfigureAwait(false);
        PublishProfile(next);
        return next;
    }

    public async Task PrepareForImportedProfileAsync(CancellationToken token = default)
    {
        await pullGate.WaitAsync(token).ConfigureAwait(false);
        SetBusy(true);
        try
        {
            SyncProfileSnapshot? loaded = null;
            bool offline = false;
            try { loaded = await client.GetProfileAsync(token).ConfigureAwait(false); }
            catch (BridgeException error) when (error.Code is "CLOSED" or "DISCONNECTED" or "RUNTIME_NOT_STARTED") { offline = true; }
            if (!offline && loaded is not null)
            {
                if (loaded.Enabled || loaded.PendingInitialConnection)
                    await DisconnectLockedAsync(token).ConfigureAwait(false);
                else
                    PublishProfile(loaded);
                return;
            }
            await dataStorage.WriteAsync(db =>
            {
                long enabled = db.Query("SELECT enabled FROM sync_profile WHERE singleton=1", row => row.GetInt64(0)).FirstOrDefault();
                if (enabled == 1)
                {
                    db.Execute("UPDATE sync_profile SET enabled=0, device_id=$device, cached_token='', server_role='none', last_server_seq=0, migration_paused=0, migration_status_text='', last_synced_at_ms=0, updated_at_ms=$now WHERE singleton=1",
                        ("$device", "win-" + Guid.NewGuid().ToString("D")), ("$now", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));
                    db.Execute("DELETE FROM sync_outbox_events"); db.Execute("DELETE FROM sync_peer_cursors");
                    db.Execute("DELETE FROM sync_domain_cursors"); db.Execute("DELETE FROM sync_tombstones");
                }
                return true;
            }, token).ConfigureAwait(false);
        }
        finally { pullGate.Release(); SetBusy(false); }
    }

    public Task ReloadProfileAfterImportAsync(CancellationToken token = default) =>
        disposed ? Task.CompletedTask : LoadProfileAsync(token);

    public Task NotifyAppForegroundAsync(bool foreground, CancellationToken token = default) =>
        client.NotifyAppForegroundAsync(foreground, token);

    public Task<SyncSharedMusicCookiesResult> GetSharedMusicCookiesAsync(CancellationToken token = default) =>
        RunWithIdentityGuardAsync(() => client.GetSharedMusicCookiesAsync(token));

    private async Task PostConnectBootstrapAsync(CancellationToken token)
    {
        if (profile is not { Enabled: true } p) return;
        // #16: NEVER blindly republish all admin shared configs on reconnect/bootstrap!
        await TriggerSyncAsync(includeShared: true, includeCookies: true, token).ConfigureAwait(false);
        if (p.Mode == "server")
            await PublishOwnValidVipMusicCookiesAsync(token).ConfigureAwait(false);
        await ScheduleNextDelayedOutboxWakeAsync(token).ConfigureAwait(false);
    }

    // -------------------------------------------------------------------------
    // Shared VIP Music Cookie Pool (IMusicSharedVipLeaseProvider, G2 + F8 + R3-09)
    // -------------------------------------------------------------------------

    public MusicSharedVipLease? TryGetLease(string platform)
    {
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        lock (vipGate)
        {
            if (!sharedVipByPlatform.TryGetValue(platform, out var list) || list.Count == 0)
                return null;
            foreach (var lease in list)
                if (lease.VipExpiresAtMs > nowMs) return lease;
            return null;
        }
    }

    public bool IsLeaseActive(string platform, string cookieHashPrefix)
    {
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        lock (vipGate)
        {
            if (!sharedVipByPlatform.TryGetValue(platform, out var list)) return false;
            return list.Any(l => l.CookieHashPrefix == cookieHashPrefix && l.VipExpiresAtMs > nowMs);
        }
    }

    private CancellationToken CurrentVipSessionToken()
    {
        lock (vipGate) return vipSessionCts.Token;
    }

    private void UpdateSharedVipPool(SyncSharedMusicCookiesResult? result)
    {
        if (result is null || result.NotModified) return;
        if (profile is not { Enabled: true, Mode: "server" })
        {
            ClearSharedVipPool();
            return;
        }
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var next = new Dictionary<string, List<MusicSharedVipLease>>(StringComparer.Ordinal);
        long earliestExpiry = long.MaxValue;

        if (result.Cookies is { Length: > 0 } cookies)
        {
            foreach (var item in cookies)
            {
                if (string.IsNullOrWhiteSpace(item.Platform) || string.IsNullOrWhiteSpace(item.Cookie)) continue;
                if (item.VipExpiresAtMs <= nowMs) continue;
                string hashPrefix = ComputeHashPrefix(item.Cookie);
                if (!next.TryGetValue(item.Platform, out var list)) next[item.Platform] = list = [];
                list.Add(new MusicSharedVipLease(item.Platform, item.AccountId ?? "", item.Cookie, hashPrefix, item.VipExpiresAtMs));
                if (item.VipExpiresAtMs < earliestExpiry) earliestExpiry = item.VipExpiresAtMs;
            }
        }

        var changedPlatforms = new HashSet<string>(StringComparer.Ordinal);
        lock (vipGate)
        {
            foreach (var p in sharedVipByPlatform.Keys.Union(next.Keys, StringComparer.Ordinal))
            {
                var oldList = sharedVipByPlatform.GetValueOrDefault(p);
                var newList = next.GetValueOrDefault(p);
                if (!LeaseListsEqual(oldList, newList))
                    changedPlatforms.Add(p);
            }
            sharedVipByPlatform = next;
            ScheduleVipExpiryLocked(earliestExpiry, nowMs);
        }

        foreach (var p in changedPlatforms)
            SharedPoolChanged?.Invoke(p);
    }

    private void ClearSharedVipPool()
    {
        CancellationTokenSource oldCts;
        lock (vipGate)
        {
            oldCts = vipSessionCts;
            vipSessionCts = new CancellationTokenSource();
            sharedVipByPlatform = new Dictionary<string, List<MusicSharedVipLease>>(StringComparer.Ordinal);
            vipExpiryTimer?.Dispose();
            vipExpiryTimer = null;
        }
        try { oldCts.Cancel(); } catch { }
        oldCts.Dispose();
        SharedPoolChanged?.Invoke(null);
    }

    private void ScheduleVipExpiryLocked(long earliestExpiry, long nowMs)
    {
        vipExpiryTimer?.Dispose();
        vipExpiryTimer = null;
        if (earliestExpiry == long.MaxValue || disposed) return;
        long delayMs = Math.Clamp(earliestExpiry - nowMs + 1000, 1000, int.MaxValue);
        vipExpiryTimer = new Timer(_ => PurgeExpiredVipLeases(), null, (int)delayMs, Timeout.Infinite);
    }

    private void PurgeExpiredVipLeases()
    {
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var affected = new List<string>();
        lock (vipGate)
        {
            long earliest = long.MaxValue;
            foreach (var (plat, list) in sharedVipByPlatform.ToArray())
            {
                int removed = list.RemoveAll(l => l.VipExpiresAtMs <= nowMs);
                if (removed > 0) affected.Add(plat);
                if (list.Count == 0) sharedVipByPlatform.Remove(plat);
                else earliest = Math.Min(earliest, list.Min(l => l.VipExpiresAtMs));
            }
            ScheduleVipExpiryLocked(earliest, nowMs);
        }
        foreach (var plat in affected)
            SharedPoolChanged?.Invoke(plat);
    }

    private static bool LeaseListsEqual(List<MusicSharedVipLease>? a, List<MusicSharedVipLease>? b)
    {
        int ac = a?.Count ?? 0;
        int bc = b?.Count ?? 0;
        if (ac != bc) return false;
        for (int i = 0; i < ac; i++)
            if (a![i].CookieHashPrefix != b![i].CookieHashPrefix || a[i].VipExpiresAtMs != b[i].VipExpiresAtMs)
                return false;
        return true;
    }

    private static string ComputeHashPrefix(string value)
    {
        var hash = SHA256.HashData(Encoding.UTF8.GetBytes(value));
        return Convert.ToHexStringLower(hash)[..16];
    }

    private void OnMusicAccountsChanged(string platform)
    {
        if (disposed || profile is not { Enabled: true, Mode: "server" }) return;
        var sessionToken = CurrentVipSessionToken();
        _ = ObserveBackgroundAsync(async () =>
        {
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token, sessionToken);
            await PublishOwnValidVipMusicCookiesAsync(linked.Token).ConfigureAwait(false);
        });
    }

    private async Task PublishOwnValidVipMusicCookiesAsync(CancellationToken token)
    {
        if (disposed || profile is not { Enabled: true, Mode: "server" }) return;
        var sessionToken = CurrentVipSessionToken();
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, sessionToken);
        await RunWithIdentityGuardAsync(async () =>
        {
            var validAccounts = await music.Application.Accounts.ReadValidShareableVipAccountsAsync(linked.Token).ConfigureAwait(false);
            await client.PublishSharedMusicCookiesAsync(validAccounts, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), linked.Token).ConfigureAwait(false);
            var pool = await client.GetSharedMusicCookiesAsync(linked.Token).ConfigureAwait(false);
            if (!linked.IsCancellationRequested)
                UpdateSharedVipPool(pool);
            return true;
        }).ConfigureAwait(false);
    }

    // -------------------------------------------------------------------------
    // Music Cross-Device Queue Push (300ms debounce + 5-min playing renew) & Handoff
    // -------------------------------------------------------------------------

    private void OnMusicQueueChanged(MusicQueueStateRecord _) => ScheduleQueuePush(immediatePause: false);
    private void OnMusicPlaybackChanged() => ScheduleQueuePush(immediatePause: false);

    private void OnMusicPlaybackPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is not (null or "" or nameof(MusicPlaybackCoordinator.IsPlaying))) return;
        bool playing = music.Playback.IsPlaying;
        if (playing == lastPublishedPlaying) return;
        lastPublishedPlaying = playing;
        UpdateQueueRenewTimer(playing);
        ScheduleQueuePush(immediatePause: !playing);
    }

    private void UpdateQueueRenewTimer(bool playing)
    {
        lock (timerGate)
        {
            queueRenewTimer?.Dispose();
            queueRenewTimer = null;
            if (playing && !disposed && profile?.Enabled == true)
            {
                queueRenewTimer = new Timer(_ => _ = ObserveBackgroundAsync(() => PushOwnMusicQueueAsync(isPlaying: true, lifetime.Token)),
                    null, QueuePlayingRenewIntervalMs, QueuePlayingRenewIntervalMs);
            }
        }
    }

    private void ScheduleQueuePush(bool immediatePause)
    {
        if (disposed || SyncOutboxHelper.IsApplyingRemote || profile is not { Enabled: true, PendingInitialConnection: false })
            return;
        if (immediatePause)
        {
            lock (timerGate) { queueDebounceTimer?.Dispose(); queueDebounceTimer = null; }
            _ = ObserveBackgroundAsync(() => PushOwnMusicQueueAsync(isPlaying: false, lifetime.Token));
            return;
        }
        lock (timerGate)
        {
            queueDebounceTimer?.Dispose();
            queueDebounceTimer = new Timer(_ => _ = ObserveBackgroundAsync(() => PushOwnMusicQueueAsync(music.Playback.IsPlaying, lifetime.Token)),
                null, QueuePushDebounceMs, Timeout.Infinite);
        }
    }

    private void StopQueueTimers()
    {
        lock (timerGate)
        {
            queueDebounceTimer?.Dispose(); queueDebounceTimer = null;
            queueRenewTimer?.Dispose(); queueRenewTimer = null;
        }
    }

    private async Task PushOwnMusicQueueAsync(bool isPlaying, CancellationToken token)
    {
        if (disposed || profile is not { Enabled: true, PendingInitialConnection: false }) return;
        await queueGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            await RunWithIdentityGuardAsync(async () =>
            {
                var req = await BuildOwnQueuePutRequestAsync(isPlaying, token).ConfigureAwait(false);
                await client.PutQueueAsync(req, token).ConfigureAwait(false);
                return true;
            }).ConfigureAwait(false);
        }
        finally { queueGate.Release(); }
    }

    private async Task<SyncQueuePutRequest> BuildOwnQueuePutRequestAsync(bool isPlaying, CancellationToken token)
    {
        var (queueState, songs) = await music.Application.Queue.ReadQueueWithSongsAsync(token).ConfigureAwait(false);
        var entriesArr = new JsonArray();
        string title = "", artist = "";
        foreach (var entry in queueState.Entries)
        {
            if (!songs.TryGetValue(entry.SongId, out var song) || song.Sources.Length == 0) continue;
            var entryObj = new JsonObject
            {
                ["id"] = entry.EntryId,
                ["songId"] = entry.SongId,
                ["song"] = MusicSyncCodec.EncodeSong(song)
            };
            entriesArr.Add(entryObj);
            if (entry.EntryId == queueState.CurrentId)
            {
                title = song.Title;
                artist = song.Artist;
            }
        }
        if (title.Length == 0 && entriesArr.Count > 0 && queueState.Entries.Length > 0 &&
            songs.TryGetValue(queueState.Entries[0].SongId, out var firstSong))
        {
            title = firstSong.Title;
            artist = firstSong.Artist;
        }

        string? currentId = entriesArr.Count > 0 ? queueState.CurrentId : null;
        var payloadObj = new JsonObject
        {
            ["currentId"] = currentId,
            ["entries"] = entriesArr
        };
        return new SyncQueuePutRequest(
            Platform: "windows",
            IsPlaying: isPlaying && entriesArr.Count > 0,
            CurrentEntryId: currentId ?? "",
            CurrentTrackTitle: title,
            CurrentTrackArtist: artist,
            TrackCount: entriesArr.Count,
            UpdatedAtMs: DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            Payload: JsonSerializer.SerializeToElement(payloadObj));
    }

    public bool TryConsumeMusicHandoff(MusicHandoffPromptInfo prompt)
    {
        if (string.IsNullOrEmpty(prompt.HandoffKey)) return true;
        lock (handoffGate)
        {
            if (string.Equals(consumedHandoffKey, prompt.HandoffKey, StringComparison.Ordinal))
                return false;
            consumedHandoffKey = prompt.HandoffKey;
            return true;
        }
    }

    public async Task<MusicHandoffPromptInfo?> ProbeMusicHandoffAsync(bool consume = true, CancellationToken token = default)
    {
        lock (handoffGate)
        {
            if (handoffProbeInFlight) return null;
            handoffProbeInFlight = true;
        }

        try
        {
            var p = profile ?? await LoadProfileAsync(token).ConfigureAwait(false);
            if (!p.Enabled || p.PendingInitialConnection || p.MigrationPaused) return null;

            SyncQueuesGetResult res;
            try
            {
                res = await RunWithIdentityGuardAsync(() => client.GetQueuesAsync(summaryOnly: true, token)).ConfigureAwait(false);
            }
            catch (BridgeException ex) when (ex.Code is "ACCOUNT_IDENTITY_CHANGED" or "MIGRATION_IN_PROGRESS" or "MIGRATION_PAUSED")
            {
                return null;
            }

            clockSkewMs = res.ClockSkewMs;
            var peer = res.Queues?.Ios;
            long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            long referenceNow = p.ProviderKind == "http" ? nowMs + clockSkewMs : nowMs;

            if (peer is null || !peer.IsPlaying || peer.TrackCount <= 0 || referenceNow - peer.UpdatedAtMs > HandoffActiveWindowMs)
            {
                ClearConsumedHandoff();
                return null;
            }

            // Consume-once key strictly excludes UpdatedAtMs so 5-minute playing heartbeats never re-prompt!
            string handoffKey = $"ios|{peer.CurrentEntryId ?? ""}|{peer.CurrentTrackTitle ?? ""}|{peer.CurrentTrackArtist ?? ""}";
            lock (handoffGate)
            {
                if (string.Equals(consumedHandoffKey, handoffKey, StringComparison.Ordinal))
                    return null;
                if (consume)
                    consumedHandoffKey = handoffKey;
            }

            string trackTitle = string.IsNullOrWhiteSpace(peer.CurrentTrackTitle) ? "未知歌曲" : peer.CurrentTrackTitle;
            return new MusicHandoffPromptInfo(
                PeerPlatform: "ios",
                PeerDisplayName: "iPhone",
                TrackTitle: trackTitle,
                TrackArtist: peer.CurrentTrackArtist ?? "",
                TrackCount: peer.TrackCount,
                UpdatedAtMs: peer.UpdatedAtMs,
                HandoffKey: handoffKey);
        }
        finally
        {
            lock (handoffGate)
                handoffProbeInFlight = false;
        }
    }

    public async Task<bool> AcceptMusicHandoffAsync(CancellationToken token = default)
    {
        var res = await RunWithIdentityGuardAsync(() => client.GetQueuesAsync(summaryOnly: false, token)).ConfigureAwait(false);
        var peer = res.Queues?.Ios;
        if (peer is null || peer.TrackCount <= 0) return false;
        return await RestoreRemoteQueueAsync(peer, autoPlay: true, allowEmptyClear: false, token).ConfigureAwait(false);
    }

    private async Task<bool> RestoreRemoteQueueAsync(SyncQueueEntryDto queueDto, bool autoPlay, bool allowEmptyClear, CancellationToken token)
    {
        if (queueDto.Payload is not { ValueKind: JsonValueKind.Object } payload) return false;
        if (!payload.TryGetProperty("entries", out var entriesEl) || entriesEl.ValueKind != JsonValueKind.Array) return false;

        string? targetCurrentId = payload.TryGetProperty("currentId", out var cid) && cid.ValueKind == JsonValueKind.String
            ? cid.GetString()
            : (string.IsNullOrWhiteSpace(queueDto.CurrentEntryId) ? null : queueDto.CurrentEntryId);

        var decodedSongs = new List<MusicSongRecord>();
        int currentIndex = 0;
        foreach (var entry in entriesEl.EnumerateArray())
        {
            if (entry.ValueKind != JsonValueKind.Object) continue;
            string? entryId = entry.TryGetProperty("id", out var eid) && eid.ValueKind == JsonValueKind.String ? eid.GetString() : null;
            JsonElement songEl = entry.TryGetProperty("song", out var sProp) && sProp.ValueKind == JsonValueKind.Object ? sProp : entry;
            if (MusicSyncCodec.TryDecodeSong(songEl) is not { } song) continue;
            if (targetCurrentId is not null && entryId == targetCurrentId)
                currentIndex = decodedSongs.Count;
            decodedSongs.Add(song);
        }

        if (decodedSongs.Count == 0)
        {
            if (!allowEmptyClear) return false;
            await music.AdoptRemoteQueueAsync([], 0, autoPlay: false, token).ConfigureAwait(false);
            return true;
        }
        var adopted = await music.Application.Songs.AdoptSongsAsync(decodedSongs, authoritative: false, durable: true, token).ConfigureAwait(false);
        await music.AdoptRemoteQueueAsync(adopted, currentIndex, autoPlay, token).ConfigureAwait(false);
        return true;
    }

    // -------------------------------------------------------------------------
    // G6-fix2 Outbox Push & Projection (S3-02 + S3-03 + #18)
    // -------------------------------------------------------------------------

    private void OnLocalOutboxCommitted(string domain, string entityKey)
    {
        if (disposed || profile is not { Enabled: true, PendingInitialConnection: false, MigrationPaused: false })
            return;
        ScheduleOutboxPush();
        if (domain == "novel_book")
            _ = ObserveBackgroundAsync(() => ScheduleNextDelayedOutboxWakeAsync(lifetime.Token));
    }

    private void ScheduleOutboxPush()
    {
        if (disposed) return;
        lock (timerGate)
        {
            outboxDebounceTimer?.Dispose();
            outboxDebounceTimer = new Timer(_ => _ = ObserveBackgroundAsync(() => FlushNativeOutboxAsync(lifetime.Token)),
                null, 250, Timeout.Infinite);
        }
    }

    /// <summary>
    /// #18: Queries MIN(available_at_ms > nowMs) among pending delayed rows and schedules a single precise timer
    /// whose callback enters FlushNativeOutboxAsync DIRECTLY (bypassing resettable 250ms debounce).
    /// </summary>
    private async Task ScheduleNextDelayedOutboxWakeAsync(CancellationToken token)
    {
        if (disposed || profile is not { Enabled: true, PendingInitialConnection: false, MigrationPaused: false })
            return;
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        long? nextAt = await SyncOutboxHelper.GetNextPendingAvailableAtMsAsync(dataStorage, nowMs, token).ConfigureAwait(false);
        lock (timerGate)
        {
            if (disposed) return;
            if (nextAt is not { } targetMs)
            {
                delayedOutboxWakeTimer?.Dispose();
                delayedOutboxWakeTimer = null;
                scheduledDelayedWakeAtMs = 0;
                return;
            }
            if (delayedOutboxWakeTimer is not null && scheduledDelayedWakeAtMs > nowMs && scheduledDelayedWakeAtMs <= targetMs)
                return;
            delayedOutboxWakeTimer?.Dispose();
            long delayMs = Math.Clamp(targetMs - nowMs + 100, 100, int.MaxValue);
            scheduledDelayedWakeAtMs = targetMs;
            delayedOutboxWakeTimer = new Timer(_ =>
            {
                lock (timerGate) { scheduledDelayedWakeAtMs = 0; }
                _ = ObserveBackgroundAsync(() => FlushNativeOutboxAsync(lifetime.Token));
            }, null, (int)delayMs, Timeout.Infinite);
        }
    }

    private static bool IsAdminSharedDomain(SyncProfileSnapshot p, string domain) =>
        p.Mode == "server" && p.ServerRole == "admin" &&
        domain is "film_scraper" or "film_cat_sources" or "film_pan_accounts" or "music_sources" or "novel_sources";

    private static bool ShouldAcceptPersonalDomain(SyncProfileSnapshot p, string domain)
    {
        if (p.Mode != "server") return true;
        if (domain is "film_scraper" or "film_cat_sources") return false;
        if (domain == "film_pan_accounts" && p.ServerRole == "admin") return false;
        if (domain == "music_sources" && p.MusicSyncMode == "server") return false;
        if (domain == "novel_sources" && p.NovelFollowServer) return false;
        return true;
    }

    private async Task FlushNativeOutboxAsync(CancellationToken token)
    {
        if (disposed || profile is not { Enabled: true, PendingInitialConnection: false, MigrationPaused: false })
            return;

        bool retriggerImmediately = false;
        await pushGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            if (disposed || profile is not { Enabled: true, PendingInitialConnection: false, MigrationPaused: false } p)
                return;

            await RunWithIdentityGuardAsync(async () =>
            {
                var prepared = await client.PreparePushAsync(token).ConfigureAwait(false);
                if (prepared.Candidates.Length == 0) return true;

                long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                var personalEvents = new List<SyncPushEventInput>();
                var personalClaimed = new List<(string Domain, string EntityKey, long MaxSeq)>();
                var skippedOutboxRows = new List<(string Domain, string EntityKey, long MaxSeq)>();
                var adminSharedClaimedList = new List<SyncClaimedAdminShared<JsonElement>>();
                var claimedAdminDomains = new HashSet<string>(StringComparer.Ordinal);
                var ackedAdminSharedDomains = new HashSet<string>(StringComparer.Ordinal);
                bool personalPushed = false;

                try
                {
                    foreach (var cand in prepared.Candidates)
                    {
                        if (cand.Domain == "film_history") continue; // Node-owned

                        // #13 + #22 + #14: Admin shared domains claimed atomically with full snapshot + expectedSha256 in BEGIN IMMEDIATE!
                        if (IsAdminSharedDomain(p, cand.Domain))
                        {
                            if (!claimedAdminDomains.Add(cand.Domain)) continue;
                            var sharedClaim = await SyncOutboxHelper.ClaimAdminSharedDomainAsync(
                                dataStorage, cand.Domain, nowMs,
                                db => ProjectAdminSharedConfigInSession(db, cand.Domain),
                                token).ConfigureAwait(false);
                            if (sharedClaim is not null)
                                adminSharedClaimedList.Add(sharedClaim);
                            continue;
                        }

                        if (!ShouldAcceptPersonalDomain(p, cand.Domain))
                        {
                            // R2-01: Purge ready outbox rows for domains excluded by current mode/role/sub-options
                            // so HasReadyPendingOutboxAsync cannot enter an infinite RPC spin-loop.
                            skippedOutboxRows.Add((cand.Domain, cand.EntityKey, cand.Seq));
                            continue;
                        }

                        // All personal domains (including music_sources via music_script_installations!) projected inside BEGIN IMMEDIATE!
                        var nativeClaimed = await SyncOutboxHelper.ClaimAndProjectAsync(
                            dataStorage, cand.Domain, cand.EntityKey, nowMs,
                            (db, _) => ProjectNativeEntityInSession(db, cand.Domain, cand.EntityKey),
                            token).ConfigureAwait(false);
                        if (nativeClaimed is null) continue;

                        personalClaimed.Add((nativeClaimed.Domain, nativeClaimed.EntityKey, nativeClaimed.MaxSeqIncluded));
                        personalEvents.Add(new SyncPushEventInput(
                            nativeClaimed.Domain,
                            nativeClaimed.EntityKey,
                            nativeClaimed.Op,
                            nativeClaimed.Payload,
                            nativeClaimed.UpdatedAtMs,
                            nativeClaimed.MaxSeqIncluded,
                            nativeClaimed.MaxSeqIncluded));
                    }

                    // R2-01: Delete ready outbox rows skipped by current mode/role/sub-option policy (never touches throttled rows).
                    if (skippedOutboxRows.Count > 0)
                        await AckNativeOutboxRowsAsync(skippedOutboxRows, token).ConfigureAwait(false);

                    // 1. Publish admin shared configs (with tx-captured expectedSha256) & ack per domain.
                    if (string.Equals(p.ProviderKind, "http", StringComparison.Ordinal) && adminSharedClaimedList.Count > 1)
                    {
                        var tasks = adminSharedClaimedList.Select(async claim =>
                        {
                            try
                            {
                                await client.PublishSharedConfigAsync(claim.Domain, claim.Snapshot, claim.ExpectedSha256, token).ConfigureAwait(false);
                                return (Claim: claim, Error: (Exception?)null);
                            }
                            catch (Exception ex)
                            {
                                return (Claim: claim, Error: (Exception?)ex);
                            }
                        }).ToArray();

                        var results = await Task.WhenAll(tasks).ConfigureAwait(false);
                        var succeededClaims = new List<SyncClaimedAdminShared<JsonElement>>();
                        var errorsByDomain = new Dictionary<string, Exception>(StringComparer.Ordinal);
                        foreach (var (claim, err) in results)
                        {
                            if (err is null)
                                succeededClaims.Add(claim);
                            else
                                errorsByDomain[claim.Domain] = err;
                        }

                        if (succeededClaims.Count > 0)
                        {
                            var ackRows = new List<(string Domain, string EntityKey, long MaxSeq)>();
                            foreach (var claim in succeededClaims)
                                ackRows.AddRange(claim.ClaimedKeys);
                            await AckNativeOutboxRowsAsync(ackRows, token).ConfigureAwait(false);
                            foreach (var claim in succeededClaims)
                                ackedAdminSharedDomains.Add(claim.Domain);
                        }

                        if (errorsByDomain.Count > 0)
                        {
                            Exception? identityError = null;
                            Exception? firstError = null;
                            foreach (var key in AdminSharedConfigKeys)
                            {
                                if (!errorsByDomain.TryGetValue(key, out var err)) continue;
                                if (err is BridgeException { Code: "ACCOUNT_IDENTITY_CHANGED" } && identityError is null)
                                    identityError = err;
                                firstError ??= err;
                            }
                            if ((identityError ?? firstError) is { } errToThrow)
                                ExceptionDispatchInfo.Capture(errToThrow).Throw();
                        }
                    }
                    else
                    {
                        foreach (var claim in adminSharedClaimedList)
                        {
                            await client.PublishSharedConfigAsync(claim.Domain, claim.Snapshot, claim.ExpectedSha256, token).ConfigureAwait(false);
                            await AckNativeOutboxRowsAsync(claim.ClaimedKeys, token).ConfigureAwait(false);
                            ackedAdminSharedDomains.Add(claim.Domain);
                        }
                    }

                    // 2. Push personal events + Node film_history outbox.
                    if (personalEvents.Count > 0 || prepared.Candidates.Any(c => c.Domain == "film_history"))
                    {
                        var execResult = await client.ExecutePushAsync(personalEvents, includeNodeOutbox: true, token).ConfigureAwait(false);
                        personalPushed = true;
                        if (execResult.RejectedNative is { Length: > 0 } rejected)
                            await ApplyRejectedNativeSnapshotsAsync(rejected, token).ConfigureAwait(false);
                        // #4 / G1R3-O3-1: propagate partialError string code AFTER applying any acked rejectedNative!
                        if (!string.IsNullOrEmpty(execResult.PartialError))
                            throw new BridgeException(execResult.PartialError);
                    }

                    // #18: check if newly ready outbox rows arrived during this push pass.
                    long afterMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                    retriggerImmediately = await SyncOutboxHelper.HasReadyPendingOutboxAsync(dataStorage, afterMs, token).ConfigureAwait(false);
                }
                catch
                {
                    foreach (var claim in adminSharedClaimedList)
                    {
                        if (!ackedAdminSharedDomains.Contains(claim.Domain))
                            await SyncOutboxHelper.RevertInflightAsync(dataStorage, claim.ClaimedKeys, CancellationToken.None).ConfigureAwait(false);
                    }
                    if (!personalPushed && personalClaimed.Count > 0)
                        await SyncOutboxHelper.RevertInflightAsync(dataStorage, personalClaimed, CancellationToken.None).ConfigureAwait(false);
                    throw;
                }
                return true;
            }).ConfigureAwait(false);
        }
        finally
        {
            pushGate.Release();
        }

        if (!disposed)
        {
            if (retriggerImmediately)
                _ = ObserveBackgroundAsync(() => FlushNativeOutboxAsync(lifetime.Token));
            else
                _ = ObserveBackgroundAsync(() => ScheduleNextDelayedOutboxWakeAsync(lifetime.Token));
        }
    }

    private Task AckNativeOutboxRowsAsync(IReadOnlyList<(string Domain, string EntityKey, long MaxSeq)> items, CancellationToken token)
    {
        if (items.Count == 0) return Task.CompletedTask;
        return dataStorage.WriteAsync(db =>
        {
            foreach (var (domain, entityKey, maxSeq) in items)
                db.Execute("DELETE FROM sync_outbox_events WHERE domain=$d AND entity_key=$k AND seq<=$s",
                    ("$d", domain), ("$k", entityKey), ("$s", maxSeq));
            return true;
        }, token);
    }

    private async Task PublishAllAdminSharedConfigsAsync(SyncProfileSnapshot currentProfile, CancellationToken token)
    {
        if (string.Equals(currentProfile.ProviderKind, "http", StringComparison.Ordinal))
        {
            var payloads = await dataStorage.ReadSnapshotAsync(db =>
            {
                var list = new List<(string Key, JsonElement Data, string? ExpectedSha)>(AdminSharedConfigKeys.Length);
                foreach (var key in AdminSharedConfigKeys)
                {
                    var projected = ProjectAdminSharedConfigInSession(db, key);
                    var sha = db.Scalar<string>("SELECT remote_cursor FROM sync_domain_cursors WHERE domain=$d", ("$d", "shared." + key));
                    list.Add((key, projected, sha));
                }
                return list;
            }, token).ConfigureAwait(false);

            var tasks = payloads.Select(async item =>
            {
                try
                {
                    await client.PublishSharedConfigAsync(item.Key, item.Data, item.ExpectedSha, token).ConfigureAwait(false);
                    return (item.Key, Error: (Exception?)null);
                }
                catch (Exception ex)
                {
                    return (item.Key, Error: (Exception?)ex);
                }
            }).ToArray();

            var results = await Task.WhenAll(tasks).ConfigureAwait(false);
            Exception? identityError = null;
            Exception? firstError = null;
            foreach (var (_, err) in results)
            {
                if (err is null) continue;
                if (err is BridgeException { Code: "ACCOUNT_IDENTITY_CHANGED" } && identityError is null)
                    identityError = err;
                firstError ??= err;
            }
            if ((identityError ?? firstError) is { } errToThrow)
                ExceptionDispatchInfo.Capture(errToThrow).Throw();
            return;
        }

        foreach (var key in AdminSharedConfigKeys)
        {
            var (data, expectedSha) = await dataStorage.ReadSnapshotAsync(db =>
            {
                var projected = ProjectAdminSharedConfigInSession(db, key);
                var sha = db.Scalar<string>("SELECT remote_cursor FROM sync_domain_cursors WHERE domain=$d", ("$d", "shared." + key));
                return (projected, sha);
            }, token).ConfigureAwait(false);
            await client.PublishSharedConfigAsync(key, data, expectedSha, token).ConfigureAwait(false);
        }
    }

    // -------------------------------------------------------------------------
    // 11-Domain Native Authoritative Table Projection (inside BEGIN IMMEDIATE)
    // -------------------------------------------------------------------------

    private static JsonElement ProjectAdminSharedConfigInSession(DatabaseSession db, string key) => key switch
    {
        "film_scraper" => ProjectFilmScraper(db),
        "film_cat_sources" => ProjectSharedFilmCatSources(db),
        "film_pan_accounts" => ProjectSharedFilmPanAccounts(db),
        "music_sources" => ProjectSharedMusicSources(db),
        "novel_sources" => ProjectSharedNovelSources(db),
        _ => throw new BridgeException("INVALID_SHARED_KEY")
    };

    private static JsonElement? ProjectNativeEntityInSession(DatabaseSession db, string domain, string entityKey) => domain switch
    {
        "film_favorite" => ProjectFilmFavorite(db, entityKey),
        "film_preferences" => ProjectFilmPreferences(db),
        "film_scraper" => ProjectFilmScraper(db),
        "film_cat_sources" => ProjectFilmCatSource(db, entityKey),
        "film_pan_accounts" => ProjectPanAccount(db, entityKey),
        "music_collection" => MusicCollectionService.ProjectCollectionInSession(db, entityKey),
        "music_settings" => ProjectMusicSettings(db),
        "music_sources" => ProjectMusicSource(db, entityKey),
        "music_accounts" => ProjectMusicAccount(db, entityKey),
        "novel_book" => ProjectNovelBook(db, entityKey),
        "novel_settings" => ProjectNovelSettings(db),
        "novel_sources" => ProjectNovelSource(db, entityKey),
        _ => null
    };

    // Section 3 #3 + #14: music_sources projected directly from music_script_installations inside SQLite tx!
    private static JsonObject? ProjectMusicSourceObject(DatabaseSession db, string installationId)
    {
        if (!db.TryQuerySingle("""
            SELECT installation_id,name,enabled,origin_kind,origin_url,current_hash,current_version
            FROM music_script_installations
            WHERE installation_id=$id AND origin_kind='network'
            """, r => new JsonObject
            {
                ["installationId"] = r.GetString(0),
                ["name"] = r.GetString(1),
                ["enabled"] = r.GetBool(2),
                ["originKind"] = r.GetString(3),
                ["originUrl"] = r.GetNullableString(4) ?? "",
                ["currentHash"] = r.GetNullableString(5) ?? "",
                ["currentVersion"] = r.GetNullableString(6) ?? ""
            }, out var obj, ("$id", installationId)))
            return null;
        return obj;
    }

    private static JsonElement? ProjectMusicSource(DatabaseSession db, string installationId) =>
        ProjectMusicSourceObject(db, installationId) is { } obj ? JsonSerializer.SerializeToElement(obj) : null;

    private static JsonElement ProjectSharedMusicSources(DatabaseSession db)
    {
        var itemsArr = new JsonArray();
        foreach (var id in db.Query("SELECT installation_id FROM music_script_installations WHERE origin_kind='network' ORDER BY position, installation_id", r => r.GetString(0)))
        {
            if (ProjectMusicSourceObject(db, id) is { } item)
                itemsArr.Add(item);
        }
        return JsonSerializer.SerializeToElement(new JsonObject { ["items"] = itemsArr });
    }

    // Section 3 #7: film_favorite (including siteEntry)
    private static JsonElement? ProjectFilmFavorite(DatabaseSession db, string targetId)
    {
        if (!db.TryQuerySingle("""
            SELECT target_id,keyword,title,poster,score,text_badge,subtitle,
                   content_kind,year,tmdb_kind,tmdb_id,douban_kind,douban_id,added_at_ms,
                   site_source_key,site_installation_id,site_key,site_detail_id_kind,site_detail_id_text,
                   site_raw_title,site_remark,site_poster
            FROM film_favorites WHERE target_id=$id
            """, r =>
            {
                var obj = new JsonObject
                {
                    ["targetId"] = r.GetString(0),
                    ["keyword"] = r.GetString(1),
                    ["title"] = r.GetString(2),
                    ["poster"] = r.GetString(3),
                    ["score"] = r.GetString(4),
                    ["textBadge"] = r.GetString(5),
                    ["subtitle"] = r.GetString(6),
                    ["addedAtMs"] = r.GetInt64(13)
                };
                if (!r.IsDBNull(7)) obj["contentKind"] = r.GetString(7);
                if (!r.IsDBNull(8)) obj["year"] = r.GetInt32(8);
                if (!r.IsDBNull(9) && !r.IsDBNull(10)) obj["tmdb"] = new JsonObject { ["kind"] = r.GetString(9), ["id"] = r.GetInt32(10) };
                if (!r.IsDBNull(11) && !r.IsDBNull(12)) obj["douban"] = new JsonObject { ["kind"] = r.GetString(11), ["id"] = r.GetString(12) };
                if (!r.IsDBNull(14) && !r.IsDBNull(18))
                {
                    var se = new JsonObject
                    {
                        ["sourceKey"] = r.GetString(14),
                        ["detailIdKind"] = r.GetNullableString(17) ?? "text",
                        ["detailIdText"] = r.GetString(18),
                        ["rawTitle"] = r.GetNullableString(19) ?? "",
                        ["remark"] = r.GetNullableString(20) ?? "",
                        ["poster"] = r.GetNullableString(21) ?? ""
                    };
                    if (!r.IsDBNull(15)) se["installationId"] = r.GetString(15);
                    if (!r.IsDBNull(16)) se["siteKey"] = r.GetString(16);
                    obj["siteEntry"] = se;
                }
                return JsonSerializer.SerializeToElement(obj);
            }, out var result, ("$id", targetId)))
            return null;
        return result;
    }

    // Section 3 #8 + #19: film_preferences (always emits all 4 list arrays explicitly)
    private static JsonElement ProjectFilmPreferences(DatabaseSession db)
    {
        var obj = new JsonObject
        {
            ["iosAutoPrepare"] = false,
            ["metadataViewProvider"] = "tmdb",
            ["historyFastStart"] = false,
            ["ruleOrder"] = new JsonArray(),
            ["panOrder"] = new JsonArray(),
            ["keywords"] = new JsonArray(),
            ["siteCleanKeywords"] = new JsonArray()
        };
        if (db.TryQuerySingle("SELECT ios_auto_prepare,metadata_view_provider,history_fast_start FROM film_preferences WHERE singleton=1",
            r => (r.GetBool(0), r.GetString(1), r.GetBool(2)), out var root))
        {
            obj["iosAutoPrepare"] = root.Item1;
            obj["metadataViewProvider"] = root.Item2;
            obj["historyFastStart"] = root.Item3;
        }
        var lists = new Dictionary<string, JsonArray>(StringComparer.Ordinal);
        foreach (var (kind, val) in db.Query("SELECT list_kind,item_value FROM film_preference_items ORDER BY list_kind,position",
            r => (r.GetString(0), r.GetString(1))))
        {
            if (!lists.TryGetValue(kind, out var arr)) lists[kind] = arr = [];
            arr.Add(val);
        }
        foreach (var (k, v) in lists) obj[k] = v;

        if (db.TryQuerySingle("""
            SELECT enabled,display_area,opacity,font_scale,block_fixed,block_scroll,block_color,block_advanced,block_repeat_count
            FROM film_danmaku_settings WHERE singleton=1
            """, r => new JsonObject
            {
                ["enabled"] = r.GetBool(0), ["displayArea"] = r.GetInt32(1), ["opacity"] = r.GetInt32(2), ["fontScale"] = r.GetInt32(3),
                ["blockFixed"] = r.GetBool(4), ["blockScroll"] = r.GetBool(5), ["blockColor"] = r.GetBool(6),
                ["blockAdvanced"] = r.GetBool(7), ["blockRepeatCount"] = r.GetBool(8)
            }, out var dk))
        {
            obj["danmaku"] = dk;
        }

        var ruleGroupsObj = new JsonObject();
        var overridden = db.Query("SELECT group_name,overridden FROM film_rule_groups", r => (r.GetString(0), r.GetBool(1)));
        var rulesByGroup = new Dictionary<string, JsonArray>(StringComparer.Ordinal);
        foreach (var row in db.Query("SELECT group_name,pattern,replacement,flags FROM film_rules ORDER BY group_name,position",
            r => (Group: r.GetString(0), Pattern: r.GetString(1), Rep: r.GetNullableString(2), Flags: r.GetNullableString(3))))
        {
            if (!rulesByGroup.TryGetValue(row.Group, out var arr)) rulesByGroup[row.Group] = arr = [];
            var rObj = new JsonObject { ["pattern"] = row.Pattern };
            if (row.Rep is not null) rObj["replacement"] = row.Rep;
            if (row.Flags is not null) rObj["flags"] = row.Flags;
            arr.Add(rObj);
        }
        foreach (var (grp, isOverridden) in overridden)
        {
            ruleGroupsObj[grp] = new JsonObject
            {
                ["overridden"] = isOverridden,
                ["rules"] = rulesByGroup.TryGetValue(grp, out var arr) ? arr : new JsonArray()
            };
        }
        obj["ruleGroups"] = ruleGroupsObj;

        var manualArr = new JsonArray();
        foreach (var m in db.Query("""
            SELECT match_id,position_order,target_id,match_kind,title,name,source_key,detail_id_kind,detail_id_text,
                   provider,share_url,share_password,season_hint,enabled,auto_disable,failure_count
            FROM film_manual_matches ORDER BY position_order, match_id
            """, r =>
            {
                var item = new JsonObject
                {
                    ["matchId"] = r.GetString(0),
                    ["positionOrder"] = r.GetInt32(1),
                    ["targetId"] = r.GetString(2),
                    ["enabled"] = r.GetBool(13),
                    ["autoDisable"] = r.GetBool(14),
                    ["failureCount"] = r.GetInt32(15)
                };
                if (!r.IsDBNull(3)) item["matchKind"] = r.GetString(3);
                if (!r.IsDBNull(4)) item["title"] = r.GetString(4);
                if (!r.IsDBNull(5)) item["name"] = r.GetString(5);
                if (!r.IsDBNull(6)) item["sourceKey"] = r.GetString(6);
                if (!r.IsDBNull(7)) item["detailIdKind"] = r.GetString(7);
                if (!r.IsDBNull(8)) item["detailIdText"] = r.GetString(8);
                if (!r.IsDBNull(9)) item["provider"] = r.GetString(9);
                if (!r.IsDBNull(10)) item["shareUrl"] = r.GetString(10);
                if (!r.IsDBNull(11)) item["sharePassword"] = r.GetString(11);
                if (!r.IsDBNull(12)) item["seasonHint"] = r.GetInt32(12);
                return item;
            }))
            manualArr.Add(m);
        obj["manualMatches"] = manualArr;

        var blockedArr = new JsonArray();
        foreach (var b in db.Query("""
            SELECT block_id,position_order,target_id,source_key,detail_id_kind,detail_id_text,line_id_kind,line_id_text
            FROM film_blocked_sources ORDER BY position_order, block_id
            """, r =>
            {
                var item = new JsonObject
                {
                    ["blockId"] = r.GetString(0),
                    ["positionOrder"] = r.GetInt32(1),
                    ["targetId"] = r.GetString(2),
                    ["sourceKey"] = r.GetString(3),
                    ["detailIdKind"] = r.GetString(4),
                    ["detailIdText"] = r.GetString(5)
                };
                if (!r.IsDBNull(6)) item["lineIdKind"] = r.GetString(6);
                if (!r.IsDBNull(7)) item["lineIdText"] = r.GetString(7);
                return item;
            }))
            blockedArr.Add(b);
        obj["blockedSources"] = blockedArr;

        return JsonSerializer.SerializeToElement(obj);
    }

    private static JsonElement ProjectFilmScraper(DatabaseSession db)
    {
        var obj = new JsonObject();
        if (db.TryQuerySingle("SELECT api_base,image_base,api_key,access_token,language,region,include_adult FROM tmdb_settings WHERE singleton=1",
            r => new JsonObject
            {
                ["apiBase"] = r.GetString(0), ["imageBase"] = r.GetString(1), ["apiKey"] = r.GetString(2),
                ["accessToken"] = r.GetString(3), ["language"] = r.GetString(4), ["region"] = r.GetString(5),
                ["includeAdult"] = r.GetBool(6)
            }, out var tmdb))
            obj["tmdb"] = tmdb;
        if (db.TryQuerySingle("SELECT api_base,search_base,image_base,api_proxy,image_proxy,cookie FROM douban_settings WHERE singleton=1",
            r => new JsonObject
            {
                ["apiBase"] = r.GetString(0), ["searchBase"] = r.GetString(1), ["imageBase"] = r.GetString(2),
                ["apiProxy"] = r.GetString(3), ["imageProxy"] = r.GetString(4), ["cookie"] = r.GetString(5)
            }, out var douban))
            obj["douban"] = douban;
        return JsonSerializer.SerializeToElement(obj);
    }

    // Section 3 #5: film_cat_sources
    private static JsonElement? ProjectFilmCatSource(DatabaseSession db, string installationId)
    {
        if (!db.TryQuerySingle("""
            SELECT installation_id,name,source_type,source_url,enabled,input_revision
            FROM cat_scripts WHERE installation_id=$id AND source_type='network'
            """, r => new JsonObject
            {
                ["installationId"] = r.GetString(0),
                ["name"] = r.GetString(1),
                ["sourceType"] = r.GetString(2),
                ["sourceUrl"] = r.GetNullableString(3) ?? "",
                ["enabled"] = r.GetBool(4),
                ["inputRevision"] = r.GetInt64(5)
            }, out var obj, ("$id", installationId)))
            return null;
        return JsonSerializer.SerializeToElement(obj);
    }

    private static JsonElement ProjectSharedFilmCatSources(DatabaseSession db)
    {
        int port = db.TryQuerySingle("SELECT port FROM cat_settings WHERE singleton=1", r => r.GetInt32(0), out int p) ? p : 0;
        var providersObj = new JsonObject();
        foreach (var (prov, enabled) in db.Query("SELECT provider,enabled FROM cat_providers ORDER BY position", r => (r.GetString(0), r.GetBool(1))))
            providersObj[prov] = enabled;

        var aliasesByPos = new Dictionary<int, JsonArray>();
        foreach (var (mp, al) in db.Query("SELECT mapping_position,alias FROM cat_mapping_aliases ORDER BY mapping_position,position", r => (r.GetInt32(0), r.GetString(1))))
        {
            if (!aliasesByPos.TryGetValue(mp, out var arr)) aliasesByPos[mp] = arr = [];
            arr.Add(al);
        }
        var mappingsArr = new JsonArray();
        foreach (var (pos, prov) in db.Query("SELECT position,provider FROM cat_mappings ORDER BY position", r => (r.GetInt32(0), r.GetString(1))))
        {
            mappingsArr.Add(new JsonObject
            {
                ["provider"] = prov,
                ["aliases"] = aliasesByPos.TryGetValue(pos, out var arr) ? arr : new JsonArray()
            });
        }

        var scriptsArr = new JsonArray();
        foreach (var s in db.Query("""
            SELECT installation_id,name,source_type,source_url,enabled,input_revision
            FROM cat_scripts WHERE source_type='network' ORDER BY position
            """, r => new JsonObject
            {
                ["installationId"] = r.GetString(0),
                ["name"] = r.GetString(1),
                ["sourceType"] = r.GetString(2),
                ["sourceUrl"] = r.GetNullableString(3) ?? "",
                ["enabled"] = r.GetBool(4),
                ["inputRevision"] = r.GetInt64(5)
            }))
            scriptsArr.Add(s);

        return JsonSerializer.SerializeToElement(new JsonObject
        {
            ["port"] = port,
            ["providers"] = providersObj,
            ["mappings"] = mappingsArr,
            ["scripts"] = scriptsArr
        });
    }

    // Section 3 #6: film_pan_accounts
    private static JsonObject? ProjectPanAccountObject(DatabaseSession db, string provider)
    {
        if (!db.TryQuerySingle("""
            SELECT provider,cookie,username,password,authorization,refreshed_at_ms
            FROM pan_accounts WHERE provider=$p AND account_revision>0
            """, r =>
            {
                var creds = new JsonObject();
                if (!r.IsDBNull(1)) creds["cookie"] = r.GetString(1);
                if (!r.IsDBNull(2)) creds["username"] = r.GetString(2);
                if (!r.IsDBNull(3)) creds["password"] = r.GetString(3);
                if (!r.IsDBNull(4)) creds["authorization"] = r.GetString(4);
                if (!r.IsDBNull(5)) creds["refreshedAt"] = r.GetInt64(5);
                return creds.Count == 0 ? null : new JsonObject { ["provider"] = r.GetString(0), ["credentials"] = creds };
            }, out var obj, ("$p", provider)) || obj is null)
            return null;
        return obj;
    }

    private static JsonElement? ProjectPanAccount(DatabaseSession db, string provider) =>
        ProjectPanAccountObject(db, provider) is { } obj ? JsonSerializer.SerializeToElement(obj) : null;

    private static JsonElement ProjectSharedFilmPanAccounts(DatabaseSession db)
    {
        var accountsObj = new JsonObject();
        foreach (var prov in db.Query("SELECT provider FROM pan_accounts WHERE account_revision>0", r => r.GetString(0)))
        {
            if (ProjectPanAccountObject(db, prov) is { } entry)
                accountsObj[prov] = entry;
        }
        return JsonSerializer.SerializeToElement(new JsonObject { ["accounts"] = accountsObj });
    }

    // Section 3 #9 + #20 + #24: music_settings (nullable quality_request + songSourceKeys[])
    private static JsonElement ProjectMusicSettings(DatabaseSession db)
    {
        var obj = new JsonObject();
        if (db.TryQuerySingle("SELECT platform FROM music_catalog_source WHERE scope='local'", r => r.GetString(0), out var catPlat))
            obj["catalogSource"] = catPlat;

        if (db.TryQuerySingle("SELECT playlist_view,player_theme,color_mode,color_palette FROM music_appearance WHERE scope='local'",
            r => new JsonObject { ["playlistView"] = r.GetString(0), ["playerTheme"] = r.GetString(1), ["colorMode"] = r.GetString(2), ["colorPalette"] = r.GetString(3) }, out var app))
            obj["appearance"] = app;

        if (db.TryQuerySingle("""
            SELECT mode,lyrics_enabled,show_main_lyric,show_translation,show_romanization,quality_request
            FROM music_playback_settings WHERE scope='local'
            """, r => new JsonObject
            {
                ["mode"] = r.GetInt64(0),
                ["lyricsEnabled"] = r.GetBool(1),
                ["showMainLyric"] = r.GetBool(2),
                ["showTranslation"] = r.GetBool(3),
                ["showRomanization"] = r.GetBool(4),
                ["qualityRequest"] = r.GetNullableString(5) ?? "auto"
            }, out var playback))
            obj["playback"] = playback;

        var playbackLists = new JsonObject();
        var pbByKind = new Dictionary<string, JsonArray>(StringComparer.Ordinal);
        foreach (var (lk, val) in db.Query("SELECT list_kind,item_value FROM music_playback_lists WHERE scope='local' ORDER BY list_kind,position", r => (r.GetString(0), r.GetString(1))))
        {
            if (!pbByKind.TryGetValue(lk, out var arr)) pbByKind[lk] = arr = [];
            arr.Add(val);
        }
        foreach (var (k, v) in pbByKind) playbackLists[k] = v;
        obj["playbackLists"] = playbackLists;

        var feedbackObj = new JsonObject { ["wy"] = false, ["tx"] = false, ["kg"] = false };
        foreach (var (plat, enabled) in db.Query("SELECT platform,enabled FROM music_feedback_platforms WHERE scope='device' ORDER BY position", r => (r.GetString(0), r.GetBool(1))))
            feedbackObj[plat] = enabled;
        obj["feedbackPlatforms"] = feedbackObj;

        if (db.TryQuerySingle("""
            SELECT songs_pages,songs_concurrency,songs_cache_minutes,playlists_pages,playlists_concurrency,playlists_cache_minutes
            FROM music_search_policy WHERE scope='local'
            """, r => new JsonObject
            {
                ["songsPages"] = r.GetInt32(0),
                ["songsConcurrency"] = r.GetInt32(1),
                ["songsCacheMinutes"] = r.GetInt32(2),
                ["playlistsPages"] = r.GetInt32(3),
                ["playlistsConcurrency"] = r.GetInt32(4),
                ["playlistsCacheMinutes"] = r.GetInt32(5)
            }, out var searchPolicy))
        {
            var platMap = new Dictionary<string, JsonArray>(StringComparer.Ordinal);
            foreach (var (tk, lk, pl) in db.Query("SELECT target_kind,list_kind,platform FROM music_search_policy_platforms WHERE scope='local' ORDER BY target_kind,list_kind,position",
                r => (r.GetString(0), r.GetString(1), r.GetString(2))))
            {
                string key = $"{tk}.{lk}";
                if (!platMap.TryGetValue(key, out var arr)) platMap[key] = arr = [];
                arr.Add(pl);
            }
            var platformsObj = new JsonObject();
            foreach (var (k, v) in platMap) platformsObj[k] = v;
            searchPolicy["platforms"] = platformsObj;
            obj["searchPolicy"] = searchPolicy;
        }

        var exclArr = new JsonArray();
        var exclRows = db.Query("""
            SELECT exclusion_id,song_id,provider,platform,provider_name,title,artist,excluded_at_ms,source_key
            FROM music_source_exclusions WHERE scope='local' ORDER BY position
            """, r => (
                ExclusionId: r.GetString(0),
                SongId: r.GetString(1),
                Provider: r.GetString(2),
                Platform: r.GetString(3),
                ProviderName: r.GetString(4),
                Title: r.GetString(5),
                Artist: r.GetString(6),
                ExcludedAtMs: r.GetInt64(7),
                SourceKey: r.GetNullableString(8)));
        foreach (var e in exclRows)
        {
            var songSourceKeys = new JsonArray();
            foreach (var sk in db.Query("SELECT source_key FROM music_song_sources WHERE song_id=$sid ORDER BY position",
                r => r.GetString(0), ("$sid", e.SongId)))
                songSourceKeys.Add(sk);

            exclArr.Add(new JsonObject
            {
                ["exclusionId"] = e.ExclusionId,
                ["songId"] = e.SongId,
                ["provider"] = e.Provider,
                ["platform"] = e.Platform,
                ["providerName"] = e.ProviderName,
                ["title"] = e.Title,
                ["artist"] = e.Artist,
                ["excludedAtMs"] = e.ExcludedAtMs,
                ["sourceKey"] = e.SourceKey,
                ["songSourceKeys"] = songSourceKeys
            });
        }
        obj["sourceExclusions"] = exclArr;

        return JsonSerializer.SerializeToElement(obj);
    }

    private static JsonElement? ProjectMusicAccount(DatabaseSession db, string platform)
    {
        if (!db.TryQuerySingle("""
            SELECT platform,cookie,profile_user_id,profile_display_name,profile_avatar,share_enabled
            FROM music_accounts WHERE platform=$p AND cookie IS NOT NULL
            """, r => new JsonObject
            {
                ["platform"] = r.GetString(0),
                ["cookie"] = r.GetString(1),
                ["userId"] = r.GetNullableString(2) ?? "",
                ["displayName"] = r.GetNullableString(3) ?? "",
                ["avatar"] = r.GetNullableString(4),
                ["shareEnabled"] = r.GetBool(5)
            }, out var obj, ("$p", platform)))
            return null;
        return JsonSerializer.SerializeToElement(obj);
    }

    // Section 3 #10: novel_book
    private static JsonElement? ProjectNovelBook(DatabaseSession db, string bookId)
    {
        if (!db.TryQuerySingle("""
            SELECT b.book_id,b.installation_id,b.book_url,b.identity_key,b.name,b.author,b.toc_url,b.cover_url,b.intro,b.latest_chapter_title,
                   b.on_shelf,b.pinned_at_ms,b.added_at_ms,
                   p.chapter_url,p.chapter_title,p.chapter_index,p.block_index,p.utf16_offset,p.ratio,p.read_at_ms
            FROM novel_books b LEFT JOIN novel_progress p ON p.book_id=b.book_id
            WHERE b.book_id=$id
            """, r =>
            {
                var obj = new JsonObject
                {
                    ["bookId"] = r.GetString(0),
                    ["installationId"] = r.GetString(1),
                    ["bookUrl"] = r.GetString(2),
                    ["identityKey"] = r.GetString(3),
                    ["name"] = r.GetString(4),
                    ["author"] = r.GetString(5),
                    ["tocUrl"] = r.GetString(6),
                    ["coverUrl"] = r.GetString(7),
                    ["intro"] = r.GetString(8),
                    ["latestChapterTitle"] = r.GetString(9),
                    ["onShelf"] = r.GetBool(10),
                    ["addedAtMs"] = r.GetInt64(12)
                };
                if (!r.IsDBNull(11)) obj["pinnedAtMs"] = r.GetInt64(11);
                if (!r.IsDBNull(13) && !r.IsDBNull(19))
                {
                    obj["progress"] = new JsonObject
                    {
                        ["chapterUrl"] = r.GetString(13),
                        ["chapterTitle"] = r.GetString(14),
                        ["chapterIndex"] = r.GetInt32(15),
                        ["blockIndex"] = r.GetInt32(16),
                        ["utf16Offset"] = r.GetInt32(17),
                        ["ratio"] = r.GetDouble(18),
                        ["readAtMs"] = r.GetInt64(19)
                    };
                }
                else
                {
                    obj["progress"] = null;
                }
                var vars = TypedValueNodes.ReadObject(db, "novel_book_variables", [("book_id", bookId)]);
                obj["variables"] = vars is null ? null : JsonNode.Parse(StorageValueJson.ToJsonString(vars));
                return JsonSerializer.SerializeToElement(obj);
            }, out var result, ("$id", bookId)))
            return null;
        return result;
    }

    // Section 3 #11: novel_settings
    private static JsonElement ProjectNovelSettings(DatabaseSession db)
    {
        var obj = new JsonObject();
        if (db.TryQuerySingle("""
            SELECT mode,font_size,font_weight,font_family,line_spacing,paragraph_spacing,margin,content_width,
                   conversion,theme,foreground,background,background_image_blob,auto_speed
            FROM novel_reading_settings WHERE singleton=1
            """, r =>
            {
                var app = new JsonObject
                {
                    ["mode"] = r.GetString(0),
                    ["fontSize"] = r.GetDouble(1),
                    ["fontWeight"] = r.GetInt64(2),
                    ["fontFamily"] = r.GetString(3),
                    ["lineSpacing"] = r.GetDouble(4),
                    ["paragraphSpacing"] = r.GetDouble(5),
                    ["margin"] = r.GetDouble(6),
                    ["contentWidth"] = r.GetDouble(7),
                    ["conversion"] = r.GetString(8),
                    ["theme"] = r.GetInt32(9),
                    ["foreground"] = r.GetString(10),
                    ["background"] = r.GetString(11),
                    ["autoSpeed"] = r.GetDouble(13)
                };
                if (!r.IsDBNull(12)) app["backgroundImageBase64"] = Convert.ToBase64String(r.GetFieldValue<byte[]>(12));
                return app;
            }, out var appearance))
            obj["reading"] = appearance;

        var rulesArr = new JsonArray();
        foreach (var r in db.Query("""
            SELECT rule_id,name,rule_group,pattern,replacement,is_regex,is_enabled,scope_title,scope_content,scope,exclude_scope,sort_order,timeout_ms
            FROM novel_rules ORDER BY sort_order,position,rule_id
            """, row => new JsonObject
            {
                ["id"] = row.GetString(0), ["name"] = row.GetString(1), ["group"] = row.GetString(2),
                ["pattern"] = row.GetString(3), ["replacement"] = row.GetString(4),
                ["isRegex"] = row.GetBool(5), ["isEnabled"] = row.GetBool(6),
                ["scopeTitle"] = row.GetBool(7), ["scopeContent"] = row.GetBool(8),
                ["scope"] = row.GetString(9), ["excludeScope"] = row.GetString(10),
                ["order"] = row.GetInt64(11), ["timeoutMs"] = row.GetInt32(12)
            }))
            rulesArr.Add(r);
        obj["rules"] = rulesArr;
        return JsonSerializer.SerializeToElement(obj);
    }

    // Section 3 #4: novel_sources
    private static JsonObject? ProjectNovelSourceObject(DatabaseSession db, string installationId)
    {
        if (!db.TryQuerySingle("""
            SELECT installation_id,revision,name,source_url,source_group,sort_order,enabled,enabled_explore,enabled_search,protocol
            FROM novel_sources WHERE installation_id=$id
            """, r =>
            {
                var def = TypedValueNodes.ReadObject(db, "novel_source_definition_nodes", [("installation_id", installationId)]);
                return new JsonObject
                {
                    ["installationId"] = r.GetString(0),
                    ["revision"] = r.GetInt64(1),
                    ["name"] = r.GetString(2),
                    ["sourceUrl"] = r.GetString(3),
                    ["group"] = r.GetString(4),
                    ["order"] = r.GetDouble(5),
                    ["enabled"] = r.GetBool(6),
                    ["enabledExplore"] = r.GetBool(7),
                    ["enabledSearch"] = r.GetBool(8),
                    ["protocolName"] = r.GetString(9),
                    ["definition"] = def is null ? "{}" : StorageValueJson.ToJsonString(def)
                };
            }, out var obj, ("$id", installationId)))
            return null;
        return obj;
    }

    private static JsonElement? ProjectNovelSource(DatabaseSession db, string installationId) =>
        ProjectNovelSourceObject(db, installationId) is { } obj ? JsonSerializer.SerializeToElement(obj) : null;

    private static JsonElement ProjectSharedNovelSources(DatabaseSession db)
    {
        var itemsArr = new JsonArray();
        foreach (var id in db.Query("SELECT installation_id FROM novel_sources ORDER BY position, installation_id", r => r.GetString(0)))
        {
            if (ProjectNovelSourceObject(db, id) is { } item)
                itemsArr.Add(item);
        }
        return JsonSerializer.SerializeToElement(new JsonObject { ["items"] = itemsArr });
    }

    private async Task<IReadOnlyList<SyncPushEventInput>> CollectAllLocalRecordsAsync(CancellationToken token)
    {
        var list = new List<SyncPushEventInput>();
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var p = profile;
        bool isServer = p?.Mode == "server";

        await dataStorage.ReadSnapshotAsync(db =>
        {
            foreach (var id in db.Query("SELECT target_id FROM film_favorites", r => r.GetString(0)))
                if (ProjectFilmFavorite(db, id) is { } fav)
                    list.Add(new SyncPushEventInput("film_favorite", id, "upsert", fav, nowMs));

            list.Add(new SyncPushEventInput("film_preferences", "singleton", "upsert", ProjectFilmPreferences(db), nowMs));

            if (!isServer)
            {
                list.Add(new SyncPushEventInput("film_scraper", "singleton", "upsert", ProjectFilmScraper(db), nowMs));
                foreach (var id in db.Query("SELECT installation_id FROM cat_scripts WHERE source_type='network'", r => r.GetString(0)))
                    if (ProjectFilmCatSource(db, id) is { } cat)
                        list.Add(new SyncPushEventInput("film_cat_sources", id, "upsert", cat, nowMs));
            }

            // #13: NEVER rely on IsServerStandardUser (which is false while enabled==false)!
            // Personal film_pan_accounts applies ONLY to single mode or server standard users (serverRole == "user").
            if (!isServer || p?.ServerRole == "user")
            {
                foreach (var prov in db.Query("SELECT provider FROM pan_accounts WHERE account_revision>0", r => r.GetString(0)))
                    if (ProjectPanAccount(db, prov) is { } pan)
                        list.Add(new SyncPushEventInput("film_pan_accounts", prov, "upsert", pan, nowMs));
            }

            list.Add(new SyncPushEventInput("music_settings", "singleton", "upsert", ProjectMusicSettings(db), nowMs));
            foreach (var plat in db.Query("SELECT platform FROM music_accounts WHERE cookie IS NOT NULL", r => r.GetString(0)))
                if (ProjectMusicAccount(db, plat) is { } acc)
                    list.Add(new SyncPushEventInput("music_accounts", plat, "upsert", acc, nowMs));

            if (!isServer || p?.MusicSyncMode == "shared")
            {
                foreach (var id in db.Query("SELECT installation_id FROM music_script_installations WHERE origin_kind='network' ORDER BY position, installation_id", r => r.GetString(0)))
                    if (ProjectMusicSource(db, id) is { } ms)
                        list.Add(new SyncPushEventInput("music_sources", id, "upsert", ms, nowMs));
            }

            foreach (var id in db.Query("SELECT book_id FROM novel_books", r => r.GetString(0)))
                if (ProjectNovelBook(db, id) is { } book)
                    list.Add(new SyncPushEventInput("novel_book", id, "upsert", book, nowMs));

            list.Add(new SyncPushEventInput("novel_settings", "singleton", "upsert", ProjectNovelSettings(db), nowMs));

            if (!isServer || p?.NovelFollowServer == false)
            {
                foreach (var id in db.Query("SELECT installation_id FROM novel_sources", r => r.GetString(0)))
                    if (ProjectNovelSource(db, id) is { } ns)
                        list.Add(new SyncPushEventInput("novel_sources", id, "upsert", ns, nowMs));
            }

            return true;
        }, token).ConfigureAwait(false);

        foreach (var (cid, payload) in await music.Application.Collections.ExportAllForSyncAsync(token).ConfigureAwait(false))
            list.Add(new SyncPushEventInput("music_collection", cid, "upsert", payload, nowMs));

        return list;
    }

    // -------------------------------------------------------------------------
    // Remote Apply Dispatch (isApplyingRemote + #15 forceOverwrite + #20 ordering + sync.pull.ack)
    // -------------------------------------------------------------------------

    private static int DomainApplyPriority(string domain) => domain switch
    {
        // #20: guarantee music_collection runs BEFORE music_settings so local song_ids exist for sourceExclusions!
        "music_collection" => 0,
        "music_settings" => 2,
        _ => 1
    };

    private async Task ApplyRejectedNativeSnapshotsAsync(SyncRejectedSnapshot[] rejected, CancellationToken token)
    {
        var p = profile;
        await SyncOutboxHelper.RunApplyingRemoteAsync(async () =>
        {
            bool catSourcesTouched = false;
            bool musicSourcesTouched = false;
            foreach (var item in rejected.OrderBy(r => DomainApplyPriority(r.Domain)))
            {
                if (p is not null && !ShouldAcceptPersonalDomain(p, item.Domain)) continue;
                if (item.Domain == "film_cat_sources") catSourcesTouched = true;
                if (item.Domain == "music_sources") musicSourcesTouched = true;
                await ApplySingleNativeItemAsync(item.Domain, item.EntityKey, item.Payload, item.Deleted, item.MaxSeqIncluded, forceOverwrite: false, token).ConfigureAwait(false);
            }
            if (catSourcesTouched)
                await film.ReconcileCatSourcesAfterSyncAsync(token).ConfigureAwait(false);
            if (musicSourcesTouched)
                await music.RefreshSourcesAfterSyncAsync(token).ConfigureAwait(false);
        }).ConfigureAwait(false);
    }

    private async Task ApplyRemoteBundleAsync(
        SyncPendingNativeApply? nativeApply,
        SyncPendingSharedApply[]? sharedApply,
        Dictionary<string, string>? sharedCursors,
        SyncSharedMusicCookiesResult? sharedCookies,
        bool forceOverwrite,
        bool deferAck,
        CancellationToken token)
    {
        if (sharedCookies is not null)
            UpdateSharedVipPool(sharedCookies);

        bool hasNativeWork = nativeApply is not null &&
            ((nativeApply.Records is { Length: > 0 }) || (nativeApply.Events is { Length: > 0 }) || nativeApply.FullReplace);
        bool hasSharedWork = sharedApply is { Length: > 0 };
        var p = profile;
        bool respectDirty = !forceOverwrite;

        if (hasNativeWork || hasSharedWork)
        {
            await SyncOutboxHelper.RunApplyingRemoteAsync(async () =>
            {
                if (nativeApply is not null)
                {
                    var keepFavorites = new HashSet<string>(StringComparer.Ordinal);
                    var keepCollections = new HashSet<string>(StringComparer.Ordinal);
                    var keepAccounts = new HashSet<string>(StringComparer.Ordinal);
                    var keepBooks = new HashSet<string>(StringComparer.Ordinal);
                    var keepCatSources = new HashSet<string>(StringComparer.Ordinal);
                    var keepPanAccounts = new HashSet<string>(StringComparer.Ordinal);
                    var keepMusicSources = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                    var keepNovelSources = new HashSet<string>(StringComparer.Ordinal);
                    bool catSourcesTouched = false;
                    bool musicSourcesTouched = false;

                    if (nativeApply.Records is { Length: > 0 } records)
                    {
                        foreach (var rec in records.OrderBy(r => DomainApplyPriority(r.Domain)))
                        {
                            if (p is not null && !ShouldAcceptPersonalDomain(p, rec.Domain)) continue;
                            if (!rec.Deleted)
                            {
                                switch (rec.Domain)
                                {
                                    case "film_favorite": keepFavorites.Add(rec.EntityKey); break;
                                    case "music_collection": keepCollections.Add(rec.EntityKey); break;
                                    case "music_accounts": keepAccounts.Add(rec.EntityKey); break;
                                    case "novel_book": keepBooks.Add(rec.EntityKey); break;
                                    case "film_cat_sources": keepCatSources.Add(rec.EntityKey); break;
                                    case "film_pan_accounts": keepPanAccounts.Add(rec.EntityKey); break;
                                    case "music_sources": keepMusicSources.Add(rec.EntityKey); break;
                                    case "novel_sources": keepNovelSources.Add(rec.EntityKey); break;
                                }
                            }
                            if (rec.Domain == "film_cat_sources") catSourcesTouched = true;
                            if (rec.Domain == "music_sources") musicSourcesTouched = true;
                            await ApplySingleNativeItemAsync(rec.Domain, rec.EntityKey, rec.Payload, rec.Deleted, afterSeq: 0, forceOverwrite, token).ConfigureAwait(false);
                        }
                    }

                    // R3-06 + #15: FullReplace runs even when Records is empty, respecting dirty keys unless forceOverwrite!
                    if (nativeApply.FullReplace)
                    {
                        await film.Library.PruneMissingRemoteFavoritesAsync(keepFavorites, respectDirty, token).ConfigureAwait(false);
                        await music.Application.Collections.PruneMissingRemoteCollectionsAsync(keepCollections, respectDirty, token).ConfigureAwait(false);
                        await music.Application.Accounts.PruneMissingRemoteAccountsAsync(keepAccounts, respectDirty, token).ConfigureAwait(false);
                        await novel.Library.PruneMissingRemoteBooksAsync(keepBooks, respectDirty, token).ConfigureAwait(false);

                        if (p is null || ShouldAcceptPersonalDomain(p, "film_cat_sources"))
                        {
                            await film.Sources.PruneMissingRemoteCatScriptsAsync(keepCatSources, respectDirty, token).ConfigureAwait(false);
                            catSourcesTouched = true;
                        }
                        if (p is null || ShouldAcceptPersonalDomain(p, "film_pan_accounts"))
                            await PruneMissingRemotePanAccountsAsync(keepPanAccounts, respectDirty, token).ConfigureAwait(false);
                        if (p is null || ShouldAcceptPersonalDomain(p, "music_sources"))
                        {
                            await music.Application.Scripts.PruneMissingRemoteNetworkScriptsAsync(keepMusicSources, respectDirty, token).ConfigureAwait(false);
                            musicSourcesTouched = true;
                        }
                        if (p is null || ShouldAcceptPersonalDomain(p, "novel_sources"))
                            await novel.Sources.PruneMissingRemoteSourcesAsync(keepNovelSources, respectDirty, token).ConfigureAwait(false);
                    }

                    if (nativeApply.Events is { Length: > 0 } events)
                    {
                        foreach (var ev in events.OrderBy(e => DomainApplyPriority(e.Domain)))
                        {
                            if (p is not null && !ShouldAcceptPersonalDomain(p, ev.Domain)) continue;
                            if (ev.Domain == "film_cat_sources") catSourcesTouched = true;
                            if (ev.Domain == "music_sources") musicSourcesTouched = true;
                            await ApplySingleNativeItemAsync(ev.Domain, ev.EntityKey, ev.Payload, ev.Op == "delete", afterSeq: 0, forceOverwrite, token).ConfigureAwait(false);
                        }
                    }

                    if (catSourcesTouched)
                        await film.ReconcileCatSourcesAfterSyncAsync(token).ConfigureAwait(false);
                    if (musicSourcesTouched)
                        await music.RefreshSourcesAfterSyncAsync(token).ConfigureAwait(false);
                }

                if (sharedApply is { Length: > 0 } sharedList)
                {
                    foreach (var item in sharedList)
                        await ApplySingleSharedConfigAsync(item, forceOverwrite, token).ConfigureAwait(false);
                }
            }).ConfigureAwait(false);
        }

        if (deferAck) return;

        // G1R2-O3-2 + #5: include ResetPeerCursors in needsAck & forward to pull.ack!
        bool needsAck = (nativeApply?.NextSeq is not null) ||
                        (nativeApply?.SnapshotBaseSeq is not null) ||
                        (nativeApply?.NextPeerCursors is { Count: > 0 }) ||
                        (nativeApply?.NextReplaceEpoch is not null) ||
                        (nativeApply?.ResetPeerCursors == true) ||
                        (sharedCursors is { Count: > 0 });
        if (needsAck)
        {
            long? ackSeq = nativeApply?.NextSeq ?? nativeApply?.SnapshotBaseSeq;
            await client.AckPullAsync(new SyncPullAckRequest(
                ackSeq,
                nativeApply?.NextPeerCursors,
                nativeApply?.NextReplaceEpoch,
                sharedCursors,
                ResetPeerCursors: nativeApply?.ResetPeerCursors == true,
                FinalizeInitial: false), token).ConfigureAwait(false);
        }
    }

    private async Task PruneMissingRemotePanAccountsAsync(IReadOnlySet<string> keepProviders, bool respectDirty, CancellationToken token)
    {
        var clearObj = new JsonObject();
        foreach (string prov in new[] { "baidu", "quark", "uc", "tianyi", "yidong" })
        {
            if (!keepProviders.Contains(prov))
                clearObj[prov] = null;
        }
        if (clearObj.Count == 0) return;
        var block = JsonSerializer.SerializeToElement(new JsonObject { ["accounts"] = clearObj });
        await panAccounts.ImportTransferJsonAsync(block, token, skipIfDirtyAfterSeq: respectDirty ? 0L : null).ConfigureAwait(false);
    }

    private async Task ApplySingleNativeItemAsync(string domain, string entityKey, JsonElement? payload, bool deleted, long afterSeq, bool forceOverwrite, CancellationToken token)
    {
        switch (domain)
        {
            case "film_favorite":
                await film.Library.ApplyRemoteFavoriteAsync(entityKey, payload, deleted, afterSeq, forceOverwrite, token).ConfigureAwait(false);
                break;

            case "film_preferences":
                if (!deleted && payload is { ValueKind: JsonValueKind.Object } filmPrefEl)
                    await ApplyFilmPreferencesAsync(filmPrefEl, afterSeq, forceOverwrite, token).ConfigureAwait(false);
                break;

            case "film_scraper":
                if (!deleted && payload is { ValueKind: JsonValueKind.Object } scraperEl)
                    await ApplyFilmScraperAsync(scraperEl, afterSeq, forceOverwrite, token).ConfigureAwait(false);
                break;

            case "film_cat_sources":
                await film.Sources.ApplyRemoteCatScriptAsync(entityKey, payload, deleted, afterSeq, forceOverwrite, token).ConfigureAwait(false);
                break;

            case "film_pan_accounts":
                if (deleted || payload is not { ValueKind: JsonValueKind.Object } panObj)
                {
                    var clearBlock = JsonSerializer.SerializeToElement(new JsonObject { ["accounts"] = new JsonObject { [entityKey] = null } });
                    await panAccounts.ImportTransferJsonAsync(clearBlock, token, skipIfDirtyAfterSeq: forceOverwrite ? null : afterSeq).ConfigureAwait(false);
                }
                else
                {
                    var credsNode = panObj.TryGetProperty("credentials", out var cr) ? JsonNode.Parse(cr.GetRawText()) : JsonNode.Parse(panObj.GetRawText());
                    var importBlock = JsonSerializer.SerializeToElement(new JsonObject { ["accounts"] = new JsonObject { [entityKey] = credsNode } });
                    await panAccounts.ImportTransferJsonAsync(importBlock, token, skipIfDirtyAfterSeq: forceOverwrite ? null : afterSeq).ConfigureAwait(false);
                }
                break;

            case "music_collection":
                await music.Application.Collections.ApplyRemoteCollectionAsync(entityKey, payload, deleted, afterSeq, forceOverwrite, token).ConfigureAwait(false);
                break;

            case "music_settings":
                if (!deleted && payload is { ValueKind: JsonValueKind.Object } musicSettingsEl)
                    await ApplyMusicSettingsAsync(musicSettingsEl, afterSeq, forceOverwrite, token).ConfigureAwait(false);
                break;

            case "music_sources":
                await music.Application.Scripts.ApplyRemoteSyncItemAsync(entityKey, payload, deleted, afterSeq, forceOverwrite, token).ConfigureAwait(false);
                break;

            case "music_accounts":
                if (deleted || payload is not { ValueKind: JsonValueKind.Object } accEl)
                {
                    await music.Application.Accounts.ApplyRemoteAccountAsync(entityKey, null, null, null, null, false, afterSeq, forceOverwrite, token).ConfigureAwait(false);
                }
                else
                {
                    string? cookie = accEl.TryGetProperty("cookie", out var cp) && cp.ValueKind == JsonValueKind.String ? cp.GetString() : null;
                    string? uid = accEl.TryGetProperty("userId", out var up) && up.ValueKind == JsonValueKind.String ? up.GetString() : null;
                    string? name = accEl.TryGetProperty("displayName", out var np) && np.ValueKind == JsonValueKind.String ? np.GetString() : "";
                    string? avatar = accEl.TryGetProperty("avatar", out var ap) && ap.ValueKind == JsonValueKind.String ? ap.GetString() : null;
                    bool shareEnabled = accEl.TryGetProperty("shareEnabled", out var sp) && sp.ValueKind == JsonValueKind.True;
                    await music.Application.Accounts.ApplyRemoteAccountAsync(entityKey, cookie, uid, name, avatar, shareEnabled, afterSeq, forceOverwrite, token).ConfigureAwait(false);
                }
                break;

            case "novel_book":
                await novel.Library.ApplyRemoteBookAsync(entityKey, payload, deleted, afterSeq, forceOverwrite, token).ConfigureAwait(false);
                break;

            case "novel_settings":
                if (!deleted && payload is { ValueKind: JsonValueKind.Object } novelSettingsEl)
                    await ApplyNovelSettingsAsync(novelSettingsEl, afterSeq, forceOverwrite, token).ConfigureAwait(false);
                break;

            case "novel_sources":
                await novel.Sources.ApplyRemoteSourceAsync(entityKey, payload, deleted, afterSeq, forceOverwrite, token).ConfigureAwait(false);
                break;
        }
    }

    // #15: in-transaction dirty check for film_scraper (tmdb_settings + douban_settings)
    private async Task ApplyFilmScraperAsync(JsonElement obj, long afterSeq, bool forceOverwrite, CancellationToken token)
    {
        bool applied = await dataStorage.WriteAsync(db =>
        {
            if (!forceOverwrite && SyncOutboxHelper.HasNewerOutboxInTransaction(db, "film_scraper", "singleton", afterSeq))
                return false;

            bool mutated = false;
            if (obj.TryGetProperty("tmdb", out var tmdb) && tmdb.ValueKind == JsonValueKind.Object)
            {
                string Str(string k, string fb) => tmdb.TryGetProperty(k, out var el) && el.ValueKind == JsonValueKind.String ? el.GetString()! : fb;
                bool incAdult = tmdb.TryGetProperty("includeAdult", out var ia) && ia.ValueKind == JsonValueKind.True;
                db.Execute("""
                    INSERT INTO tmdb_settings(singleton,api_base,image_base,api_key,access_token,language,region,include_adult,row_revision)
                    VALUES(1,$ab,$ib,$ak,$at,$lang,$reg,$ia,1)
                    ON CONFLICT(singleton) DO UPDATE SET
                        api_base=excluded.api_base,image_base=excluded.image_base,api_key=excluded.api_key,
                        access_token=excluded.access_token,language=excluded.language,region=excluded.region,
                        include_adult=excluded.include_adult,row_revision=tmdb_settings.row_revision+1
                    """,
                    ("$ab", Str("apiBase", "https://api.themoviedb.org/3")),
                    ("$ib", Str("imageBase", "https://image.tmdb.org")),
                    ("$ak", Str("apiKey", "")),
                    ("$at", Str("accessToken", "")),
                    ("$lang", Str("language", "zh-CN")),
                    ("$reg", Str("region", "CN")),
                    ("$ia", incAdult));
                db.BumpRevision("tmdb");
                mutated = true;
            }
            if (obj.TryGetProperty("douban", out var douban) && douban.ValueKind == JsonValueKind.Object)
            {
                string Str(string k, string fb) => douban.TryGetProperty(k, out var el) && el.ValueKind == JsonValueKind.String ? el.GetString()! : fb;
                db.Execute("""
                    INSERT INTO douban_settings(singleton,api_base,search_base,image_base,api_proxy,image_proxy,cookie,row_revision)
                    VALUES(1,$ab,$sb,$ib,$ap,$ip,$ck,1)
                    ON CONFLICT(singleton) DO UPDATE SET
                        api_base=excluded.api_base,search_base=excluded.search_base,image_base=excluded.image_base,
                        api_proxy=excluded.api_proxy,image_proxy=excluded.image_proxy,cookie=excluded.cookie,
                        row_revision=douban_settings.row_revision+1
                    """,
                    ("$ab", Str("apiBase", "https://m.douban.com")),
                    ("$sb", Str("searchBase", "https://search.douban.com")),
                    ("$ib", Str("imageBase", "https://img3.doubanio.com")),
                    ("$ap", Str("apiProxy", "")),
                    ("$ip", Str("imageProxy", "")),
                    ("$ck", Str("cookie", "")));
                db.BumpRevision("douban");
                mutated = true;
            }
            return mutated;
        }, token).ConfigureAwait(false);

        if (applied)
            await film.RefreshSettingsAfterImportAsync().ConfigureAwait(false);
    }

    // Section 3 #8: atomic in-tx apply of film_preferences
    private async Task ApplyFilmPreferencesAsync(JsonElement obj, long afterSeq, bool forceOverwrite, CancellationToken token)
    {
        bool applied = await dataStorage.WriteAsync(db =>
        {
            if (!forceOverwrite && SyncOutboxHelper.HasNewerOutboxInTransaction(db, "film_preferences", "singleton", afterSeq))
                return false;

            bool iosAuto = obj.TryGetProperty("iosAutoPrepare", out var ia) && ia.ValueKind == JsonValueKind.True;
            string metaProv = obj.TryGetProperty("metadataViewProvider", out var mp) && mp.ValueKind == JsonValueKind.String && mp.GetString() == "douban" ? "douban" : "tmdb";
            bool historyFastStart = obj.TryGetProperty("historyFastStart", out var hfs) && hfs.ValueKind == JsonValueKind.True;
            db.Execute("""
                INSERT INTO film_preferences(singleton,ios_auto_prepare,metadata_view_provider,history_fast_start)
                VALUES(1,$ios,$prov,$fastStart)
                ON CONFLICT(singleton) DO UPDATE SET ios_auto_prepare=excluded.ios_auto_prepare,metadata_view_provider=excluded.metadata_view_provider,history_fast_start=excluded.history_fast_start
                """, ("$ios", iosAuto), ("$prov", metaProv), ("$fastStart", historyFastStart));

            foreach (string listKind in new[] { "ruleOrder", "panOrder", "keywords", "siteCleanKeywords" })
            {
                if (!obj.TryGetProperty(listKind, out var listEl) || listEl.ValueKind != JsonValueKind.Array) continue;
                db.Execute("DELETE FROM film_preference_items WHERE list_kind=$k", ("$k", listKind));
                int pos = 0;
                foreach (var v in listEl.EnumerateArray())
                {
                    if (v.ValueKind != JsonValueKind.String || v.GetString() is not { } s) continue;
                    db.Execute("INSERT INTO film_preference_items(list_kind,position,item_value) VALUES($k,$p,$v)",
                        ("$k", listKind), ("$p", pos++), ("$v", s));
                }
            }
            db.BumpRevision("film.preferences");

            if (obj.TryGetProperty("danmaku", out var dk) && dk.ValueKind == JsonValueKind.Object)
            {
                bool en = !dk.TryGetProperty("enabled", out var pEn) || pEn.ValueKind != JsonValueKind.False;
                int area = dk.TryGetProperty("displayArea", out var pArea) && pArea.TryGetInt32(out int av) ? av : 50;
                int op = dk.TryGetProperty("opacity", out var pOp) && pOp.TryGetInt32(out int ov) ? ov : 80;
                int fs = dk.TryGetProperty("fontScale", out var pFs) && pFs.TryGetInt32(out int fv) ? fv : 100;
                bool bf = dk.TryGetProperty("blockFixed", out var pBf) && pBf.ValueKind == JsonValueKind.True;
                bool bs = dk.TryGetProperty("blockScroll", out var pBs) && pBs.ValueKind == JsonValueKind.True;
                bool bc = dk.TryGetProperty("blockColor", out var pBc) && pBc.ValueKind == JsonValueKind.True;
                bool ba = dk.TryGetProperty("blockAdvanced", out var pBa) && pBa.ValueKind == JsonValueKind.True;
                bool br = dk.TryGetProperty("blockRepeatCount", out var pBr) && pBr.ValueKind == JsonValueKind.True;
                db.Execute("""
                    INSERT INTO film_danmaku_settings(singleton,enabled,display_area,opacity,font_scale,block_fixed,block_scroll,block_color,block_advanced,block_repeat_count)
                    VALUES(1,$en,$area,$op,$fs,$bf,$bs,$bc,$ba,$br)
                    ON CONFLICT(singleton) DO UPDATE SET
                        enabled=excluded.enabled,display_area=excluded.display_area,opacity=excluded.opacity,font_scale=excluded.font_scale,
                        block_fixed=excluded.block_fixed,block_scroll=excluded.block_scroll,block_color=excluded.block_color,
                        block_advanced=excluded.block_advanced,block_repeat_count=excluded.block_repeat_count
                    """, ("$en", en), ("$area", area), ("$op", op), ("$fs", fs), ("$bf", bf), ("$bs", bs), ("$bc", bc), ("$ba", ba), ("$br", br));
            }

            if (obj.TryGetProperty("ruleGroups", out var rg) && rg.ValueKind == JsonValueKind.Object)
            {
                db.Execute("DELETE FROM film_rules");
                db.Execute("DELETE FROM film_rule_groups");
                foreach (var prop in rg.EnumerateObject())
                {
                    if (prop.Value.ValueKind != JsonValueKind.Object) continue;
                    bool ovr = prop.Value.TryGetProperty("overridden", out var ovEl) && ovEl.ValueKind == JsonValueKind.True;
                    db.Execute("INSERT INTO film_rule_groups(group_name,overridden,row_revision) VALUES($g,$o,1)", ("$g", prop.Name), ("$o", ovr));
                    if (prop.Value.TryGetProperty("rules", out var rulesEl) && rulesEl.ValueKind == JsonValueKind.Array)
                    {
                        int pos = 0;
                        foreach (var r in rulesEl.EnumerateArray())
                        {
                            if (r.ValueKind != JsonValueKind.Object || !r.TryGetProperty("pattern", out var patEl) || patEl.ValueKind != JsonValueKind.String) continue;
                            string? rep = r.TryGetProperty("replacement", out var repEl) && repEl.ValueKind == JsonValueKind.String ? repEl.GetString() : null;
                            string? flg = r.TryGetProperty("flags", out var flgEl) && flgEl.ValueKind == JsonValueKind.String ? flgEl.GetString() : null;
                            db.Execute("INSERT INTO film_rules(group_name,position,pattern,replacement,flags) VALUES($g,$p,$pat,$rep,$flg)",
                                ("$g", prop.Name), ("$p", pos++), ("$pat", patEl.GetString()!), ("$rep", rep), ("$flg", flg));
                        }
                    }
                }
                db.BumpRevision("film.rules");
            }

            if (obj.TryGetProperty("manualMatches", out var mm) && mm.ValueKind == JsonValueKind.Array)
            {
                db.Execute("DELETE FROM film_manual_matches");
                int idx = 0;
                foreach (var m in mm.EnumerateArray())
                {
                    if (m.ValueKind != JsonValueKind.Object) continue;
                    string? mid = m.TryGetProperty("matchId", out var pMid) && pMid.ValueKind == JsonValueKind.String ? pMid.GetString() : null;
                    string? tid = m.TryGetProperty("targetId", out var pTid) && pTid.ValueKind == JsonValueKind.String ? pTid.GetString() : null;
                    if (string.IsNullOrEmpty(mid) || string.IsNullOrEmpty(tid)) continue;
                    int pos = m.TryGetProperty("positionOrder", out var pPos) && pPos.TryGetInt32(out int pv) ? pv : idx;
                    idx++;
                    string? OptS(string k) => m.TryGetProperty(k, out var el) && el.ValueKind == JsonValueKind.String ? el.GetString() : null;
                    int? season = m.TryGetProperty("seasonHint", out var pSh) && pSh.TryGetInt32(out int sv) ? sv : null;
                    bool en = !m.TryGetProperty("enabled", out var pEn) || pEn.ValueKind != JsonValueKind.False;
                    bool ad = m.TryGetProperty("autoDisable", out var pAd) && pAd.ValueKind == JsonValueKind.True;
                    int fc = m.TryGetProperty("failureCount", out var pFc) && pFc.TryGetInt32(out int fcv) ? fcv : 0;
                    db.Execute("""
                        INSERT INTO film_manual_matches(
                            match_id,position_order,target_id,match_kind,title,name,source_key,detail_id_kind,detail_id_text,
                            provider,share_url,share_password,season_hint,enabled,auto_disable,failure_count)
                        VALUES($mid,$pos,$tid,$mk,$title,$name,$sk,$dik,$dit,$prov,$surl,$spwd,$sh,$en,$ad,$fc)
                        """,
                        ("$mid", mid), ("$pos", pos), ("$tid", tid), ("$mk", OptS("matchKind")),
                        ("$title", OptS("title")), ("$name", OptS("name")), ("$sk", OptS("sourceKey")),
                        ("$dik", OptS("detailIdKind")), ("$dit", OptS("detailIdText")),
                        ("$prov", OptS("provider")), ("$surl", OptS("shareUrl")), ("$spwd", OptS("sharePassword")),
                        ("$sh", season), ("$en", en), ("$ad", ad), ("$fc", fc));
                }
            }

            if (obj.TryGetProperty("blockedSources", out var bsEl) && bsEl.ValueKind == JsonValueKind.Array)
            {
                db.Execute("DELETE FROM film_blocked_sources");
                int idx = 0;
                foreach (var b in bsEl.EnumerateArray())
                {
                    if (b.ValueKind != JsonValueKind.Object) continue;
                    string? bid = b.TryGetProperty("blockId", out var pBid) && pBid.ValueKind == JsonValueKind.String ? pBid.GetString() : null;
                    string? tid = b.TryGetProperty("targetId", out var pTid) && pTid.ValueKind == JsonValueKind.String ? pTid.GetString() : null;
                    string? sk = b.TryGetProperty("sourceKey", out var pSk) && pSk.ValueKind == JsonValueKind.String ? pSk.GetString() : null;
                    string? dik = b.TryGetProperty("detailIdKind", out var pDik) && pDik.ValueKind == JsonValueKind.String ? pDik.GetString() : null;
                    string? dit = b.TryGetProperty("detailIdText", out var pDit) && pDit.ValueKind == JsonValueKind.String ? pDit.GetString() : null;
                    if (string.IsNullOrEmpty(bid) || string.IsNullOrEmpty(tid) || string.IsNullOrEmpty(sk) || string.IsNullOrEmpty(dik) || string.IsNullOrEmpty(dit))
                        continue;
                    int pos = b.TryGetProperty("positionOrder", out var pPos) && pPos.TryGetInt32(out int pv) ? pv : idx;
                    idx++;
                    string? lik = b.TryGetProperty("lineIdKind", out var pLik) && pLik.ValueKind == JsonValueKind.String ? pLik.GetString() : null;
                    string? lit = b.TryGetProperty("lineIdText", out var pLit) && pLit.ValueKind == JsonValueKind.String ? pLit.GetString() : null;
                    db.Execute("""
                        INSERT INTO film_blocked_sources(block_id,position_order,target_id,source_key,detail_id_kind,detail_id_text,line_id_kind,line_id_text)
                        VALUES($bid,$pos,$tid,$sk,$dik,$dit,$lik,$lit)
                        """, ("$bid", bid), ("$pos", pos), ("$tid", tid), ("$sk", sk), ("$dik", dik), ("$dit", dit), ("$lik", lik), ("$lit", lit));
                }
            }

            return true;
        }, token).ConfigureAwait(false);

        if (applied)
            await film.RefreshSettingsAfterImportAsync().ConfigureAwait(false);
    }

    // Section 3 #9 + #19 + #20: atomic in-tx apply of music_settings (with songSourceKeys[] resolution!)
    private async Task ApplyMusicSettingsAsync(JsonElement obj, long afterSeq, bool forceOverwrite, CancellationToken token)
    {
        bool applied = await dataStorage.WriteAsync(db =>
        {
            if (!forceOverwrite && SyncOutboxHelper.HasNewerOutboxInTransaction(db, "music_settings", "singleton", afterSeq))
                return false;

            if (obj.TryGetProperty("catalogSource", out var cs) && cs.ValueKind == JsonValueKind.String && cs.GetString() is { Length: > 0 } catPlat)
            {
                long nextRev = (db.Scalar<long?>("SELECT revision FROM music_catalog_source WHERE scope='local'") ?? 0) + 1;
                db.Execute("""
                    INSERT INTO music_catalog_source(scope,revision,platform) VALUES('local',$rev,$plat)
                    ON CONFLICT(scope) DO UPDATE SET revision=excluded.revision,platform=excluded.platform
                    """, ("$rev", nextRev), ("$plat", catPlat));
            }

            if (obj.TryGetProperty("appearance", out var app) && app.ValueKind == JsonValueKind.Object)
            {
                long nextRev = (db.Scalar<long?>("SELECT revision FROM music_appearance WHERE scope='local'") ?? 0) + 1;
                string pv = app.TryGetProperty("playlistView", out var pPv) && pPv.ValueKind == JsonValueKind.String ? pPv.GetString()! : "list";
                string pt = app.TryGetProperty("playerTheme", out var pPt) && pPt.ValueKind == JsonValueKind.String ? pPt.GetString()! : "vinyl";
                string cm = app.TryGetProperty("colorMode", out var pCm) && pCm.ValueKind == JsonValueKind.String ? pCm.GetString()! : "system";
                string cp = app.TryGetProperty("colorPalette", out var pCp) && pCp.ValueKind == JsonValueKind.String ? pCp.GetString()! : "default";
                db.Execute("""
                    INSERT INTO music_appearance(scope,revision,playlist_view,player_theme,color_mode,color_palette)
                    VALUES('local',$rev,$pv,$pt,$cm,$cp)
                    ON CONFLICT(scope) DO UPDATE SET
                        revision=excluded.revision,playlist_view=excluded.playlist_view,
                        player_theme=excluded.player_theme,color_mode=excluded.color_mode,color_palette=excluded.color_palette
                    """, ("$rev", nextRev), ("$pv", pv), ("$pt", pt), ("$cm", cm), ("$cp", cp));
            }

            if (obj.TryGetProperty("playback", out var pb) && pb.ValueKind == JsonValueKind.Object)
            {
                long nextRev = (db.Scalar<long?>("SELECT revision FROM music_playback_settings WHERE scope='local'") ?? 0) + 1;
                long mode = pb.TryGetProperty("mode", out var pMode) && pMode.TryGetInt64(out long mv) && mv is >= 1 and <= 3 ? mv : 1;
                bool lyrEn = !pb.TryGetProperty("lyricsEnabled", out var pLe) || pLe.ValueKind != JsonValueKind.False;
                bool sMain = !pb.TryGetProperty("showMainLyric", out var pSm) || pSm.ValueKind != JsonValueKind.False;
                bool sTrans = pb.TryGetProperty("showTranslation", out var pSt) && pSt.ValueKind == JsonValueKind.True;
                bool sRom = pb.TryGetProperty("showRomanization", out var pSr) && pSr.ValueKind == JsonValueKind.True;
                string qReq = pb.TryGetProperty("qualityRequest", out var pQr) && pQr.ValueKind == JsonValueKind.String ? pQr.GetString()! : "auto";
                db.Execute("""
                    INSERT INTO music_playback_settings(scope,revision,mode,lyrics_enabled,show_main_lyric,show_translation,show_romanization,quality_request)
                    VALUES('local',$rev,$mode,$le,$sm,$st,$sr,$qr)
                    ON CONFLICT(scope) DO UPDATE SET
                        revision=excluded.revision,mode=excluded.mode,lyrics_enabled=excluded.lyrics_enabled,
                        show_main_lyric=excluded.show_main_lyric,show_translation=excluded.show_translation,
                        show_romanization=excluded.show_romanization,quality_request=excluded.quality_request
                    """, ("$rev", nextRev), ("$mode", mode), ("$le", lyrEn), ("$sm", sMain), ("$st", sTrans), ("$sr", sRom), ("$qr", qReq));
            }

            if (obj.TryGetProperty("playbackLists", out var plObj) && plObj.ValueKind == JsonValueKind.Object)
            {
                db.Execute("""
                    INSERT OR IGNORE INTO music_playback_settings(scope,revision,mode,lyrics_enabled,show_main_lyric,show_translation,show_romanization,quality_request)
                    VALUES('local',1,1,1,1,0,0,'auto')
                    """);
                db.Execute("DELETE FROM music_playback_lists WHERE scope='local'");
                foreach (var prop in plObj.EnumerateObject())
                {
                    if (prop.Value.ValueKind != JsonValueKind.Array) continue;
                    int pos = 0;
                    foreach (var item in prop.Value.EnumerateArray())
                    {
                        if (item.ValueKind != JsonValueKind.String || item.GetString() is not { } val) continue;
                        db.Execute("INSERT INTO music_playback_lists(scope,list_kind,position,item_value) VALUES('local',$lk,$pos,$val)",
                            ("$lk", prop.Name), ("$pos", pos++), ("$val", val));
                    }
                }
                foreach (string area in new[] { "quality", "official", "metadata" })
                {
                    long nextAreaRev = (db.Scalar<long?>("SELECT revision FROM windows_music_policy_revisions WHERE scope='local' AND policy_area=$a", ("$a", area)) ?? 0) + 1;
                    db.Execute("""
                        INSERT INTO windows_music_policy_revisions(scope,policy_area,revision) VALUES('local',$a,$rev)
                        ON CONFLICT(scope,policy_area) DO UPDATE SET revision=excluded.revision
                        """, ("$a", area), ("$rev", nextAreaRev));
                }
            }

            if (obj.TryGetProperty("feedbackPlatforms", out var fbObj) && fbObj.ValueKind == JsonValueKind.Object)
            {
                db.Execute("DELETE FROM music_feedback_platforms WHERE scope='device'");
                int pos = 0;
                foreach (var prop in fbObj.EnumerateObject())
                {
                    if (prop.Value.ValueKind is not (JsonValueKind.True or JsonValueKind.False)) continue;
                    db.Execute("INSERT INTO music_feedback_platforms(scope,platform,enabled,position) VALUES('device',$p,$en,$pos)",
                        ("$p", prop.Name), ("$en", prop.Value.GetBoolean()), ("$pos", pos++));
                }
                db.BumpRevision("music.feedback.v1");
            }

            if (obj.TryGetProperty("searchPolicy", out var sp) && sp.ValueKind == JsonValueKind.Object)
            {
                long nextRev = (db.Scalar<long?>("SELECT revision FROM music_search_policy WHERE scope='local'") ?? 0) + 1;
                int IntProp(string k, int fb) => sp.TryGetProperty(k, out var el) && el.TryGetInt32(out int v) && v > 0 ? v : fb;
                db.Execute("""
                    INSERT INTO music_search_policy(scope,revision,songs_pages,songs_concurrency,songs_cache_minutes,playlists_pages,playlists_concurrency,playlists_cache_minutes)
                    VALUES('local',$rev,$sp,$sc,$sm,$pp,$pc,$pm)
                    ON CONFLICT(scope) DO UPDATE SET
                        revision=excluded.revision,songs_pages=excluded.songs_pages,songs_concurrency=excluded.songs_concurrency,
                        songs_cache_minutes=excluded.songs_cache_minutes,playlists_pages=excluded.playlists_pages,
                        playlists_concurrency=excluded.playlists_concurrency,playlists_cache_minutes=excluded.playlists_cache_minutes
                    """,
                    ("$rev", nextRev),
                    ("$sp", IntProp("songsPages", 1)), ("$sc", IntProp("songsConcurrency", 3)), ("$sm", IntProp("songsCacheMinutes", 10)),
                    ("$pp", IntProp("playlistsPages", 1)), ("$pc", IntProp("playlistsConcurrency", 3)), ("$pm", IntProp("playlistsCacheMinutes", 10)));

                if (sp.TryGetProperty("platforms", out var plats) && plats.ValueKind == JsonValueKind.Object)
                {
                    db.Execute("DELETE FROM music_search_policy_platforms WHERE scope='local'");
                    foreach (var prop in plats.EnumerateObject())
                    {
                        if (prop.Value.ValueKind != JsonValueKind.Array) continue;
                        int dot = prop.Name.IndexOf('.');
                        if (dot <= 0 || dot >= prop.Name.Length - 1) continue;
                        string tk = prop.Name[..dot];
                        string lk = prop.Name[(dot + 1)..];
                        int pos = 0;
                        foreach (var item in prop.Value.EnumerateArray())
                        {
                            if (item.ValueKind != JsonValueKind.String || item.GetString() is not { Length: > 0 } plat) continue;
                            db.Execute("INSERT INTO music_search_policy_platforms(scope,target_kind,list_kind,position,platform) VALUES('local',$tk,$lk,$pos,$p)",
                                ("$tk", tk), ("$lk", lk), ("$pos", pos++), ("$p", plat));
                        }
                    }
                }
            }

            if (obj.TryGetProperty("sourceExclusions", out var exArr) && exArr.ValueKind == JsonValueKind.Array)
            {
                db.Execute("""
                    INSERT OR IGNORE INTO music_playback_settings(scope,revision,mode,lyrics_enabled,show_main_lyric,show_translation,show_romanization,quality_request)
                    VALUES('local',1,1,1,1,0,0,'auto')
                    """);
                db.Execute("DELETE FROM music_source_exclusions WHERE scope='local'");
                int pos = 0;
                foreach (var ex in exArr.EnumerateArray())
                {
                    if (ex.ValueKind != JsonValueKind.Object) continue;
                    string? rawSongId = ex.TryGetProperty("songId", out var pS) && pS.ValueKind == JsonValueKind.String ? pS.GetString() : null;
                    string? platform = ex.TryGetProperty("platform", out var pPl) && pPl.ValueKind == JsonValueKind.String ? pPl.GetString() : null;
                    if (string.IsNullOrEmpty(rawSongId) || string.IsNullOrEmpty(platform)) continue;

                    string? sourceKey = ex.TryGetProperty("sourceKey", out var pSk) && pSk.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(pSk.GetString())
                        ? pSk.GetString() : null;

                    // #20: resolve local song_id via sourceKey or songSourceKeys[] before falling back to remote songId!
                    string resolvedSongId = rawSongId;
                    string? localBySourceKey = sourceKey is not null
                        ? db.Scalar<string>("SELECT song_id FROM music_song_sources WHERE source_key=$sk LIMIT 1", ("$sk", sourceKey))
                        : null;
                    if (!string.IsNullOrEmpty(localBySourceKey))
                    {
                        resolvedSongId = localBySourceKey;
                    }
                    else if (ex.TryGetProperty("songSourceKeys", out var sskArr) && sskArr.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var skEl in sskArr.EnumerateArray())
                        {
                            if (skEl.ValueKind != JsonValueKind.String || skEl.GetString() is not { Length: > 0 } candidateKey) continue;
                            string? hit = db.Scalar<string>("SELECT song_id FROM music_song_sources WHERE source_key=$sk LIMIT 1", ("$sk", candidateKey));
                            if (!string.IsNullOrEmpty(hit))
                            {
                                resolvedSongId = hit;
                                break;
                            }
                        }
                    }

                    string eid = ex.TryGetProperty("exclusionId", out var pEid) && pEid.ValueKind == JsonValueKind.String && !string.IsNullOrEmpty(pEid.GetString())
                        ? pEid.GetString()! : Guid.NewGuid().ToString("D");
                    string provider = ex.TryGetProperty("provider", out var pPr) && pPr.ValueKind == JsonValueKind.String ? pPr.GetString()! : "";
                    string providerName = ex.TryGetProperty("providerName", out var pPn) && pPn.ValueKind == JsonValueKind.String ? pPn.GetString()! : "";
                    string title = ex.TryGetProperty("title", out var pTi) && pTi.ValueKind == JsonValueKind.String ? pTi.GetString()! : "";
                    string artist = ex.TryGetProperty("artist", out var pAr) && pAr.ValueKind == JsonValueKind.String ? pAr.GetString()! : "";
                    long atMs = ex.TryGetProperty("excludedAtMs", out var pAt) && pAt.TryGetInt64(out long atv) ? atv : 0;
                    db.Execute("""
                        INSERT INTO music_source_exclusions(scope,exclusion_id,position,song_id,provider,platform,provider_name,title,artist,excluded_at_ms,source_key)
                        VALUES('local',$eid,$pos,$sid,$prov,$plat,$pname,$title,$artist,$at,$sk)
                        """,
                        ("$eid", eid), ("$pos", pos++), ("$sid", resolvedSongId), ("$prov", provider), ("$plat", platform),
                        ("$pname", providerName), ("$title", title), ("$artist", artist), ("$at", atMs), ("$sk", sourceKey));
                }
                long nextExRev = (db.Scalar<long?>("SELECT revision FROM windows_music_policy_revisions WHERE scope='local' AND policy_area='exclusions'") ?? 0) + 1;
                db.Execute("""
                    INSERT INTO windows_music_policy_revisions(scope,policy_area,revision) VALUES('local','exclusions',$rev)
                    ON CONFLICT(scope,policy_area) DO UPDATE SET revision=excluded.revision
                    """, ("$rev", nextExRev));
            }

            return true;
        }, token).ConfigureAwait(false);

        if (applied)
            await music.RefreshSettingsAfterImportAsync(token).ConfigureAwait(false);
    }

    // Section 3 #11: atomic in-tx apply of novel_settings
    private async Task ApplyNovelSettingsAsync(JsonElement obj, long afterSeq, bool forceOverwrite, CancellationToken token)
    {
        bool applied = await dataStorage.WriteAsync(db =>
        {
            if (!forceOverwrite && SyncOutboxHelper.HasNewerOutboxInTransaction(db, "novel_settings", "singleton", afterSeq))
                return false;

            bool mutated = false;
            if (obj.TryGetProperty("reading", out var rd) && rd.ValueKind == JsonValueKind.Object)
            {
                string Str(string k, string fb) => rd.TryGetProperty(k, out var el) && el.ValueKind == JsonValueKind.String ? el.GetString()! : fb;
                double Dbl(string k, double fb) => rd.TryGetProperty(k, out var el) && el.TryGetDouble(out double v) && double.IsFinite(v) ? v : fb;
                long Lng(string k, long fb) => rd.TryGetProperty(k, out var el) && el.TryGetInt64(out long v) ? v : fb;
                int Int(string k, int fb) => rd.TryGetProperty(k, out var el) && el.TryGetInt32(out int v) ? v : fb;
                byte[]? bgBytes = null;
                if (rd.TryGetProperty("backgroundImageBase64", out var b64) && b64.ValueKind == JsonValueKind.String && !string.IsNullOrEmpty(b64.GetString()))
                {
                    try { bgBytes = Convert.FromBase64String(b64.GetString()!); } catch { }
                }
                db.Execute("""
                    INSERT INTO novel_reading_settings(
                        singleton,mode,font_size,font_weight,font_family,line_spacing,paragraph_spacing,margin,content_width,
                        conversion,theme,foreground,background,background_image_blob,auto_speed)
                    VALUES(1,$mode,$fs,$fw,$ff,$ls,$ps,$mg,$cw,$conv,$th,$fg,$bg,$blob,$as)
                    ON CONFLICT(singleton) DO UPDATE SET
                        mode=excluded.mode,font_size=excluded.font_size,font_weight=excluded.font_weight,font_family=excluded.font_family,
                        line_spacing=excluded.line_spacing,paragraph_spacing=excluded.paragraph_spacing,margin=excluded.margin,
                        content_width=excluded.content_width,conversion=excluded.conversion,theme=excluded.theme,
                        foreground=excluded.foreground,background=excluded.background,background_image_blob=excluded.background_image_blob,
                        auto_speed=excluded.auto_speed
                    """,
                    ("$mode", Str("mode", "paged")),
                    ("$fs", Dbl("fontSize", 18.0)),
                    ("$fw", Math.Clamp(Lng("fontWeight", 400), 100, 900)),
                    ("$ff", Str("fontFamily", "")),
                    ("$ls", Dbl("lineSpacing", 1.6)),
                    ("$ps", Dbl("paragraphSpacing", 12.0)),
                    ("$mg", Dbl("margin", 16.0)),
                    ("$cw", Dbl("contentWidth", 540.0)),
                    ("$conv", Str("conversion", "none")),
                    ("$th", Int("theme", 0)),
                    ("$fg", Str("foreground", "#000000")),
                    ("$bg", Str("background", "#FFFFFF")),
                    ("$blob", bgBytes),
                    ("$as", Dbl("autoSpeed", 1.0)));
                mutated = true;
            }

            if (obj.TryGetProperty("rules", out var rulesEl) && rulesEl.ValueKind == JsonValueKind.Array)
            {
                db.Execute("DELETE FROM novel_rules");
                int pos = 0;
                foreach (var r in rulesEl.EnumerateArray())
                {
                    if (r.ValueKind != JsonValueKind.Object) continue;
                    string? rid = r.TryGetProperty("id", out var pId) && pId.ValueKind == JsonValueKind.String ? pId.GetString() : null;
                    string? pattern = r.TryGetProperty("pattern", out var pPat) && pPat.ValueKind == JsonValueKind.String ? pPat.GetString() : null;
                    if (string.IsNullOrEmpty(rid) || string.IsNullOrEmpty(pattern)) continue;
                    string Str(string k, string fb = "") => r.TryGetProperty(k, out var el) && el.ValueKind == JsonValueKind.String ? el.GetString()! : fb;
                    bool Bool(string k, bool fb) => r.TryGetProperty(k, out var el) && el.ValueKind is JsonValueKind.True or JsonValueKind.False ? el.GetBoolean() : fb;
                    long ord = r.TryGetProperty("order", out var pOrd) && pOrd.TryGetInt64(out long ov) ? ov : pos;
                    int timeout = r.TryGetProperty("timeoutMs", out var pTm) && pTm.TryGetInt32(out int tv) && tv > 0 ? tv : 3000;
                    db.Execute("""
                        INSERT INTO novel_rules(
                            rule_id,position,name,rule_group,pattern,replacement,is_regex,is_enabled,
                            scope_title,scope_content,scope,exclude_scope,sort_order,timeout_ms)
                        VALUES($id,$pos,$name,$grp,$pat,$rep,$rx,$en,$st,$sc,$scope,$excl,$ord,$tm)
                        """,
                        ("$id", rid), ("$pos", pos++), ("$name", Str("name")), ("$grp", Str("group")),
                        ("$pat", pattern), ("$rep", Str("replacement")),
                        ("$rx", Bool("isRegex", true)), ("$en", Bool("isEnabled", true)),
                        ("$st", Bool("scopeTitle", false)), ("$sc", Bool("scopeContent", true)),
                        ("$scope", Str("scope")), ("$excl", Str("excludeScope")),
                        ("$ord", ord), ("$tm", timeout));
                }
                mutated = true;
            }

            if (mutated)
                db.BumpRevision(NovelLibrary.StorageOwner);
            return mutated;
        }, token).ConfigureAwait(false);

        if (applied)
            await novel.Library.ReloadAfterSyncAsync(token).ConfigureAwait(false);
    }

    private async Task ApplySingleSharedConfigAsync(SyncPendingSharedApply item, bool forceOverwrite, CancellationToken token)
    {
        switch (item.Key)
        {
            case "film_scraper":
                if (item.Data.ValueKind == JsonValueKind.Object)
                    await ApplyFilmScraperAsync(item.Data, afterSeq: 0, forceOverwrite: true, token).ConfigureAwait(false);
                break;

            case "film_cat_sources":
                if (item.Data.ValueKind == JsonValueKind.Object)
                {
                    await film.Sources.ImportCatTransferJsonAsync(item.Data, token).ConfigureAwait(false);
                    await film.ReconcileCatSourcesAfterSyncAsync(token).ConfigureAwait(false);
                }
                break;

            case "film_pan_accounts":
                // #13: ONLY server admin writes shared film_pan_accounts back into local pan_accounts (with dirty-key protection);
                // standard users NEVER persist admin shared pan credentials!
                if (profile?.ServerRole == "admin" &&
                    item.Data.ValueKind == JsonValueKind.Object &&
                    item.Data.TryGetProperty("accounts", out var panAccountsEl) &&
                    panAccountsEl.ValueKind == JsonValueKind.Object)
                {
                    var normalizedAccounts = new JsonObject();
                    foreach (string prov in new[] { "baidu", "quark", "uc", "tianyi", "yidong" })
                    {
                        if (panAccountsEl.TryGetProperty(prov, out var entry) && entry.ValueKind == JsonValueKind.Object)
                        {
                            var credsNode = entry.TryGetProperty("credentials", out var cr) && cr.ValueKind == JsonValueKind.Object
                                ? JsonNode.Parse(cr.GetRawText())
                                : JsonNode.Parse(entry.GetRawText());
                            normalizedAccounts[prov] = credsNode;
                        }
                        else
                        {
                            normalizedAccounts[prov] = null;
                        }
                    }
                    var importBlock = JsonSerializer.SerializeToElement(new JsonObject { ["accounts"] = normalizedAccounts });
                    await panAccounts.ImportTransferJsonAsync(importBlock, token, skipIfDirtyAfterSeq: forceOverwrite ? null : 0L).ConfigureAwait(false);
                }
                break;

            case "music_sources":
                if (item.Data.ValueKind == JsonValueKind.Object &&
                    item.Data.TryGetProperty("items", out var musicItems) &&
                    musicItems.ValueKind == JsonValueKind.Array)
                {
                    await music.Application.Scripts.ReplaceRemoteSyncItemsAsync(musicItems, respectDirty: false, token).ConfigureAwait(false);
                    await music.RefreshSourcesAfterSyncAsync(token).ConfigureAwait(false);
                }
                break;

            case "novel_sources":
                if (item.Data.ValueKind == JsonValueKind.Object &&
                    item.Data.TryGetProperty("items", out var novelItems) &&
                    novelItems.ValueKind == JsonValueKind.Array)
                {
                    await novel.Sources.ReplaceAllFromSyncAsync(novelItems, respectDirty: false, token).ConfigureAwait(false);
                }
                break;
        }
    }

    private static async Task ObserveBackgroundAsync(Func<Task> action)
    {
        try { await action().ConfigureAwait(false); }
        catch (OperationCanceledException) { }
        catch (Exception ex) { DebugLog.Warn(DebugCategories.Storage, "sync.coordinator", "background.error", error: ex); }
    }

    public ValueTask DisposeAsync() => new(disposal ??= DisposeCoreAsync());

    private async Task DisposeCoreAsync()
    {
        if (disposed) return;
        disposed = true;
        SyncOutboxHelper.SetOutboxCommittedCallback(null);

        // R3-09: ClearSharedVipPool BEFORE AttachSharedVipProvider(null) so revocation reaches MusicOfficialAudioClient!
        ClearSharedVipPool();
        await music.WaitSharedRevocationSettledAsync(CancellationToken.None).ConfigureAwait(false);
        music.AttachSharedVipProvider(null);

        music.Application.Accounts.ShareChanged -= OnMusicAccountsChanged;
        music.Application.Accounts.SessionChanged -= OnMusicAccountsChanged;
        music.Application.Queue.QueueChanged -= OnMusicQueueChanged;
        music.Playback.CurrentChanged -= OnMusicPlaybackChanged;
        music.Playback.PropertyChanged -= OnMusicPlaybackPropertyChanged;

        StopQueueTimers();
        lock (timerGate)
        {
            outboxDebounceTimer?.Dispose(); outboxDebounceTimer = null;
            delayedOutboxWakeTimer?.Dispose(); delayedOutboxWakeTimer = null;
            scheduledDelayedWakeAtMs = 0;
        }

        // Report isPlaying: false on normal shutdown if music was playing while connected.
        if (profile is { Enabled: true, PendingInitialConnection: false } && lastPublishedPlaying)
        {
            try
            {
                using var exitCts = new CancellationTokenSource(TimeSpan.FromSeconds(3));
                var req = await BuildOwnQueuePutRequestAsync(isPlaying: false, exitCts.Token).ConfigureAwait(false);
                await client.PutQueueAsync(req, exitCts.Token).ConfigureAwait(false);
            }
            catch { }
        }

        await lifetime.CancelAsync().ConfigureAwait(false);
        await pushGate.WaitAsync().ConfigureAwait(false); pushGate.Release(); pushGate.Dispose();
        await pullGate.WaitAsync().ConfigureAwait(false); pullGate.Release(); pullGate.Dispose();
        await queueGate.WaitAsync().ConfigureAwait(false); queueGate.Release(); queueGate.Dispose();
        lifetime.Dispose();
    }
}
