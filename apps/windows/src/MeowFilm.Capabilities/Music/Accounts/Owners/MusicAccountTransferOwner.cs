// SPDX-License-Identifier: GPL-3.0-only

using MeowFilm.Core;

namespace MeowFilm.Capabilities.Accounts;

public sealed partial class MusicAccountOwner
{
    private readonly CancellationTokenSource transferLifetime = new();

    public async Task<MusicAccountTransferPlan> PrepareAccountTransferAsync(MusicAccountTransferFile file, CancellationToken token = default)
    {
        var entries = file.Decode();
        Enter();
        try
        {
            return await DiskAsync(async () =>
            {
                var snapshot = await ReadSnapshot(token).ConfigureAwait(false);
                var baselines = new Dictionary<string, (StoredAccount, object)>();
                var conflicts = new List<MusicAccountTransferConflict>();
                lock (gate)
                {
                    AccountRules.Require(!closed, "CLOSED"); token.ThrowIfCancellationRequested();
                    foreach (var entry in entries)
                    {
                        var account = snapshot.Get(entry.Platform);
                        var state = states[entry.Platform];
                        AccountRules.Require(state.Active is null, "BUSY");
                        baselines.Add(entry.Platform, (account, state.Identity));
                        if (account.Cookie is not null) conflicts.Add(new(entry.Platform));
                    }
                }
                return new MusicAccountTransferPlan(this, entries, baselines, conflicts.AsReadOnly());
            }, token).ConfigureAwait(false);
        }
        finally { Leave(); }
    }

    public async Task<MusicAccountTransferFile?> ExportAccountTransferAsync(CancellationToken token = default)
    {
        Enter();
        try
        {
            return await DiskAsync(async () =>
            {
                var snapshot = await ReadSnapshot(token).ConfigureAwait(false);
                var entries = new List<MusicAccountTransferEntry>();
                foreach (string platform in AccountRules.Platforms)
                {
                    var account = snapshot.Get(platform);
                    lock (gate)
                    {
                        AccountRules.Require(!closed, "CLOSED"); token.ThrowIfCancellationRequested();
                        if (states[platform].Revoked || account.Cookie is null) continue;
                        AccountRules.Require(states[platform].Active is null, "BUSY");
                        entries.Add(MusicAccountTransferCredentials.Export(platform, account));
                    }
                }
                token.ThrowIfCancellationRequested();
                return entries.Count == 0 ? null : MusicAccountTransferFile.Encode(entries);
            }, token).ConfigureAwait(false);
        }
        finally { Leave(); }
    }

    public async Task<MusicAccountTransferSummary> ImportAccountTransferAsync(MusicAccountTransferPlan plan,
        MusicAccountTransferPolicy policy, CancellationToken token = default)
    {
        List<MusicAccountTransferEntry> entries;
        Dictionary<string, (StoredAccount Account, object Identity)> baselines;
        HashSet<string> conflicts;
        lock (plan)
        {
            AccountRules.Require(ReferenceEquals(plan.Owner, this) && !plan.Consumed &&
                policy is MusicAccountTransferPolicy.Skip or MusicAccountTransferPolicy.Overwrite or MusicAccountTransferPolicy.Cancel);
            plan.Consumed = true;
            entries = plan.Entries.ToList(); baselines = new(plan.Baselines);
            conflicts = plan.Conflicts.Select(value => value.Platform).ToHashSet(StringComparer.Ordinal);
            plan.Entries.Clear(); plan.Baselines.Clear();
        }
        if (policy == MusicAccountTransferPolicy.Cancel)
        {
            foreach (var entry in entries) entry.Fields.Clear();
            return new(entries.Select(value => new MusicAccountTransferItem(value.Platform, "cancelled", "CANCELLED")).ToArray());
        }
        bool entered = false;
        try
        {
            Enter(); entered = true;
            using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(token, transferLifetime.Token);
            var results = new List<MusicAccountTransferItem>();
            foreach (var entry in entries)
            {
                string platform = entry.Platform;
                if (cancellation.IsCancellationRequested)
                { results.Add(new(platform, "cancelled", "CANCELLED")); continue; }
                if (policy == MusicAccountTransferPolicy.Skip && conflicts.Contains(platform))
                { results.Add(new(platform, "skipped")); continue; }
                try
                {
                    string cookie = MusicAccountTransferCredentials.Cookie(entry);
                    var baseline = baselines[platform];
                    CheckTransferBaseline(platform, baseline.Identity);
                    var verified = await protocol.ValidateAsync(platform, cookie, entry.UserId, cancellation.Token).ConfigureAwait(false);
                    var observation = verified.Details;
                    AccountRules.Require(observation.Profile.UserId == entry.UserId, "IDENTITY_MISMATCH");
                    AccountRules.Require(observation.Profile.Platform == platform &&
                        !string.IsNullOrEmpty(observation.Profile.UserId), "IDENTITY_MISMATCH");
                    await CommitTransfer(platform, baseline.Account, baseline.Identity, verified.Cookie, observation, cancellation.Token).ConfigureAwait(false);
                    results.Add(new(platform, "imported"));
                }
                catch (Exception error)
                {
                    string code = AccountRules.Error(error);
                    bool cancelled = code == "CANCELLED" || code == "CLOSED" && cancellation.IsCancellationRequested;
                    results.Add(new(platform, cancelled ? "cancelled" : "failed", code));
                }
            }
            return new(results.ToArray());
        }
        finally
        {
            foreach (var entry in entries) entry.Fields.Clear();
            baselines.Clear(); if (entered) Leave();
        }
    }

