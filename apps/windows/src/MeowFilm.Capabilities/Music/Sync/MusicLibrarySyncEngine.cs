// SPDX-License-Identifier: GPL-3.0-only
// Native implementation derived from the fixed iWebPlus b900c259 collection behavior.
using MeowFilm.Capabilities.Accounts;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities.Sync;

internal sealed partial class MusicLibrarySyncEngine(MusicCollectionService owner, MusicSongService songService, MusicExclusionService exclusions, MusicAccountOwner sessions,
    MusicPlatformClient client, Action roundGuard, CancellationToken token)
{
    private MusicCollectionSyncSnapshot snapshot = null!;
    private MusicLibraryAreaRecord library = null!;
    private MusicLibrarySyncStateRecord state = null!;
    private readonly Dictionary<string, MusicSyncAdapter> adapters = [];
    private readonly Dictionary<string, MusicPlatformSession> leases = [];
    private readonly List<MusicSyncIssueRecord> issues = [];
    private readonly HashSet<string> issueKeys = [];
    private (HashSet<(string SongId, string Provider, string Platform)> ProviderPlatforms,
        HashSet<(string SongId, string SourceKey, string Platform)> RecordingKeys) exclusionSnapshot = ([], []);

    private bool IsSourceExcluded(string songId, string platform, string? sourceKey) =>
        exclusionSnapshot.ProviderPlatforms.Contains((songId, "official", platform)) ||
        !string.IsNullOrEmpty(sourceKey) && exclusionSnapshot.RecordingKeys.Contains((songId, sourceKey, platform));

    private static string BindingKey(MusicCollectionBindingRecord b) =>
        MusicCollectionService.BindingKey(b.Platform, b.AccountId, b.RemoteId);
    private static string BindingKey(string platform, string account, string id) =>
        MusicCollectionService.BindingKey(platform, account, id);

    private bool Enabled(string platform, string kind) =>
        state.Platforms.TryGetValue(platform, out var p) && (kind == "favorites" ? p.Favorites : p.Playlists);

    private string[] Kinds(string platform) => state.Platforms.TryGetValue(platform, out var p)
        ? (p.Playlists ? ["favorites", "playlist"] : p.Favorites ? ["favorites"] : []) : [];

    private void GuardLeases()
    {
        token.ThrowIfCancellationRequested(); roundGuard();
        foreach (var lease in leases.Values) MusicRules.Require(sessions.IsCurrent(lease), "STALE_SESSION");
    }

    private async Task Guard()
    {
        GuardLeases();
        await owner.CheckLibrarySyncAsync(snapshot, token).ConfigureAwait(false);
    }

    private async Task Save()
    {
        await Guard().ConfigureAwait(false);
        snapshot = await owner.CommitLibrarySyncAsync(snapshot, library, state, token).ConfigureAwait(false);
        library = snapshot.Library;
        state = snapshot.State;
    }

    private async Task<Dictionary<string, string>> AdoptMembers(IEnumerable<SyncMember> members)
    {
        var items = members.ToArray();
        var map = new Dictionary<string, string>(StringComparer.Ordinal);
        if (items.Length == 0) return map;
        var songs = items.Select(member => (member.Song, member.HasMetadata)).ToArray();
        await Guard().ConfigureAwait(false);
        snapshot = await owner.AdoptLibrarySyncSongsAsync(snapshot, songs, token).ConfigureAwait(false);
        GuardLeases();
        // Preserve unsaved membership/journal edits. Songs remain in the repository,
        // not in checkpoint snapshots.
        var sources = items.SelectMany(member => member.Song.Sources).DistinctBy(source => source.SourceKey).ToArray();
        if (sources.Length > 0)
        {
            var resolved = await songService.FindSourceSongsAsync(sources, token).ConfigureAwait(false);
            foreach (var (songId, song) in resolved)
                foreach (var source in song.Sources)
                    map[source.SourceKey] = songId;
        }
        return map;
    }

    private MusicCollectionRecord Collection(string id) => library.Collections.Single(c => c.CollectionId == id);
    private MusicCollectionBindingRecord Binding(string cid, string key) => Collection(cid).Bindings.Single(b => BindingKey(b) == key);

    private void ReplaceCollection(MusicCollectionRecord updated)
    {
        var list = library.Collections.ToArray();
        int idx = Array.FindIndex(list, c => c.CollectionId == updated.CollectionId);
        list[idx] = updated;
        library = library with { Collections = list };
    }

    private void ReplaceBinding(string cid, string key, MusicCollectionBindingRecord updated)
    {
        var c = Collection(cid);
        var bindings = c.Bindings.ToArray();
        int idx = Array.FindIndex(bindings, b => BindingKey(b) == key);
        bindings[idx] = updated;
        ReplaceCollection(c with { Bindings = bindings });
    }

    private void SetAccount(string platform, string accountId)
    {
        var next = new Dictionary<string, string>(library.Accounts, StringComparer.Ordinal) { [platform] = accountId };
        library = library with { Accounts = next };
    }

    private void Status(string phase, string code = "") =>
        state = state with
        {
            StatusPhase = phase,
            StatusCode = code,
            StatusAtMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            Issues = issues.ToArray()
        };

    private void Issue(string platform, string cid, string code)
    {
        if (issueKeys.Add(platform + "\n" + cid + "\n" + code))
            issues.Add(new MusicSyncIssueRecord(platform, cid, code));
    }

    internal static string Error(Exception error) => error switch
    {
        MusicLibraryException e => e.Code,
        MusicPlatformException e => e.Code,
        MusicSyncWriteException e => e.Code,
        OperationCanceledException => "CANCELLED",
        _ => MusicErrors.ErrorCode(error) ?? "SYNC_FAILED"
    };

    private static bool Fatal(Exception e) => Error(e) is "CANCELLED" or "STALE_SESSION" or "CLOSED" or "SYNC_SUPERSEDED" or
        "STORAGE_CONFLICT" or "PENDING_WRITE" or "AUTH_REQUIRED" or "FORBIDDEN" or "CONFIRMATION_REQUIRED";

    private readonly Dictionary<string, SyncDirectory> pulls = [];
    private OverwriteExecutionPlan? overwrite;

    private async Task Initialize(CancellationToken readToken)
    {
        snapshot = await owner.ReadLibrarySyncAsync(readToken).ConfigureAwait(false);
        library = snapshot.Library;
        state = snapshot.State;
    }

    private void SetPlatform(string platform, MusicSyncPlatformRecord row) =>
        state = state with { Platforms = new Dictionary<string, MusicSyncPlatformRecord>(state.Platforms) { [platform] = row } };

    private async Task<MusicSyncAdapter> Acquire(string platform, bool requireSelection = true)
    {
        if (adapters.TryGetValue(platform, out var existing)) return existing;
        roundGuard();
        var lease = await sessions.AcquireSettledAsync(platform, token).ConfigureAwait(false);
        MusicRules.Require(lease is not null && sessions.IsCurrent(lease) && lease.Platform == platform, "AUTH_REQUIRED");
        MusicRules.Require(lease.IsValidated, "VERIFICATION_REQUIRED");
        MusicRules.Require(!library.Accounts.TryGetValue(platform, out var bound) || bound == lease.UserId, "ACCOUNT_REBIND_REQUIRED");
        if (requireSelection)
        {
            var row = state.Platforms[platform];
            MusicRules.Require(row.AccountId == lease.UserId && row.AccountScope == lease.Scope, "ACCOUNT_REPLACED");
        }
        leases[platform] = lease;
        return adapters[platform] = new(lease, client, Guard, GuardLeases, token);
    }

    internal async Task<MusicLibrarySyncResult> RunAsync(MusicSyncTriggerScope? trigger = null, string? download = null)
    {
        // A durable overwrite may need revocation even if cancellation wins before the first read.
        await Initialize(CancellationToken.None);
        try
        {
            if (download is not null) return await Download(await Acquire(download, false));
            if (state.Pending is { } pending)
            {
                MusicRules.Require(Enabled(pending.Platform, PendingKind(pending)), "PENDING_TARGET_DISABLED");
                await Acquire(pending.Platform);
                await RecoverPending();
                if (pending.FromOverwrite)
                    return MusicLibrarySyncResult.FromSnapshot(snapshot) with { Ok = false };
                trigger = new MusicSyncTriggerScope.Full();
            }
            var authorization = state.Platforms.FirstOrDefault(p =>
                p.Value.OverwriteFavoritesDigest is not null || p.Value.OverwritePlaylistsDigest is not null);
            if (authorization.Value is not null)
                await ExecuteOverwrite(await Acquire(authorization.Key), authorization.Value);
            else if (trigger is MusicSyncTriggerScope.OrderOnly order)
            {
                try { await OrderOnly(order.CollectionId); }
                catch (Exception error) when (Error(error) == "REMOTE_CHANGED" && state.Pending is null)
                {
                    pulls.Clear();
                    await Synchronize(null);
                }
            }
            else await Synchronize((trigger as MusicSyncTriggerScope.SubscriptionsOnly)?.Platforms);

            if (adapters.Count == 0) return MusicLibrarySyncResult.FromSnapshot(snapshot) with { LocalOnly = true };
            Status(issues.Count == 0 ? "synced" : "partial");
            await Save();
            DebugLog.Info(DebugCategories.MusicLibrary, "sync", "sync_round_done",
                new { phase = state.StatusPhase, issues = issues.Count });
            return MusicLibrarySyncResult.FromSnapshot(snapshot);
        }
        catch (Exception error)
        {
            string code = Error(error);
            bool hasOverwrite = snapshot.State.Platforms.Values.Any(p => p.OverwriteFavoritesDigest != null || p.OverwritePlaylistsDigest != null);
            string phase = !hasOverwrite && code is ("SYNC_SUPERSEDED" or "STALE_SESSION" or "CANCELLED") ? "superseded" : "blocked";
            if (download is null && code != "CONFIRMATION_REQUIRED")
            {
                // Never persist partially merged data or an in-memory, uncommitted fence on failure.
                state = snapshot.State;
                foreach (var (platform, row) in state.Platforms)
                    if (row.OverwriteFavoritesDigest != null || row.OverwritePlaylistsDigest != null)
                        SetPlatform(platform, RevokeOverwrite(platform, row, state.Pending));
                Status(phase, code);
                state = await owner.SaveSyncLedgerAsync(snapshot.State.Revision, _ => state);
                snapshot = snapshot with { State = state };
            }
            DebugLog.Warn(DebugCategories.MusicLibrary, "sync", "sync_round_failed", new { phase, code });
            return MusicLibrarySyncResult.FromSnapshot(snapshot) with { Ok = false, Code = code, Phase = phase };
        }
    }

    private static string PendingKind(MusicSyncPendingRecord pending) =>
        pending.CollectionId == "favorites" ? "favorites" : "playlist";

    internal static MusicSyncPlatformRecord RevokeOverwrite(string platform, MusicSyncPlatformRecord row, MusicSyncPendingRecord? pending)
    {
        bool fenced = pending is { FromOverwrite: true } && pending.Platform == platform;
        return row with
        {
            Favorites = row.Favorites && (row.OverwriteFavoritesDigest is null || fenced && PendingKind(pending!) == "favorites"),
            Playlists = row.Playlists && (row.OverwritePlaylistsDigest is null || fenced && PendingKind(pending!) == "playlist"),
            OverwriteFavoritesDigest = null, OverwritePlaylistsDigest = null
        };
    }

    private async Task Synchronize(string[]? subscriptions)
    {
        var targets = new List<string>();
        foreach (string platform in MusicCollectionService.SyncPlatforms)
        {
            if (subscriptions is null ? Kinds(platform).Length == 0 : !subscriptions.Contains(platform) || !Enabled(platform, "playlist")) continue;
            targets.Add(platform);
        }
        if (targets.Count == 0) return;
        var targetAdapters = new MusicSyncAdapter[targets.Count];
        for (int i = 0; i < targets.Count; i++)
            targetAdapters[i] = await Acquire(targets[i]);
        var pullTasks = new Task<SyncDirectory>[targets.Count];
        for (int i = 0; i < targets.Count; i++)
        {
            string platform = targets[i];
            var adapter = targetAdapters[i];
            pullTasks[i] = subscriptions is null ? adapter.ReadAsync(Kinds(platform)) : ReadSubscriptions(adapter);
        }
        var results = await Task.WhenAll(pullTasks).ConfigureAwait(false);
        for (int i = 0; i < targets.Count; i++)
        {
            string platform = targets[i];
            var pull = results[i];
            if (subscriptions is null) Validate(pull, targetAdapters[i]);
            pulls[platform] = pull;
        }
        if (pulls.Count == 0) return;
        DebugLog.Info(DebugCategories.MusicLibrary, "sync", "sync_round_start", new { platforms = pulls.Keys.ToArray() });
        await Guard();
        if (subscriptions is null)
        {
            await ProtectPull();
            exclusionSnapshot = await exclusions.ReadSyncExclusionSnapshotAsync(token);
            var adopted = await AdoptMembers(pulls.SelectMany(p => p.Value.Collections.Where(r => !Suppressed(p.Key, p.Value.AccountId, r.Id))).SelectMany(r => r.Members));
            await Merge(pulls, adopted);
            foreach (string platform in pulls.Keys)
                SetPlatform(platform, state.Platforms[platform] with { ApprovedConfirmationToken = null });
            state = state with { Confirmation = null };
            Acknowledge();
        }
        MergeSubscriptions(pulls);
        Status("pushing");
        await Save();
        foreach (var platform in pulls.Keys.ToArray())
        {
            var adapter = adapters[platform];
            if (subscriptions is null)
                foreach (var collection in library.Collections)
                {
                    if (!Enabled(platform, collection.Kind)) continue;
                    try { await Push(collection.CollectionId, adapter); }
                    catch (Exception error) when (!Fatal(error))
                    {
                        Issue(platform, collection.CollectionId, Error(error));
                        if (state.Pending is not null) throw;
                    }
                }
            if (Enabled(platform, "playlist")) await PushSubscriptions(adapter);
        }
        if (subscriptions is null) Acknowledge();
    }

    private async Task ExecuteOverwrite(MusicSyncAdapter adapter, MusicSyncPlatformRecord row)
    {
        string platform = adapter.Platform;
        string kind = row.OverwriteFavoritesDigest != null ? "favorites" : "playlists";
        var kinds = OverwriteKinds(kind);
        var raw = await adapter.ReadAsync(kinds);
        Validate(raw, adapter, kinds: kinds);
        var plan = await BuildOverwritePlanReadOnly(adapter, raw, kind);
        MusicRules.Require(plan.Preview.PlanDigest == (row.OverwriteFavoritesDigest ?? row.OverwritePlaylistsDigest), "CONFIRMATION_EXPIRED");
        await Guard();
        overwrite = plan;
        pulls[platform] = raw;
        var retained = raw.Collections.Where(r => r.Kind == "favorites" ? kind == "favorites" || !row.Favorites :
            plan.Collections.Any(t => t.Remote == r && !t.Delete)).ToArray();
        var adopted = await AdoptMembers(retained.SelectMany(r => r.Members));
        await Merge(new() { [platform] = raw with { Collections = retained } }, adopted);
        if (kind == "playlists") MergeOverwriteSubscriptions(adapter, raw);
        Status("pushing");
        await Save();
        foreach (var target in plan.Collections)
        {
            if (target.Delete)
                await Perform(target.CollectionId, adapter, target.Remote!, "delete", [], []);
            else await PushTarget(adapter, target);
        }
        foreach (var target in plan.Subscriptions)
            await DispatchSubscription(adapter, target.Remote, target.Subscribe);
        MusicRules.Require(state.Pending is null, "PENDING_WRITE");
        SetPlatform(platform, row with { OverwriteFavoritesDigest = null, OverwritePlaylistsDigest = null });
        Acknowledge();
    }

    private async Task OrderOnly(string cid)
    {
        var c = Collection(cid);
        if (c.Deleted || c.Bindings.Length == 0) return;
        foreach (var b in c.Bindings.Where(b => b.Writable && b.Platform != "tx" && Enabled(b.Platform, c.Kind)))
        {
            var adapter = await Acquire(b.Platform);
            var data = await adapter.ReadCollectionAsync(b.RemoteId);
            Validate(data, adapter, b.RemoteId);
            var remote = data.Collections.SingleOrDefault();
            MusicRules.Require(remote is not null && b.Baseline.SequenceEqual(remote.Keys) && b.Name == remote.Name, "REMOTE_CHANGED");
            pulls[b.Platform] = data;
            var bySong = remote.Members.GroupBy(m => b.Map[m.Key]).ToDictionary(g => g.Key, g => g.Select(m => m.Id));
            if (bySong.Keys.Any(id => !c.Order.Contains(id))) throw new MusicLibraryException("REMOTE_CHANGED");
            var desired = c.Order.Where(bySong.ContainsKey).SelectMany(id => bySong[id]).ToArray();
            if (!remote.Ids.SequenceEqual(desired))
                await Perform(cid, adapter, remote, "order", [], desired);
        }
    }

    private bool Suppressed(string platform, string account, string id) =>
        library.SuppressedRemoteCollections.Contains(new(platform, account, id));

    private async Task<MusicLibrarySyncResult> Download(MusicSyncAdapter adapter)
    {
        string platform = adapter.Platform;
        string[] kinds = ["favorites", "playlist"];
        var pull = await adapter.ReadAsync(kinds);
        Validate(pull, adapter, kinds: kinds);
        await Guard();
        var result = await owner.ImportDownloadAsync(snapshot, adopt =>
        {
            GuardLeases();
            SetAccount(platform, adapter.AccountId);
            library = library with { SuppressedRemoteCollections = library.SuppressedRemoteCollections
                .Where(x => x.Platform != platform || x.AccountId != adapter.AccountId).ToArray() };
            foreach (var remote in pull.Collections)
            {
                var key = BindingKey(platform, adapter.AccountId, remote.Id);
                var c = remote.Kind == "favorites" ? Collection("favorites") :
                    library.Collections.SingleOrDefault(c => c.Bindings.Any(b => BindingKey(b) == key)) ?? NewCollection(remote.Name);
                var map = remote.Members.ToDictionary(m => m.Key, m => adopt(m.Song, m.HasMetadata));
                var binding = NewBinding(adapter, remote) with
                {
                    Map = map, Baseline = remote.Keys, Writable = Enabled(platform, remote.Kind)
                };
                var intents = new Dictionary<string, MusicCollectionIntentRecord>(c.Intents);
                foreach (string id in map.Values)
                    if (intents.GetValueOrDefault(id)?.Present == false) intents.Remove(id);
                ReplaceCollection(c with
                {
                    Deleted = false, Order = c.Order.Union(map.Values).ToArray(), Revision = checked(c.Revision + 1),
                    Intents = intents, Bindings = [.. c.Bindings.Where(b => b.Platform != platform), binding]
                });
            }
            ImportSubscriptions(adapter, pull.Subscriptions);
            GuardLeases();
            return library;
        }, token);
        return MusicLibrarySyncResult.FromSnapshot(result) with { Code = "" };
    }

    internal static bool CanRunScheduled(MusicCollectionSyncSnapshot snapshot)
    {
        var s = snapshot.State;
        if (s.Pending is not null || s.Confirmation is not null) return false;
        if (s.StatusPhase is not ("idle" or "synced" or "partial" or "superseded")) return false;
        return MusicCollectionService.SyncPlatforms.Any(platform =>
            s.Platforms.TryGetValue(platform, out var p) && (p.Favorites || p.Playlists));
    }

    private void Validate(SyncDirectory directory, MusicSyncAdapter adapter, string? target = null, string[]? kinds = null)
    {
        MusicRules.Require(directory.AccountId == adapter.AccountId, "IDENTITY_MISMATCH");
        kinds ??= Kinds(adapter.Platform);
        var ids = new HashSet<string>();
        foreach (var r in directory.Collections)
        {
            MusicRules.Require(ids.Add(r.Id) && (target is null ? kinds.Contains(r.Kind) : target == r.Id) &&
                r.Writable && r.Owner == adapter.AccountId && directory.Directory.Any(d => d.Owned && d.Id == r.Id), "INCOMPLETE_PAGE");
            MusicRules.Require(r.Keys.Distinct().Count() == r.Keys.Length, "INVALID_RESPONSE");
        }
        MusicRules.Require(target is not null || !kinds.Contains("favorites") ||
            directory.Collections.Count(r => r.Kind == "favorites") == 1, "FAVORITES_UNCONFIRMED");
    }

    private static MusicCollectionBindingRecord NewBinding(MusicSyncAdapter adapter, SyncRemote r) =>
        new(adapter.Platform, adapter.AccountId, r.Id, r.Writable, r.Name, [],
            new Dictionary<string, string>(StringComparer.Ordinal), r.SystemDefault);

    private MusicCollectionRecord NewCollection(string name)
    {
        long next = library.NextId;
        var created = new MusicCollectionRecord(
            "playlist:" + Guid.NewGuid().ToString("D"), name, "playlist", 0, false, false, false, [], [],
            new Dictionary<string, MusicCollectionIntentRecord>(StringComparer.Ordinal));
        library = library with
        {
            NextId = checked(next + 1),
            Collections = [.. library.Collections, created]
        };
        return created;
    }

    private async Task<string> MergeMember(SyncMember member, IReadOnlyDictionary<string, string>? adopted = null)
    {
        // Pull and readback register every real member source before mapping it.
        // File occurrence keys cannot substitute for this source ownership.
        string sourceKey = NativeMusicSong.SourceKey(member.Song);
        if (adopted is not null && adopted.TryGetValue(sourceKey, out var cached))
            return cached;
        return await songService.FindSourceSongIdAsync(sourceKey, token).ConfigureAwait(false)
            ?? throw new MusicLibraryException("SONG_NOT_FOUND");
    }

    private async Task Merge(Dictionary<string, SyncDirectory> pulls, IReadOnlyDictionary<string, string>? adopted = null)
    {
        var firstBindings = new HashSet<string>(StringComparer.Ordinal);
        foreach (var (platform, pull) in pulls)
        {
            SetAccount(platform, pull.AccountId);
            var directoryIds = pull.Directory.Select(d => d.Id).ToHashSet(StringComparer.Ordinal);
            foreach (var c in library.Collections.ToArray())
            {
                if (c.Kind != "playlist" || !Enabled(platform, "playlist") || overwrite?.Preview.Kind == "favorites") continue;
                bool Missing(MusicCollectionBindingRecord b) => b.Platform == platform && b.AccountId == pull.AccountId &&
                    !directoryIds.Contains(b.RemoteId);
                var remaining = c.Bindings.Where(b => !Missing(b)).ToArray();
                if (remaining.Length != c.Bindings.Length)
                    ReplaceCollection(c with { Bindings = remaining, Deleted = c.Deleted || overwrite is null && remaining.Length == 0,
                        Revision = checked(c.Revision + 1) });
                foreach (var b in remaining.Where(b => b.Platform == platform && !pull.Collections.Any(r => r.Id == b.RemoteId)))
                    if (!c.Deleted) Issue(platform, c.CollectionId, "READ_ONLY");
            }
            foreach (var r in pull.Collections)
            {
                if (Suppressed(platform, pull.AccountId, r.Id)) continue;
                string key = BindingKey(platform, pull.AccountId, r.Id);
                var c = library.Collections.FirstOrDefault(col => col.Bindings.Any(b => BindingKey(b) == key));
                if (c is null)
                {
                    c = r.Kind == "favorites"
                        ? Collection("favorites")
                        : null;
                    c ??= NewCollection(r.Name);
                    ReplaceCollection(c with { Bindings = [.. c.Bindings.Where(b => b.Platform != platform), NewBinding(adapters[platform], r)] });
                    firstBindings.Add(key);
                }
            }
        }

        foreach (var c in library.Collections.ToArray())
        {
            var before = c.Order;
            string nextName = c.Name;
            var sequences = new List<string[]>();
            var removed = new HashSet<string>(StringComparer.Ordinal);
            var added = new HashSet<string>(StringComparer.Ordinal);
            var firstImported = new HashSet<string>(StringComparer.Ordinal);
            var intents = new Dictionary<string, MusicCollectionIntentRecord>(c.Intents, StringComparer.Ordinal);
            var updatedBindings = c.Bindings.ToArray();
            bool anyKnownLocalRename = false;
            var remoteRenames = new List<string>();

            for (int bi = 0; bi < updatedBindings.Length; bi++)
            {
                var b = updatedBindings[bi];
                string platform = b.Platform;
                string key = BindingKey(b);
                if (!pulls.TryGetValue(platform, out var pull)) continue;
                var r = pull.Collections.SingleOrDefault(rem => rem.Id == b.RemoteId);
                if (r is null) continue;
                bool writable = Enabled(platform, c.Kind);
                bool known = !firstBindings.Contains(key) && b.Writable;
                var map = new Dictionary<string, string>(b.Map, StringComparer.Ordinal);
                if (!writable || overwrite is not null || c.Deleted)
                {
                    var ids = new List<string>();
                    foreach (var member in r.Members)
                    {
                        string id = await MergeMember(member, adopted);
                        map[member.Key] = id;
                        ids.Add(id);
                    }
                    updatedBindings[bi] = b with { Name = r.Name, Writable = writable, Baseline = r.Keys, Map = map, SystemDefault = r.SystemDefault };
                    if (!writable && !c.Deleted)
                    {
                        sequences.Add(ids.Distinct().ToArray());
                        if (firstBindings.Contains(key)) firstImported.UnionWith(ids);
                    }
                    continue;
                }
                if (known && c.Kind == "playlist" && b.Name != c.Name) anyKnownLocalRename = true;
                string[] oldKeys = known ? b.Baseline : [];
                if (known && c.Kind == "playlist" && r.Name.Length > 0 && r.Name != b.Name)
                    remoteRenames.Add(r.Name);
                bool Observable(string id) => !intents.TryGetValue(id, out var intent) || !intent.Pending || intent.Origin != "local" ||
                    (intent.Acknowledged?.Contains(key, StringComparer.Ordinal) == true);
                var sequence = new List<string>();
                var sequenceSeen = new HashSet<string>(StringComparer.Ordinal);
                var fresh = new Dictionary<string, string>(StringComparer.Ordinal);
                foreach (var member in r.Members)
                {
                    string id = await MergeMember(member, adopted);
                    fresh[member.Key] = id;
                    if (sequenceSeen.Add(id)) sequence.Add(id);
                }
                var remoteKeys = new HashSet<string>(r.Keys, StringComparer.Ordinal);
                var freshIds = new HashSet<string>(fresh.Values, StringComparer.Ordinal);
                var oldKeySet = new HashSet<string>(oldKeys, StringComparer.Ordinal);
                foreach (string native in oldKeys)
                {
                    if (map.TryGetValue(native, out var id) && id.Length > 0 && !remoteKeys.Contains(native) &&
                        !freshIds.Contains(id) && Observable(id))
                        removed.Add(id);
                }
                foreach (var (native, id) in fresh)
                {
                    if (!oldKeySet.Contains(native) && known && Observable(id)) added.Add(id);
                    map[native] = id;
                }
                if (!known) firstImported.UnionWith(fresh.Values);
                updatedBindings[bi] = b with { Name = r.Name, Writable = r.Writable, Baseline = r.Keys, Map = map, SystemDefault = r.SystemDefault };
                sequences.Add(sequence.ToArray());
            }

            bool conflict = c.RenameConflict;
            if (!conflict && remoteRenames.Count > 0)
            {
                if (anyKnownLocalRename) remoteRenames.Add(c.Name);
                conflict = remoteRenames.Distinct(StringComparer.Ordinal).Count() > 1;
                if (!conflict) nextName = remoteRenames[0];
            }

            foreach (string id in removed.Union(added))
                intents[id] = new MusicCollectionIntentRecord(!removed.Contains(id), true, "remote", []);
            // Only a newly bound collection can bring back an older cancellation.
            // Apply after every existing binding's delta so traversal order cannot change the union.
            foreach (string id in firstImported)
                if (intents.TryGetValue(id, out var intent) && !intent.Present)
                    intents[id] = new MusicCollectionIntentRecord(true, true, "remote", []);

            var order = before;
            if (!c.ManualOrder && sequences.Count > 0) order = MergeOrder(sequences.Aggregate(Array.Empty<string>(), MergeOrder), order);
            else foreach (var sequence in sequences) order = MergeOrder(order, sequence);
            order = order.Where(id => !intents.TryGetValue(id, out var intent) || intent.Present)
                .Concat(intents.Where(p => p.Value.Present).Select(p => p.Key))
                .Distinct(StringComparer.Ordinal).ToArray();

            long rev = before.SequenceEqual(order, StringComparer.Ordinal) && nextName == c.Name && conflict == c.RenameConflict
                ? c.Revision : checked(c.Revision + 1);
            ReplaceCollection(c with { Name = nextName, RenameConflict = conflict, Revision = rev, Order = order, Bindings = updatedBindings, Intents = intents });
        }
    }

    internal static string[] MergeOrder(string[] current, string[] incoming)
    {
        var result = current.Distinct(StringComparer.Ordinal).ToList();
        var seen = result.ToHashSet(StringComparer.Ordinal);
        var input = incoming.Distinct(StringComparer.Ordinal).ToArray();
        string? previous = null;
        for (int i = 0; i < input.Length;)
        {
            if (seen.Contains(input[i])) { previous = input[i++]; continue; }
            var run = new List<string>();
            while (i < input.Length && !seen.Contains(input[i])) run.Add(input[i++]);
            int after = previous is null ? -1 : result.IndexOf(previous);
            int before = i == input.Length ? -1 : result.IndexOf(input[i]);
            result.InsertRange(before > after ? before : after >= 0 ? after + 1 : result.Count, run);
            seen.UnionWith(run);
            previous = run[^1];
        }
        return result.ToArray();
    }

    private void Acknowledge()
    {
        foreach (var c in library.Collections.ToArray())
        {
            var targets = c.Bindings.Where(b => b.Writable && Enabled(b.Platform, c.Kind)).ToArray();
            var bindingPresent = targets.Select(b => b.Baseline
                .Select(k => b.Map.TryGetValue(k, out var mapped) ? mapped : "")
                .Where(songId => songId.Length > 0)
                .ToHashSet(StringComparer.Ordinal)).ToArray();
            var intents = new Dictionary<string, MusicCollectionIntentRecord>(c.Intents, StringComparer.Ordinal);
            foreach (var (id, intent) in c.Intents)
            {
                var ack = new List<string>();
                for (int i = 0; i < targets.Length; i++)
                    if (bindingPresent[i].Contains(id) == intent.Present) ack.Add(BindingKey(targets[i]));
                if (c.Deleted || targets.Length > 0 && ack.Count == targets.Length) intents.Remove(id);
                else intents[id] = intent with { Acknowledged = ack.Order(StringComparer.Ordinal).ToArray() };
            }
            ReplaceCollection(c with { Intents = intents });
        }
    }
}
