using System.Text.Json;
using System.Collections.Concurrent;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Recommendations;

/// <summary>Recommendation requests finish naturally; only the active session may commit a new batch.</summary>
public sealed class MusicRecommendationCoordinator(MusicPlatformCatalog catalog, MusicQueueService queue,
    MusicSongService songs, IMusicPlayIntent play, IMusicPlatformSessionSource accounts, IStorageDatabase database,
    Func<Task> enterLoop) : IAsyncDisposable
{
    private MusicRecommendationSession? session;
    private JsonElement? candidateResponse;
    private bool Owns(MusicRecommendationSession active) => !closed && ReferenceEquals(session, active);
    private void Retire(MusicRecommendationSession active)
    {
        active.Active = active.Continue = false;
        prefetchedEntry.TryRemove(active.Id, out _);
        emptyBatches.TryRemove(active.Id, out _);
        if (ReferenceEquals(session, active))
        {
            session = null;
            candidateResponse = null;
        }
    }
    private readonly MusicFmPreferences fmPreferences = new(database);
    private readonly ConcurrentDictionary<Task, byte> operations = new();
    private readonly ConcurrentDictionary<string, int> emptyBatches = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, string> prefetchedEntry = new(StringComparer.Ordinal);
    private bool closed, subscribed;
    private readonly object owner = new();
    public event Action<MusicRecommendationSnapshot>? Changed;
    public event Action<Exception>? Failed;
    public Task<MusicRecommendationSnapshot> GetAsync(string? id = null, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (id is not null && session?.Id != id) throw new RecommendationException("SESSION_NOT_FOUND");
        return Task.FromResult(Snapshot());
    }
    public async Task<MusicRecommendationSnapshot> StartAsync(MusicRecommendationStartRequest request, CancellationToken cancellationToken = default)
    {
        MusicRules.Require(!closed, "CLOSED");
        var previous = session;
        if (previous is not null) Retire(previous);
        var next = new MusicRecommendationSession(request) { Active = false };
        session = next;
        try
        {
            if (previous is not null && previous.Queue?.Source?.Id == previous.Id)
                await queue.SaveRecommendationSessionAsync(null);
            if (!Owns(next)) return Snapshot();
            await PrepareInitialAsync(next, request, cancellationToken);
        }
        catch
        {
            Retire(next);
            next.Checkpoint = null;
            Publish();
            throw;
        }
        if (!Owns(next)) return Snapshot();
        next.Active = true;
        Publish();
        if (next.Request.Play && next.Queue is { CurrentId: { } entry } selected && selected.Source?.Id == next.Id)
        {
            if (next.Checkpoint?.CurrentId == entry) await play.AdoptQueueAsync(selected);
            else await play.SelectAsync(entry);
        }
        return Snapshot();
    }
    private async Task PrepareInitialAsync(MusicRecommendationSession next, MusicRecommendationStartRequest request, CancellationToken cancellationToken)
    {
        if (request.Kind == "fm")
        {
            var account = await accounts.AcquireAsync(request.Platform, cancellationToken);
            if (!Owns(next)) return;
            if (account is not null)
            {
                if (request.Mode is null)
                {
                    var saved = await fmPreferences.ReadAsync(account.UserId, cancellationToken);
                    request = request with { Mode = saved.Mode, Submode = saved.Submode, RuleId = saved.RuleId, TabTagId = saved.TabTagId };
                }
                else await fmPreferences.SaveAsync(account.UserId,
                    new(request.Mode, request.Submode ?? "", request.RuleId ?? "", request.TabTagId ?? ""),
                    () => accounts.IsCurrent(account) && Owns(next),
                    CancellationToken.None);
            }
        }
        if (!Owns(next)) return;
        next.Request = request;
        next.Checkpoint = await queue.ReadQueueAsync(cancellationToken);
        if (!Owns(next)) return;
        await LoadAsync(next, initial: true);
    }
    public async Task<MusicRecommendationSnapshot> NextAsync(string id, CancellationToken cancellationToken = default)
    {
        var active = Require(id);
        await LoadAsync(active, initial: false);
        return Snapshot();
    }
    public async Task<MusicRecommendationSnapshot> SetContinueAsync(string id, bool enabled, CancellationToken cancellationToken = default)
    {
        var active = Require(id);
        if (enabled && !active.Continue)
        {
            await enterLoop();
            if (!Owns(active) || !active.Active) return Snapshot();
        }
        active.Continue = enabled;
        await PersistAsync(active, cancellationToken); Publish(); return Snapshot();
    }
    public async Task<MusicRecommendationSnapshot> ChooseAsync(string id, string candidateId, CancellationToken cancellationToken = default)
    {
        var active = Require(id);
        var candidate = active.Candidates.Single(item => item.Id == candidateId);
        await play.EnqueueAsync([candidate.Song], next: true);
        var snapshot = await queue.ReadQueueAsync();
        if (ReferenceEquals(session, active) && active.Active &&
            snapshot.Entries.FirstOrDefault(item => item.SongId == candidate.Song.SongId) is { } entry &&
            snapshot.CurrentId != entry.EntryId) await play.SelectAsync(entry.EntryId);
        if (Owns(active)) { active.Candidates = []; candidateResponse = null; Publish(); }
        return Snapshot();
    }
    public async Task<MusicRecommendationSnapshot> ReturnAsync(string id, CancellationToken cancellationToken = default)
    {
        var active = Require(id);
        var current = await queue.ReadQueueAsync(cancellationToken);
        if (!Owns(active) || !active.Request.Restore || active.Checkpoint is not { } checkpoint || current.Source?.Id != active.Id)
            throw new RecommendationException("SESSION_NOT_FOUND");
        bool continuing = active.Continue;
        active.Continue = false;
        active.Active = false;
        if (current.CurrentId is { } currentId && !checkpoint.Entries.Any(item => item.EntryId == currentId))
        {
            var currentEntry = current.Entries.FirstOrDefault(item => item.EntryId == currentId);
            if (currentEntry is not null)
            {
                int at = checkpoint.CurrentId is { } oldId ? Array.FindIndex(checkpoint.Entries, item => item.EntryId == oldId) + 1 : checkpoint.Entries.Length;
                var entries = checkpoint.Entries.Take(at).Concat([currentEntry]).Concat(checkpoint.Entries.Skip(at))
                    .Where(entry => entry.SongId != currentEntry.SongId || entry.EntryId == currentId).ToArray();
                var ids = entries.Select(entry => entry.EntryId).ToHashSet();
                checkpoint = checkpoint with { Entries = entries, Priority = checkpoint.Priority.Where(ids.Contains).ToArray(),
                    CurrentId = currentId, Serial = Math.Max(checkpoint.Serial, current.Serial) };
            }
        }
        if (current.CurrentId is { } playing)
            checkpoint = checkpoint with { CurrentId = playing, Priority = checkpoint.Priority.Where(item => item != playing).ToArray() };
        MusicQueueStateRecord restored;
        try
        {
            restored = await queue.SaveRecommendationStateAsync(current.Revision, checkpoint, null, [new(active.Id, null)], cancellationToken);
        }
        catch
        {
            if (Owns(active)) { active.Active = true; active.Continue = continuing; Publish(); }
            throw;
        }
        if (!Owns(active)) return Snapshot();
        Retire(active);
        await play.AdoptQueueAsync(restored);
        Publish(); return Snapshot();
    }
    public async Task<MusicRecommendationSnapshot> CancelAsync(string id, CancellationToken cancellationToken = default)
    {
        Retire(Require(id));
        await queue.SaveRecommendationSessionAsync(null, cancellationToken);
        Publish(); return Snapshot();
    }
    public MusicRecommendationFeedback? GetFeedback(string entryId)
    { lock (owner) return session is { Active: true } active ? active.Feedback.GetValueOrDefault(entryId) : null; }
    public void Invalidate(string? platform = null)
    { lock (owner) if (session is { } active && (platform is null || active.Request.Platform == platform)) { Retire(active); _ = queue.SaveRecommendationSessionAsync(null); Publish(); } }
    private void QueueChanged(MusicQueueStateRecord saved)
    {
        lock (owner)
        {
            if (session is not { Active: true } active) return;
            bool replaced = active.Queue?.Source?.Id == active.Id
                ? saved.Source?.Id != active.Id
                : active.Queue?.CurrentId != saved.CurrentId;
            if (replaced || saved.Entries.Length == 0)
            { Retire(active); _ = queue.SaveRecommendationSessionAsync(null); Publish(); return; }
            if (saved.Source?.Id == active.Id) active.Queue = saved;
        }
    }
    public void ObservePlayback(MusicRecommendationPlaybackState state)
    {
        lock (owner)
        {
            if (session is not { Active: true } active || !state.HasStarted ||
                active.Queue is not { } current || current.CurrentId != state.EntryId || current.Source?.Id != active.Id) return;
            if (!active.Started) { active.Started = true; Publish(); }
            MaybePrefetch(active);
        }
    }
    /// <summary>Non-blocking lookahead while fewer than three unplayed roaming entries remain.</summary>
    private void MaybePrefetch(MusicRecommendationSession active)
    {
        if (!active.Started || !active.Continue || active.Exhausted || active.Candidates.Length > 0 || active.Flight is { IsCompleted: false }) return;
        if (active.Queue is not { CurrentId: { } currentId } queue) return;
        if (prefetchedEntry.GetValueOrDefault(active.Id) == currentId) return;
        int index = Array.FindIndex(queue.Entries, item => item.EntryId == currentId);
        if (index < 0 || queue.Source?.Id != active.Id) return;
        int remaining = queue.Entries.Length - index - 1;
        if (active.Request.Kind == "fm" ? remaining >= 3 : remaining != 0) return;
        prefetchedEntry[active.Id] = currentId;
        _ = LoadAsync(active, initial: false);
    }
    internal Task RetireContinueAsync() => session is { Active: true, Continue: true } active
        ? SetContinueAsync(active.Id, false) : Task.CompletedTask;
    private Task LoadAsync(MusicRecommendationSession active, bool initial)
    {
        lock (owner)
        {
            if (active.Flight is { IsCompleted: false } flight) return flight;
            var task = LoadCoreAsync(active, initial); active.Flight = task; operations.TryAdd(task, 0);
            _ = task.ContinueWith(done => { _ = done.Exception; operations.TryRemove(task, out _); }, TaskScheduler.Default);
            return task;
        }
    }
    private async Task LoadCoreAsync(MusicRecommendationSession active, bool initial)
    {
        active.Loading = true; Publish();
        try
        {
            var request = active.Request;
            var mode = request.Mode switch { "familiar" => MusicFmMode.Familiar, "explore" => MusicFmMode.Explore,
                "puzzle" => MusicFmMode.Puzzle, "scene" => MusicFmMode.Scene, _ => MusicFmMode.Default };
            if (!initial && (!active.Continue || await queue.GetPlaybackModeAsync() != 1 ||
                !Owns(active) || !active.Active || !active.Continue)) return;
            var response = request.Kind switch
            {
                "fm" => await catalog.FmAsync(new(request.Platform, mode, request.Submode ?? "", RuleId: request.RuleId, TabTagId: request.TabTagId, UnplaySongIds: active.Attempted.ToArray())),
                "similar" => await catalog.SimilarAsync(new(request.Platform, request.SourceIds ?? [], request.SourceType ?? "song", active.Attempted.ToArray())),
                "heartbeat" => await catalog.HeartbeatAsync(new(request.Platform, request.Entry == "favorites" ? MusicHeartbeatEntry.Favorites : MusicHeartbeatEntry.CurrentSong,
                    active.HeartbeatSongId ?? request.SongId, active.Heartbeat?.PlaylistId ?? request.PlaylistId, active.Heartbeat)),
                _ => await catalog.QueueRecommendationsAsync(new(request.Platform, request.SongId ?? "", active.Offset))
            };
            if (!Owns(active) || !initial && !active.Active) return;
            var records = response.GetProperty("items").EnumerateArray().Select(item => NativeMusicSong.Normalize(MusicNodeSongCodec.ReadSong(item)))
                .Where(item => active.Attempted.Add(RecommendationJson.NativeId(item))).ToArray();
            var seed = initial && active.Checkpoint is { } original && request.Kind is ("queue" or "heartbeat")
                ? original.Entries.FirstOrDefault(item => item.EntryId == (request.SeedEntryId ?? original.CurrentId)) : null;
            if (seed is not null)
            {
                var seedSong = await songs.ReadSongAsync(seed.SongId);
                if (seedSong is null || request.Kind == "heartbeat" && request.Entry == "favorites" ||
                    RecommendationJson.NativeId(seedSong) != request.SongId) seed = null;
                else records = records.Where(item => RecommendationJson.NativeId(item) != request.SongId).ToArray();
            }
            if (initial && request.Kind == "heartbeat" && seed is null)
            {
                var entrySong = response.GetProperty("entrySong");
                if (entrySong.ValueKind == JsonValueKind.Null) throw new RecommendationException("EMPTY_RECOMMENDATIONS");
                var first = NativeMusicSong.Normalize(MusicNodeSongCodec.ReadSong(entrySong));
                string firstId = RecommendationJson.NativeId(first);
                active.Attempted.Add(firstId);
                records = new[] { first }.Concat(records.Where(item => RecommendationJson.NativeId(item) != firstId)).ToArray();
            }
            active.Offset = request.Kind == "queue" && response.TryGetProperty("offset", out var offset) && offset.ValueKind == JsonValueKind.Number && offset.TryGetInt32(out var parsedOffset) ? parsedOffset : active.Offset + records.Length;
            bool upstreamExhausted = request.Kind == "queue" && !response.GetProperty("hasMore").GetBoolean();
            if (records.Length == 0)
            {
                int empty = emptyBatches.AddOrUpdate(active.Id, 1, (_, count) => count + 1);
                active.Exhausted = upstreamExhausted || empty >= 2;
            }
            else
            {
                emptyBatches.TryRemove(active.Id, out _);
                active.Exhausted = upstreamExhausted;
            }
            if (request.Kind == "heartbeat" && response.TryGetProperty("context", out var context))
            {
                if (context.TryGetProperty("playlistId", out var playlist) && context.TryGetProperty("startMusicId", out var start) && context.TryGetProperty("accountId", out var account) && context.TryGetProperty("count", out var count))
                    active.Heartbeat = new(playlist.GetString()!, start.GetString()!, account.GetString()!, count.GetInt64());
                active.HeartbeatSongId = records.LastOrDefault() is { } last ? RecommendationJson.NativeId(last) : context.TryGetProperty("songId", out var songId) ? songId.GetString() : null;
            }
            if (!Owns(active) || !initial && !active.Active) return;
            if (records.Length == 0)
            {
                if (initial) throw new RecommendationException("EMPTY_RECOMMENDATIONS");
                await PersistAsync(active, CancellationToken.None); Publish(); return;
            }
            var adopted = await songs.AdoptSongsAsync(records, durable: false);
            if (!Owns(active) || !initial && !active.Active) return;
            var snapshot = await queue.ReadSnapshotAsync();
            var before = snapshot.Queue;
            if (!Owns(active) || !initial && !active.Active) return;
            if (initial && active.Checkpoint is { } checkpoint && before.Revision != checkpoint.Revision)
                throw new RecommendationException("STALE_QUEUE");
            if (!initial && before.Source?.Id != active.Id) { Retire(active); Publish(); return; }
            bool preview = initial && request.Kind == "queue" && (!active.Continue || !request.Restore);
            if (preview || !initial && (!active.Continue || snapshot.Mode != 1))
            {
                active.Queue = before;
                active.Candidates = adopted.Select(item => new MusicRecommendationCandidateSnapshot(Guid.NewGuid().ToString("D"), item)).ToArray();
                candidateResponse = response.Clone();
                return;
            }
            if (initial && active.Continue && snapshot.Mode != 1)
            {
                await enterLoop();
                if (!Owns(active)) return;
            }
            await CommitBatchAsync(active, before, adopted, response, initial, seed);
        }
        catch (Exception error) { if (Owns(active) && (initial || active.Active)) Failed?.Invoke(error); throw; }
        finally { active.Loading = false; if (Owns(active)) Publish(); }
    }
    private async Task<string?> CommitBatchAsync(MusicRecommendationSession active, MusicQueueStateRecord before,
        MusicSongRecord[] adopted, JsonElement response, bool initial, MusicQueueEntryRecord? seed)
    {
        var request = active.Request;
        long serial = before.Serial;
        var playContext = MusicPlayContextRecord.Empty with { SourceTitle = request.Kind == "fm" ? "私人漫游" : "推荐",
            SourcePlatform = request.Platform, SourceType = request.Kind,
            SourceId = active.Heartbeat?.PlaylistId ?? request.SongId ?? active.Id };
        var seen = initial ? new HashSet<string>() : before.Entries.Select(item => item.SongId).ToHashSet();
        if (seed is not null) seen.Add(seed.SongId);
        adopted = adopted.Where(song => seen.Add(song.SongId)).ToArray();
        if (adopted.Length == 0 && !initial) return null;
        var added = adopted.Select(item => new MusicQueueEntryRecord("entry-" + checked(++serial), item.SongId, playContext)).ToArray();
        var source = new MusicQueueSourceRecord(active.Id, request.Kind == "fm" ? "私人 FM" : "推荐", request.Kind, request.Platform);
        var retained = seed is not null ? new[] { seed } : [];
        var next = before with { CurrentId = initial ? seed?.EntryId ?? added[0].EntryId : before.CurrentId, Serial = serial, Source = source,
            Entries = initial ? retained.Concat(added).ToArray() : before.Entries.Concat(added).ToArray(),
            Priority = initial ? [] : before.Priority };
        var stored = new MusicRecommendationSessionRecord(active.Id, request.Kind, request.Platform, request.SourceType ?? "song",
            request.SongId ?? "", request.SongId ?? "", request.Restore, active.Continue, active.Exhausted, active.Offset, active.Batch + 1,
            active.Started, request.Restore ? active.Id : "", request.Entry, active.Heartbeat?.PlaylistId,
            active.Heartbeat?.StartMusicId, active.HeartbeatSongId, false, active.Heartbeat?.Count, active.Heartbeat?.AccountId,
            request.SourceIds ?? [], active.Attempted.ToArray());
        var feedback = added.Select((admitted, index) => new MusicRecommendationFeedback(active.Id,
                stored.Batch.ToString(System.Globalization.CultureInfo.InvariantCulture),
                admitted.EntryId, request.Platform, request.Kind, "official", request.SourceType ?? "song", request.SongId ?? "",
                request.Kind, request.Mode ?? "default", request.Submode ?? "", !initial, request.Entry == "home")
            {
                Context = response.TryGetProperty("context", out var provenanceContext) ? provenanceContext.Clone() : null,
                Metadata = response.TryGetProperty("recommendations", out var provenance) && provenance.ValueKind == JsonValueKind.Array
                    ? provenance.EnumerateArray().FirstOrDefault(item => item.GetProperty("id").GetString() ==
                        RecommendationJson.NativeId(adopted[index])) is { ValueKind: JsonValueKind.Object } metadata
                        ? metadata.Clone() : null : null
            }).ToArray();
        var saved = await queue.SaveRecommendationStateAsync(before.Revision, next, stored,
            initial && request.Restore ? [new(active.Id, new(active.Id, active.Checkpoint!, [], []))] : []);
        active.Batch = stored.Batch;
        active.Queue = saved;
        lock (owner)
            foreach (var item in feedback) active.Feedback[item.EntryId] = item;
        return added.FirstOrDefault()?.EntryId ?? seed!.EntryId;
    }
    /// <summary>Restores the durable session/checkpoint without starting transport or issuing new recommendations.</summary>
    public async Task InitializeAsync(CancellationToken cancellationToken = default)
    {
        if (!subscribed) { queue.QueueChanged += QueueChanged; subscribed = true; }
        var snapshot = await queue.ReadSnapshotAsync(cancellationToken);
        if (session is not null || snapshot.RecommendationSession is not { } saved || closed) return;
        var request = new MusicRecommendationStartRequest(saved.Kind, saved.Platform, SourceIds: saved.SourceIds,
            SourceType: saved.SourceType, Entry: saved.HeartbeatEntry, SongId: saved.Seed, Restore: saved.Restore,
            Continue: saved.ContinueEnabled, Play: false);
        MusicPlatformSession? heartbeatOwner = null;
        if (request.Kind == "fm" && await accounts.AcquireAsync(request.Platform, cancellationToken) is { } owner)
        {
            heartbeatOwner = owner;
            var selection = await fmPreferences.ReadAsync(owner.UserId, cancellationToken);
            request = request with { Mode = selection.Mode, Submode = selection.Submode, RuleId = selection.RuleId, TabTagId = selection.TabTagId };
        }
        if (session is not null || closed) return;
        var activeAccount = heartbeatOwner ?? await accounts.AcquireAsync(request.Platform, cancellationToken);
        if (saved.HeartbeatAccountId is { } heartbeatAccountId && (activeAccount is null || activeAccount.UserId != heartbeatAccountId) ||
            saved.HeartbeatPlaylistId is not null && snapshot.Queue.Source?.Id != saved.SessionId)
        { await queue.SaveRecommendationSessionAsync(null, cancellationToken); return; }
        var checkpoint = snapshot.RecommendationCheckpoints.FirstOrDefault(item => item.CheckpointId == saved.CheckpointId)?.Queue;
        var restored = new MusicRecommendationSession(request, checkpoint) { Id = saved.SessionId,
            Queue = snapshot.Queue, Offset = saved.OffsetVal, Batch = saved.Batch,
            Started = saved.RecommendationStarted, Exhausted = saved.Exhausted };
        restored.Attempted.UnionWith(saved.Attempted);
        if (saved.HeartbeatPlaylistId is { } playlist && saved.HeartbeatStartMusicId is { } start && saved.HeartbeatAccountId is { } account)
            restored.Heartbeat = new(playlist, start, account, saved.HeartbeatCount ?? 0);
        restored.HeartbeatSongId = saved.HeartbeatSongId;
        session = restored; Publish();
    }
    public async Task<string?> TryConsumeTailAsync(string currentEntryId)
    {
        if (session is not { Active: true, Continue: true } active) return null;
        var snapshot = await queue.ReadSnapshotAsync();
        var current = snapshot.Queue;
        if (!Owns(active) || !active.Active || !active.Continue || snapshot.Mode != 1 ||
            current.CurrentId != currentEntryId || current.Source?.Id != active.Id ||
            current.Priority.Length != 0 || current.Entries.LastOrDefault()?.EntryId != currentEntryId) return null;
        if (active.Candidates.Length > 0 && candidateResponse is { } response)
        {
            var batch = active.Candidates;
            var entry = await CommitBatchAsync(active, current, batch.Select(item => item.Song).ToArray(), response, false, null);
            if (!Owns(active) || !active.Active || !ReferenceEquals(active.Candidates, batch)) return null;
            active.Candidates = [];
            candidateResponse = null;
            Publish();
            return active.Continue ? entry : null;
        }
        if (active.Exhausted) { active.Continue = false; await PersistAsync(active, CancellationToken.None); Publish(); return null; }
        MaybePrefetch(active);
        return null;
    }
    public Task<string?> AdvanceRestrictedAsync(string currentEntryId) => AdvanceAsync(currentEntryId, allowBeforeTail: true);
    public Task PrepareSearchDirectAsync(MusicSongRecord song) => StartAsync(new("queue", "wy", SongId: NativeMusicSong.InfoId(song.Sources.First(item => item.Platform == "wy")), Restore: false, Continue: false, Play: false));
    /// <summary>Called before normal queue stepping; extends the active queue and returns the first newly appended entry.</summary>
    public async Task<string?> AdvanceAsync(string entryId, bool allowBeforeTail = false)
    {
        if (session is not { Active: true, Continue: true, Exhausted: false } active) return null;
        var current = await queue.ReadQueueAsync();
        if (!Owns(active) || !active.Active || !active.Continue || current.CurrentId != entryId || current.Source?.Id != active.Id) return null;
        if (!allowBeforeTail && current.Entries.LastOrDefault()?.EntryId != entryId) return null;
        int priorCount = current.Entries.Length;
        await LoadAsync(active, initial: false);
        var next = await queue.ReadQueueAsync();
        if (!Owns(active) || !active.Active || !active.Continue || next.Source?.Id != active.Id || next.CurrentId != entryId) return null;
        return next.Entries.Length > priorCount ? next.Entries[priorCount].EntryId : null;
    }
    /// <summary>True when the queue's active source is this coordinator's continuing recommendation session.</summary>
    public bool IsRecommendationContinueActive(string? queueSourceId) =>
        session is { Active: true, Continue: true } active && string.Equals(active.Id, queueSourceId, StringComparison.Ordinal);
    private async Task PersistAsync(MusicRecommendationSession active, CancellationToken token)
    {
        var current = await queue.ReadQueueAsync(token);
        if (!Owns(active) || !active.Active || current.Source?.Id != active.Id) return;
        var stored = new MusicRecommendationSessionRecord(active.Id, active.Request.Kind, active.Request.Platform,
            active.Request.SourceType ?? "song", active.Request.SongId ?? "", active.Request.SongId ?? "",
            active.Request.Restore, active.Continue, active.Exhausted, active.Offset, active.Batch, active.Started,
            active.Request.Restore ? active.Id : "", active.Request.Entry, active.Heartbeat?.PlaylistId,
            active.Heartbeat?.StartMusicId, active.HeartbeatSongId, false, active.Heartbeat?.Count, active.Heartbeat?.AccountId,
            active.Request.SourceIds ?? [], active.Attempted.ToArray());
        active.Queue = await queue.SaveRecommendationStateAsync(current.Revision, current, stored, [], token);
    }
    private MusicRecommendationSession Require(string id) => session is { Active: true } active && active.Id == id ? active : throw new RecommendationException("SESSION_NOT_FOUND");
    private MusicRecommendationSnapshot Snapshot()
    {
        lock (owner)
        {
        var active = session; var request = active?.Request;
        return new(active?.Id ?? "", active?.Batch ?? 0, request?.Kind ?? "", request?.Platform ?? "", active?.Active == true,
            active?.Loading == true ? "loading" : "ready", active?.Loading == true, active?.Active == true && active.Continue, request?.Play == true,
            "", active?.Batch ?? 0, request?.Restore == true && active?.Checkpoint is not null && active.Active && active.Queue?.Source?.Id == active.Id,
            active?.Queue?.Revision ?? 0, active?.Queue?.CurrentId ?? "", "", active?.Queue?.Entries.Length ?? 0, 0,
            active?.Candidates ?? [], active?.Exhausted == true, request?.SourceType ?? "", request?.SongId ?? "", active?.Started == true,
            active?.Offset ?? 0, active?.Heartbeat?.PlaylistId ?? "", request?.Mode ?? "default", request?.Submode ?? "", request?.RuleId ?? "", request?.TabTagId ?? "", request?.OriginKey);
        }
    }
    private void Publish() => Changed?.Invoke(Snapshot());
    public async Task PrepareShutdownAsync(CancellationToken token = default)
    { closed = true; if (session is { } active) Retire(active); await Task.WhenAll(operations.Keys.ToArray()).WaitAsync(token); }
    public async ValueTask DisposeAsync() { if (subscribed) queue.QueueChanged -= QueueChanged; await PrepareShutdownAsync(); }
}