    private void CheckTransferBaseline(string platform, object identity)
    {
        lock (gate)
        {
            AccountRules.Require(!closed, "CLOSED");
            var state = states[platform];
            AccountRules.Require(state.Identity == identity && state.Active is null, "STORAGE_CONFLICT");
        }
    }

    private Task<StoredAccount> CommitTransfer(string platform, StoredAccount before, object identity, string cookie,
        MusicAccountDetailsObservation observation, CancellationToken token) => DiskAsync(async () =>
    {
        CheckTransferBaseline(platform, identity); token.ThrowIfCancellationRequested();
        var snapshot = await ReadSnapshot(token, platform).ConfigureAwait(false);
        var current = snapshot.Get(platform);
        AccountRules.Require(current.Generation == before.Generation &&
            current.Scope == before.Scope &&
            current.Profile?.UserId == before.Profile?.UserId, "STORAGE_CONFLICT");
        AccountRules.Require(before.Generation < AccountRules.MaxInteger, "LIMIT");
        var next = new StoredAccount
        {
            Generation = before.Generation + 1, Cookie = cookie,
            Profile = observation.Profile, Scope = before.Scope is not null && before.Profile?.UserId == observation.Profile.UserId ? before.Scope : Guid.NewGuid().ToString("D"),
            ValidatedAt = clock.GetUtcNow().ToUnixTimeMilliseconds()
        };
        lock (gate) { CheckTransferBaseline(platform, identity); token.ThrowIfCancellationRequested(); }
        var (committed, _) = await store.ReplaceAsync(platform, before, next, snapshot.Revision, CancellationToken.None).ConfigureAwait(false);
        Transition(platform, before, committed);
        StoredAccountDetails? detailsToSave = null;
        object? committedIdentity = null;
        lock (gate)
        {
            var state = states[platform];
            if (!closed && state.Identity == identity)
            {
                _ = FenceLocked(platform);
                committedIdentity = state.Identity;
                state.Revoked = false; state.Verified = committed;
                detailsToSave = new(committed.Scope!,
                    observation.Profile.UserId, observation.Profile, observation.ProfileFetchedAt,
                    observation.ProfileFetchedAt + StoredAccountDetails.ProfileTtl, observation.Entitlements);
            }
        }
        if (detailsToSave is not null)
            await SaveDetailsCacheAsync(platform, detailsToSave, () => CheckTransferBaseline(platform, committedIdentity!)).ConfigureAwait(false);
        Notify(platform);
        return committed;
    }, token);

