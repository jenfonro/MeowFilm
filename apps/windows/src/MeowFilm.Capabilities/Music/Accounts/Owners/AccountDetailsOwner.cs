// SPDX-License-Identifier: GPL-3.0-only
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities.Accounts;

public sealed partial class MusicAccountOwner
{
    internal event Action<string>? DetailsChanged;
    private readonly HashSet<DetailsFlight> detailsFlights = [];
    private readonly HashSet<(string Platform, string Scope, long Generation)> autoRefreshedScopes = [];
    private readonly SemaphoreSlim detailsCacheGate = new(1, 1);
    private sealed class DetailsFlight(StoredAccount before, StoredAccountDetails? cache,
        MusicPlatformSession session, object identity, TimeSpan remaining) : IDisposable
    {
        internal StoredAccount Before { get; } = before;
        internal StoredAccountDetails? Cache { get; } = cache;
        internal MusicPlatformSession Session { get; } = session;
        internal object Identity { get; } = identity;
        internal CancellationTokenSource Deadline { get; } = new(remaining);
        internal TaskCompletionSource<MusicAccountDetails> Completion { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal string? Revocation;
        internal void Abort(string reason)
        {
            Revocation ??= reason;
            try { Deadline.Cancel(); } catch (Exception e) when (e is AggregateException or ObjectDisposedException) { }
        }
        public void Dispose() => Deadline.Dispose();
        public override string ToString() => "AccountDetailsFlight (private)";
    }
    private sealed record DetailsBaseline(StoredAccount Account, StoredAccountDetails? Cache, object Identity, bool Hidden);
    private void FenceDetailsLocked(string platform, DetailsFlight? except = null)
    {
        foreach (var flight in detailsFlights.Where(f => f.Session.Platform == platform && !ReferenceEquals(f, except)).ToArray())
            flight.Abort(closed ? "CLOSED" : "SESSION_CHANGED");
    }
    private void ObserveDetailsAccountChange(string platform)
    {
        lock (gate)
            foreach (var flight in detailsFlights.Where(f => f.Session.Platform == platform).ToArray())
                if (!IsCurrent(flight.Session)) flight.Abort(closed ? "CLOSED" : "SESSION_CHANGED");
    }
    private void GuardDetailsSession(DetailsFlight flight)
    { lock (gate) { AccountRules.Require(!closed, "CLOSED"); AccountRules.Require(flight.Revocation is null, flight.Revocation ?? "SESSION_CHANGED"); AccountRules.Require(states[flight.Session.Platform].Identity == flight.Identity && IsCurrent(flight.Session), "SESSION_CHANGED"); } }
    private void DetailsGuard(DetailsFlight flight) { GuardDetailsSession(flight); AccountRules.Require(!flight.Deadline.IsCancellationRequested, "TIMEOUT"); }
    private async Task<DetailsBaseline> LoadDetails(string platform, CancellationToken token)
    {
        object identity;
        lock (gate) { AccountRules.Require(!closed, "CLOSED"); identity = states[platform].Identity; }
        bool changed = false;
        var result = await DiskAsync(async () =>
        {
            var snapshot = await ReadSnapshot(token, platform).ConfigureAwait(false);
            var account = snapshot.Get(platform);
            token.ThrowIfCancellationRequested();
            lock (gate)
            {
                AccountRules.Require(!closed, "CLOSED");
                var state = states[platform];
                AccountRules.Require(state.Identity == identity, "SESSION_CHANGED");
                AccountRules.Require(state.Active is null, "BUSY");
                if (state.Current is not null && !Same(state.Current, account) ||
                    state.Verified is not null && !Same(state.Verified, account))
                {
                    state.Identity = new(); state.Verified = null; changed = true;
                    FenceDetailsLocked(platform);
                }
                state.Current = account;
                return new DetailsBaseline(account, null, state.Identity, state.Revoked);
            }
        }, token).ConfigureAwait(false);
        if (changed) Notify(platform);
        var cache = await ReadDetailsCache(platform, token).ConfigureAwait(false);
        return result with { Cache = cache };
    }
    public async Task<MusicAccountDetails> ReadDetailsAsync(string platform, CancellationToken token = default)
    {
        AccountRules.Platform(platform); token.ThrowIfCancellationRequested();
        Enter();
        try
        {
            // Credentials retain their physical disk gate; display cache has no business reconciliation.
            var baseline = await LoadDetails(platform, token).ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            lock (gate)
            {
                AccountRules.Require(!closed && states[platform].Identity == baseline.Identity, "SESSION_CHANGED");
                return DetailsView(platform, baseline.Account, baseline.Cache, baseline.Hidden);
            }
        }
        catch (MusicAccountException e) when (e.Code == "CANCELLED" && token.IsCancellationRequested)
        { throw new OperationCanceledException(token); }
        finally { Leave(); }
    }
    public async Task<MusicAccountDetails> RefreshDetailsAsync(string platform, long expectedGeneration,
        CancellationToken token = default)
    {
        AccountRules.Platform(platform); token.ThrowIfCancellationRequested();
        AccountRules.Require(expectedGeneration is >= 0 and <= AccountRules.MaxInteger);
        Enter();
        long started = System.Diagnostics.Stopwatch.GetTimestamp();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(25));
        using var admission = CancellationTokenSource.CreateLinkedTokenSource(token, timeout.Token);
        var caller = admission.Token;
        DetailsFlight? flight = null;
        try
        {
            var baseline = await LoadDetails(platform, caller).ConfigureAwait(false);
            bool start = false;
            lock (gate)
            {
                caller.ThrowIfCancellationRequested();
                AccountRules.Require(!closed && states[platform].Identity == baseline.Identity, "SESSION_CHANGED");
                AccountRules.Require(baseline.Account.Generation == expectedGeneration, "SESSION_CHANGED");
                AccountRules.Require(!baseline.Hidden && baseline.Account.Cookie is not null, "AUTH_REQUIRED");
                flight = detailsFlights.FirstOrDefault(f => f.Session.Platform == platform && f.Identity == baseline.Identity &&
                    Same(f.Before, baseline.Account) && !f.Completion.Task.IsCompleted && f.Revocation is null);
                if (flight is null)
                {
                    var account = baseline.Account;
                    var session = new MusicPlatformSession(platform, account.Scope!, account.Generation, account.Profile?.UserId ?? "", account.Cookie!);
                    leases.Add(session, new(baseline.Identity));
                    var left = TimeSpan.FromSeconds(25) - System.Diagnostics.Stopwatch.GetElapsedTime(started);
                    AccountRules.Require(left > TimeSpan.Zero, "TIMEOUT");
                    flight = new(account, baseline.Cache, session, baseline.Identity, left);
                    detailsFlights.Add(flight); Enter(isPhysical: true); start = true;
                    _ = flight.Completion.Task.ContinueWith(t => { _ = t.Exception; }, CancellationToken.None,
                        TaskContinuationOptions.OnlyOnFaulted | TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
                }
            }
            if (start) _ = RunDetailsFlight(flight);
            return await flight.Completion.Task.WaitAsync(caller).ConfigureAwait(false);
        }
        catch (Exception e) when (e is OperationCanceledException || e is MusicAccountException { Code: "CANCELLED" })
        {
            if (token.IsCancellationRequested) throw new OperationCanceledException(token);
            if (timeout.IsCancellationRequested) throw new MusicAccountException("TIMEOUT");
            throw;
        }
        finally { Leave(); }
    }
    private async Task RunDetailsFlight(DetailsFlight flight)
    {
        MusicAccountDetails? result = null; Exception? failure = null;
        string platform = flight.Session.Platform;
        try
        {
            DetailsGuard(flight);
            if (flight.Before.ValidatedAt is null)
            {
                var verified = await protocol.ValidateAsync(platform, flight.Before.Cookie!, flight.Before.Profile?.UserId, flight.Deadline.Token).ConfigureAwait(false);
                var committed = await CommitValidatedOfflineAsync(flight, verified.Cookie, verified.Details).ConfigureAwait(false);
                result = DetailsView(platform, committed.Account, committed.Details, false, verified.Details.Entitlements);
                DetailsChanged?.Invoke(platform);
                flight.Completion.TrySetResult(result);
                return;
            }
            var observed = await protocol.ReadAccountDetailsAsync(flight.Session, flight.Deadline.Token).ConfigureAwait(false);
            DetailsGuard(flight);
            var profile = observed.Profile;
            var rights = observed.Entitlements;
            // WY/QQ keep a prior known cache on unknown/outage. The current
            // refresh still returns unknown, never the old active rights as new proof.
            var persistRights = rights;
            var next = new StoredAccountDetails(
                flight.Before.Scope!, flight.Session.UserId, profile,
                observed.ProfileFetchedAt, observed.ProfileFetchedAt + StoredAccountDetails.ProfileTtl, persistRights);
            await SaveDetails(flight, next).ConfigureAwait(false);
            DetailsChanged?.Invoke(platform);
            ShareChanged?.Invoke(platform);
            lock (gate)
            {
                DetailsGuard(flight);
                result = DetailsView(platform, flight.Before, next, false, rights);
            }
        }
        catch (Exception error)
        {
            string code = error is MusicPlatformException pe ? pe.Code : AccountRules.Error(error);
            lock (gate)
            {
                if (closed) code = "CLOSED";
                else if (flight.Revocation is not null) code = flight.Revocation;
                else if (!IsCurrent(flight.Session)) code = "SESSION_CHANGED";
                else if (flight.Deadline.IsCancellationRequested) code = "TIMEOUT";
            }
            if (flight.Before.ValidatedAt is not null && code is ("AUTH_REQUIRED" or "AUTH_EXPIRED" or "INVALID_CREDENTIALS" or "IDENTITY_MISMATCH"))
            {
                try { await InvalidateValidatedAsync(flight).ConfigureAwait(false); }
                catch (Exception invalidateError)
                { DebugLog.Warn(DebugCategories.MusicAccount, "details", "invalidate_failed", new { platform, error = invalidateError.Message }, error: invalidateError); }
            }
            if (flight.Before.ValidatedAt is not null && code is ("NETWORK_ERROR" or "TIMEOUT" or "UPSTREAM_HTTP" or "UPSTREAM_ERROR" or "RATE_LIMITED" or "INVALID_RESPONSE" or "UNKNOWN"))
            {
                try
                {
                    GuardDetailsSession(flight);
                    var profile = flight.Cache?.Profile ?? flight.Before.Profile ?? new MusicAccountProfile(platform, flight.Session.UserId, "", null);
                    long now = clock.GetUtcNow().ToUnixTimeMilliseconds();
                    var rights = flight.Cache is { } old && old.BelongsTo(flight.Before) && old.Rights.Membership.Vip is not null
                        ? old.Rights
                        : new MusicAccountEntitlements(new(null, "unknown", null), now, 0, Array.Empty<string>(), ErrorCode: code);
                    var fallback = new StoredAccountDetails(flight.Before.Scope!, flight.Session.UserId, profile,
                        flight.Cache?.ProfileFetchedAt ?? 0, flight.Cache?.ProfileExpiresAt ?? 0, rights);
                    await SaveDetailsCacheAsync(platform, fallback, () => GuardDetailsSession(flight)).ConfigureAwait(false);
                    DetailsChanged?.Invoke(platform);
                }
                catch (Exception saveError)
                {
                    DebugLog.Warn(DebugCategories.MusicAccount, "details", "details_fallback_cache_save_failed", new { platform, error = saveError.Message });
                }
            }
            failure = new MusicAccountException(code);
        }
        finally
        {
            lock (gate) { detailsFlights.Remove(flight); flight.Dispose(); }
            Leave(isPhysical: true);
        }
        if (failure is not null) flight.Completion.TrySetException(failure);
        else flight.Completion.TrySetResult(result!);
    }
    private async Task<(StoredAccount Account, StoredAccountDetails Details)> CommitValidatedOfflineAsync(DetailsFlight flight, string cookie, MusicAccountDetailsObservation observation)
    {
        AccountRules.Require(flight.Before.Profile?.UserId is null || flight.Before.Profile.UserId == observation.Profile.UserId, "IDENTITY_MISMATCH");
        var nextAccount = new StoredAccount { Generation = flight.Before.Generation + 1, Cookie = cookie, Profile = observation.Profile, Scope = flight.Before.Scope, ValidatedAt = clock.GetUtcNow().ToUnixTimeMilliseconds(), ShareEnabled = flight.Before.ShareEnabled };
        var committed = await DiskAsync(async () =>
        {
            var snapshot = await ReadSnapshot(flight.Deadline.Token, flight.Session.Platform).ConfigureAwait(false);
            var current = snapshot.Get(flight.Session.Platform);
            AccountRules.Require(current.Generation == flight.Before.Generation && current.Scope == flight.Before.Scope, "STORAGE_CONFLICT");
            return (await store.ReplaceAsync(flight.Session.Platform, flight.Before, nextAccount, snapshot.Revision, flight.Deadline.Token).ConfigureAwait(false)).Item1;
        }, flight.Deadline.Token).ConfigureAwait(false);
        var details = new StoredAccountDetails(committed.Scope!, observation.Profile.UserId, observation.Profile, observation.ProfileFetchedAt, observation.ProfileFetchedAt + StoredAccountDetails.ProfileTtl, observation.Entitlements);
        object identity;
        lock (gate) { var state = states[flight.Session.Platform]; identity = state.Identity = new(); state.Revoked = false; state.Current = committed; state.Verified = committed; FenceDetailsLocked(flight.Session.Platform, flight); }
        await SaveDetailsCacheAsync(flight.Session.Platform, details, () => CheckCommittedIdentity(flight.Session.Platform, identity)).ConfigureAwait(false);
        Notify(flight.Session.Platform);
        return (committed, details);
    }

    private async Task InvalidateValidatedAsync(DetailsFlight flight)
    {
        using var bounded = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        var next = new StoredAccount { Generation = flight.Before.Generation + 1, Cookie = flight.Before.Cookie, Profile = flight.Before.Profile, Scope = flight.Before.Scope, ValidatedAt = null, ShareEnabled = flight.Before.ShareEnabled };
        await DiskAsync(async () => { var snap = await ReadSnapshot(bounded.Token, flight.Session.Platform).ConfigureAwait(false); var cur = snap.Get(flight.Session.Platform); AccountRules.Require(cur.Generation == flight.Before.Generation && cur.Scope == flight.Before.Scope, "STORAGE_CONFLICT"); await store.ReplaceAsync(flight.Session.Platform, flight.Before, next, snap.Revision, bounded.Token).ConfigureAwait(false); return true; }, bounded.Token).ConfigureAwait(false);
        lock (gate) { var st = states[flight.Session.Platform]; st.Identity = new(); st.Current = next; st.Verified = null; st.Revoked = false; FenceDetailsLocked(flight.Session.Platform, flight); }
        await DeleteDetailsCacheAsync(flight.Session.Platform).ConfigureAwait(false); Notify(flight.Session.Platform); DetailsChanged?.Invoke(flight.Session.Platform);
    }

    private async Task SaveDetails(DetailsFlight flight, StoredAccountDetails next)
    {
        // Re-observe the authoritative credential before publishing an observation.
        // Display writes never enter the credential CAS/pending state.
        await DiskAsync(async () =>
        {
            DetailsGuard(flight);
            var snapshot = await ReadSnapshot(flight.Deadline.Token, flight.Session.Platform).ConfigureAwait(false);
            DetailsGuard(flight);
            var actualAccount = snapshot.Get(flight.Session.Platform);
            if (!Same(actualAccount, flight.Before))
            {
                lock (gate)
                {
                    var state = states[flight.Session.Platform];
                    state.Identity = new(); state.Current = actualAccount; state.Verified = null;
                    FenceDetailsLocked(flight.Session.Platform);
                }
                Notify(flight.Session.Platform);
                throw new MusicAccountException("SESSION_CHANGED");
            }
            return true;
        }, flight.Deadline.Token).ConfigureAwait(false);
        DetailsGuard(flight);
        await SaveDetailsCacheAsync(flight.Session.Platform, next, () => DetailsGuard(flight)).ConfigureAwait(false);
        DetailsGuard(flight);
    }
    private async Task<StoredAccountDetails?> ReadDetailsCache(string platform, CancellationToken token)
    {
        try
        {
            return await AccountDetailsStore.ReadAsync(cacheDatabase, platform, token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.MusicAccount, "details", "details_cache_read_failed",
                new { platform, error = error.Message });
            return null;
        }
    }
    private Task SaveDetailsCacheAsync(string platform, StoredAccountDetails next, Action guard)
    {
        try { lock (gate) { guard(); Enter(isPhysical: true); } }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.MusicAccount, "details", "details_cache_save_skipped",
                new { platform, error = error.Message });
            return Task.CompletedTask;
        }
        return SaveAsync();
        async Task SaveAsync()
        {
            bool enteredCache = false;
            try
            {
                await detailsCacheGate.WaitAsync().ConfigureAwait(false);
                enteredCache = true;
                guard();
                await cacheDatabase.WriteAsync(db =>
                {
                    guard();
                    AccountDetailsStore.Write(db, platform, next);
                    return true;
                }, commit: commit => { guard(); commit(); }).ConfigureAwait(false);
            }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.MusicAccount, "details", "details_cache_save_failed",
                    new { platform, error = error.Message });
            }
            finally
            {
                if (enteredCache) detailsCacheGate.Release();
                Leave(isPhysical: true);
            }
        }
    }

    internal void OnPlatformRequest(MusicPlatformSession session)
    {
        if (IsCurrent(session)) TriggerBackgroundDetailsRefresh(session.Platform, session.Generation);
    }

    internal void TriggerBackgroundDetailsRefresh(string platform, long expectedGeneration)
    {
        (string Platform, string Scope, long Generation) key;
        lock (gate)
        {
            var account = states[platform].Current;
            if (closed || account?.ValidatedAt is null || account.Generation != expectedGeneration || account.Scope is null) return;
            key = (platform, account.Scope, expectedGeneration);
            if (!autoRefreshedScopes.Add(key)) return;
        }
        _ = CheckAsync();
        async Task CheckAsync()
        {
            try
            {
                var details = await ReadDetailsAsync(platform).ConfigureAwait(false);
                long now = clock.GetUtcNow().ToUnixTimeMilliseconds();
                if (details.Generation == expectedGeneration && (details.Membership.Vip is null || details.VerificationDeferred ||
                    details.MembershipRecheckAt <= now || details.Membership.ExpiresAt <= now))
                    await RefreshDetailsAsync(platform, expectedGeneration).ConfigureAwait(false);
            }
            catch (Exception error) { DebugLog.Warn(DebugCategories.MusicAccount, "details", "automatic.failed", new { platform }, error: error); }
            finally { lock (gate) autoRefreshedScopes.Remove(key); }
        }
    }

    private MusicAccountDetails DetailsView(string platform, StoredAccount account, StoredAccountDetails? cache,
        bool hidden, MusicAccountEntitlements? observed = null)
    {
        var state = states[platform];
        hidden |= state.Revoked;
        string status = hidden ? "revoked" : account.Cookie is null ? "none" :
            account.ValidatedAt is not null ? "verified" : "saved";
        if (hidden || account.Cookie is null)
            return new(platform, account.Generation, status, null, 0, 0, new(null, "unknown", null), 0, 0, Array.Empty<string>());
        if (cache?.BelongsTo(account) != true) cache = null;
        var profile = cache?.Profile ?? account.Profile;
        long fetched = cache?.ProfileFetchedAt ?? account.ValidatedAt ?? 0;
        long expires = fetched > 0 ? fetched + StoredAccountDetails.ProfileTtl : 0;
        long now = clock.GetUtcNow().ToUnixTimeMilliseconds();
        var rights = observed ?? cache?.Rights;
        bool fresh = rights is not null && rights.RecheckAt > now;
        var membership = fresh || observed is not null ? rights!.Membership : new MusicAccountMembership(null, "unknown", rights?.Membership.ExpiresAt);
        var membershipFreshness = rights is null ? MusicAccountDetailsFreshness.Missing :
            rights.VerificationDeferred ? MusicAccountDetailsFreshness.Deferred :
            fresh ? MusicAccountDetailsFreshness.Fresh : MusicAccountDetailsFreshness.Stale;
        return new(platform, account.Generation, status, profile, fetched, expires, membership,
            rights?.CheckedAt ?? 0, rights?.RecheckAt ?? 0,
            fresh || observed is not null ? Array.AsReadOnly(rights!.AudioLevels.ToArray()) : Array.Empty<string>(),
            rights?.VerificationDeferred ?? false, rights?.ErrorCode,
            profile is null ? MusicAccountDetailsFreshness.Missing : expires > now
                ? MusicAccountDetailsFreshness.Fresh : MusicAccountDetailsFreshness.Stale, membershipFreshness);
    }
}