    public async Task<IReadOnlyList<MusicAccountTransferEntry>> ExportEntriesAsync(CancellationToken token = default)
    {
        Enter();
        try
        {
            return await DiskAsync(async () =>
            {
                var snapshot = await ReadSnapshot(token).ConfigureAwait(false);
                var entries = new List<MusicAccountTransferEntry>();
                foreach (string platform in AccountRules.Platforms)
                {
                    var account = snapshot.Get(platform);
                    lock (gate)
                    {
                        AccountRules.Require(!closed, "CLOSED");
                        token.ThrowIfCancellationRequested();
                        if (states[platform].Revoked || account.Cookie is null) continue;
                        AccountRules.Require(states[platform].Active is null, "BUSY");
                        entries.Add(MusicAccountTransferCredentials.Export(platform, account));
                    }
                }
                return (IReadOnlyList<MusicAccountTransferEntry>)entries;
            }, token).ConfigureAwait(false);
        }
        finally { Leave(); }
    }

    public Task<SettingsTransferGroupResult> ImportOfflineEntriesAsync(System.Text.Json.JsonElement entries, CancellationToken token = default)
    {
        var decoded = MusicAccountTransfer.DecodeSettings(entries, out int invalid);
        return ImportOfflineEntriesAsync(decoded, invalid, token);
    }

    private Task<SettingsTransferGroupResult> ImportOfflineEntriesAsync(IReadOnlyList<MusicAccountTransferEntry> entries, int invalid, CancellationToken token) =>
        RunAccountOperationAsync(async token =>
        {
            var receipt = new SettingsTransferGroupResult("music", "accounts") { Unadopted = invalid };
            var targets = entries.ToDictionary(entry => entry.Platform, StringComparer.Ordinal);
            var changed = new List<string>();
            try
            {
                foreach (string platform in AccountRules.Platforms)
                {
                    var before = await Load(platform, token).ConfigureAwait(false);
                    if (!targets.TryGetValue(platform, out var entry))
                    {
                        continue;
                    }
                    try
                    {
                        string cookie = MusicAccountTransferCredentials.Cookie(entry);
                        lock (gate) if (before.Cookie == cookie && before.Profile?.UserId == entry.UserId && !states[platform].Revoked) { receipt.Unchanged++; continue; }
                        await CommitOfflineAsync(platform, cookie, new(platform, entry.UserId, "", null), token).ConfigureAwait(false);
                        changed.Add(platform); receipt.Applied++;
                    }
                    catch (Exception error) when (error is MusicAccountException or ArgumentException)
                    { receipt.AddUnadopted("invalid_credentials"); }
                }
            }
            finally
            {
                foreach (var platform in changed) Notify(platform);
            }
            return receipt;
        }, token);

    private async Task<long> CommitOfflineAsync(string platform, string cookie, MusicAccountProfile profile, CancellationToken token)
    {
        using var op = StartMutation(platform, token);
        try
        {
            var before = await Load(platform, op.Token).WaitAsync(op.Token).ConfigureAwait(false); Guard(op);
            AccountRules.Require(before.Generation < AccountRules.MaxInteger, "LIMIT");
            var next = new StoredAccount { Generation = before.Generation + 1, Cookie = cookie, Profile = profile, Scope = before.Scope is not null && before.Profile?.UserId == profile.UserId ? before.Scope : Guid.NewGuid().ToString("D"), ValidatedAt = null };
            var saved = await DiskAsync(async () =>
            {
                Guard(op); op.Token.ThrowIfCancellationRequested(); var snapshot = await ReadSnapshot(op.Token, platform).ConfigureAwait(false); Guard(op);
                var current = snapshot.Get(platform);
                AccountRules.Require(current.Generation == before.Generation && current.Scope == before.Scope && current.Profile?.UserId == before.Profile?.UserId, "STORAGE_CONFLICT");
                var (committed, _) = await store.ReplaceAsync(platform, before, next, snapshot.Revision, CancellationToken.None).ConfigureAwait(false);
                Transition(platform, before, committed);
                return committed;
            }, op.Token).WaitAsync(op.Token).ConfigureAwait(false);
            object identity;
            lock (gate) { Guard(op); var state = states[platform]; state.Identity = new(); identity = state.Identity; state.Revoked = false; state.Current = null; state.Verified = null; FenceDetailsLocked(platform); }
            await DeleteDetailsCacheAsync(platform).ConfigureAwait(false); CheckCommittedIdentity(platform, identity);
            return saved.Generation;
        }
        finally { Finish(op); }
    }

}
