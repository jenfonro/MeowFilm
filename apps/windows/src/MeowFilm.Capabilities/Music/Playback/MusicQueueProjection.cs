using System.Collections.ObjectModel;
using System.ComponentModel;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Recommendations;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

public sealed record MusicQueueSurfaceRow(SongRow Song, bool IsCurrent) : INotifyPropertyChanged
{
    public SongRow Song { get; private set; } = Song;

    public bool IsCurrent { get; private set; } = IsCurrent;
    public bool IsPlaying { get; private set; }
    public event PropertyChangedEventHandler? PropertyChanged;
    internal void SetCurrent(bool value) { if (value == IsCurrent) return; IsCurrent = value; PropertyChanged?.Invoke(this, new(nameof(IsCurrent))); }
    internal void SetPlaying(bool value) { if (value == IsPlaying) return; IsPlaying = value; PropertyChanged?.Invoke(this, new(nameof(IsPlaying))); }
    internal void ApplySong(MusicSongRecord record)
    {
        var previous = Song;
        Song = SongRow.FromRecord(record, EntryId);
        if (previous.Title != Song.Title) PropertyChanged?.Invoke(this, new(nameof(Title)));
        if (previous.Artist != Song.Artist) PropertyChanged?.Invoke(this, new(nameof(Artist)));
        if (previous.Cover != Song.Cover) PropertyChanged?.Invoke(this, new(nameof(Cover)));
        if (previous.Duration != Song.Duration) PropertyChanged?.Invoke(this, new(nameof(Duration)));
    }
    public string EntryId => Song.EntryId ?? "";
    public string Title => Song.Title;
    public string Artist => Song.Artist;
    public string Cover => Song.Cover;
    public string Duration => Song.Duration;
}
public sealed record MusicRecommendationCandidate(string SessionId, string Id, SongRow Song)
{
    public string SessionId { get; } = SessionId;
    public string Id { get; } = Id;
    public SongRow Song { get; } = Song;

    public string Title => Song.Title;
    public string Artist => Song.Artist;
    public string Cover => Song.Cover;
    public string Duration => Song.Duration;
}

/// <summary>Incremental queue presentation over stable occurrence IDs; owns no playback resources.</summary>
public sealed class MusicQueueProjection : MusicStateObject, IDisposable
{
    private readonly MusicQueueService queue;
    private readonly MusicSongService songs;
    private readonly MusicCollectionService collections;
    private readonly IMusicPlayIntent play;
    private readonly MusicPlaybackCoordinator playback;
    private readonly MusicRecommendationCoordinator recommendations;
    private readonly OwnerDispatcher dispatcher;
    private MusicQueueStateRecord? state;
    internal async Task InitializeAsync() { state = await queue.ReadQueueAsync(); RaisePropertyChanged(nameof(CurrentEntryId)); RaisePropertyChanged(nameof(QueueSurfaceCountText)); }
    private MusicRecommendationSnapshot? recommendation;
    private bool open;
    public MusicQueueProjection(MusicQueueService queue, MusicSongService songs, MusicCollectionService collections,
        IMusicPlayIntent play, MusicPlaybackCoordinator playback, MusicRecommendationCoordinator recommendations, OwnerDispatcher dispatcher)
    {
        this.queue = queue; this.songs = songs; this.collections = collections; this.play = play;
        this.playback = playback; this.recommendations = recommendations; this.dispatcher = dispatcher;
        queue.QueueChanged += QueueChanged; recommendations.Changed += RecommendationChanged;
        playback.PropertyChanged += PlaybackChanged; songs.SongMetadataChanged += MetadataChanged;
    }
    public event Action<Exception>? Failed;
    public ObservableCollection<MusicQueueSurfaceRow> QueueSurfaceRows { get; } = [];
    public string? CurrentEntryId => state?.CurrentId;
    public ObservableCollection<MusicRecommendationCandidate> RecommendationCandidates { get; } = [];
    public string QueueSurfaceCountText => state is null ? "" : "(" + state.Entries.Length + ")";
    public bool CanClearQueueSurface => QueueSurfaceRows.Count > 0;
    public event EventHandler? ScrollToCurrentRequested;
    public bool HasActiveRecommendation => recommendation?.Active == true;
    public bool HasRecommendationSession => recommendation is { Id.Length: > 0 };
    public bool HasQueueRecommendations => HasActiveRecommendation && recommendation?.Kind == "queue";
    public bool HasRecommendationPanel => HasQueueRecommendations;
    public bool CanChooseRecommendation => HasQueueRecommendations && !RecommendationLoading;
    public bool RecommendationLoading => recommendation?.Loading == true;
    public bool RecommendationContinue => HasActiveRecommendation && recommendation?.Continue == true;
    public bool CanChangeRecommendationContinue => HasActiveRecommendation && !RecommendationLoading;
    public bool CanReturnRecommendation => recommendation?.CanReturn == true;
    public string RecommendationTitle => recommendation?.Kind switch { "fm" => "私人 FM", "heartbeat" => "心动模式", "similar" => "相似推荐", _ => "为你推荐" };
    public bool HasPlaybackFm => HasActiveRecommendation && recommendation?.Kind == "fm";
    public bool HasPlaybackHeartbeat => HasActiveRecommendation && recommendation?.Kind == "heartbeat";
    public string PlaybackFmMode => recommendation?.Mode ?? "default";
    public string PlaybackFmTitle => recommendation?.RuleId is { Length: > 0 } || recommendation?.TabTagId is { Length: > 0 } ? "频道漫游" :
        PlaybackFmMode == "scene" ? PlaybackFmScenes.FirstOrDefault(item => item.Key == PlaybackFmScene)?.Name ?? "私人漫游" :
        PlaybackFmModes.FirstOrDefault(item => item.Key == PlaybackFmMode)?.Name ?? "私人漫游";
    public string PlaybackFmScene => recommendation?.Submode ?? "";
    public string PlaybackFmRuleId => recommendation?.RuleId ?? "";
    public string PlaybackFmTabTagId => recommendation?.TabTagId ?? "";
    public IReadOnlyList<MusicPlaybackChoice> PlaybackFmModes => MusicRecommendationSession.PlaybackFmModes;
    public IReadOnlyList<MusicPlaybackChoice> PlaybackFmScenes => MusicRecommendationSession.PlaybackFmScenes;
    public string PlaybackSourceActionKey => playback.PlaybackPresentationKey;
    public string PlaybackModeActionKey => PlaybackSourceActionKey + "\0" + recommendation?.Id + "\0" + PlaybackFmMode + "\0" + PlaybackFmScene;
    public string PlaybackFmActionKey => PlaybackModeActionKey;
    public string PlaybackSpecialModeText => RecommendationTitle;
    public string PlaybackSpecialModeIcon => HasPlaybackFm ? "fm" : HasPlaybackHeartbeat ? "heartbeat" : "sparkles";
    public string PlaybackModeText => HasActiveRecommendation && RecommendationContinue ? PlaybackSpecialModeText : playback.ModeText;
    public string PlaybackModeIcon => HasActiveRecommendation && RecommendationContinue ? PlaybackSpecialModeIcon : playback.Mode switch { 2 => "shuffle", 3 => "single", _ => "repeat" };
    public bool CanChangePlaybackMode => playback.CanPlay;
    public bool HasCurrentRecommendationIdentity => playback.CurrentSong?.Record.Sources.Any(item => item.Platform == "wy") == true;
    public bool CanRecommendCurrent => HasCurrentRecommendationIdentity && !RecommendationLoading;
    public bool CanHeartbeatCurrent => CanRecommendCurrent && state is { } current && current.Entries.FirstOrDefault(item => item.EntryId == current.CurrentId)?.Context is { } context &&
        (context.PlaylistId == "favorites" || context.HeartbeatPlaylistId is { Length: > 0 });
    public async Task OpenQueueSurfaceAsync() { open = true; await RefreshAsync(forceReloadSongs: true); ScrollToCurrentRequested?.Invoke(this, EventArgs.Empty); }
    public void CloseQueueSurface() => open = false;
    public async Task RefreshAsync(bool forceReloadSongs = false)
    {
        var next = await queue.ReadQueueAsync();
        state = next; if (open) await PublishRowsAsync(next, forceReloadSongs);
    }
    private async Task PublishRowsAsync(MusicQueueStateRecord next, bool forceReloadSongs = false)
    {
        var entries = next.Entries;
        var records = new Dictionary<string, MusicSongRecord>(StringComparer.Ordinal);
        if (!forceReloadSongs)
        {
            foreach (var existingRow in QueueSurfaceRows)
                records.TryAdd(existingRow.Song.Id, existingRow.Song.Record);
        }
        var missingIds = entries.Select(item => item.SongId)
            .Where(id => !records.ContainsKey(id))
            .Distinct(StringComparer.Ordinal)
            .ToArray();
        if (missingIds.Length > 0)
        {
            var fetched = await songs.ReadSongsAsync(missingIds);
            if (!open || !ReferenceEquals(state, next)) return;
            foreach (var (id, record) in fetched)
                records[id] = record;
        }
        var retained = QueueSurfaceRows.ToDictionary(item => item.EntryId);
        var rows = entries.SelectMany(entry =>
        {
            if (!records.TryGetValue(entry.SongId, out var existing)) return Array.Empty<MusicQueueSurfaceRow>();
            if (retained.TryGetValue(entry.EntryId, out var row) && (ReferenceEquals(row.Song.Record, existing) || row.Song.Record.ContentEquals(existing))) return [row];
            return [new MusicQueueSurfaceRow(SongRow.FromRecord(existing, entry.EntryId), entry.EntryId == next.CurrentId)];
        }).ToArray();
        var wanted = rows.ToHashSet(ReferenceEqualityComparer.Instance);
        for (int index = QueueSurfaceRows.Count - 1; index >= 0; index--) if (!wanted.Contains(QueueSurfaceRows[index])) QueueSurfaceRows.RemoveAt(index);
        for (int index = 0; index < rows.Length; index++)
        {
            rows[index].SetCurrent(rows[index].EntryId == next.CurrentId);
            rows[index].SetPlaying(rows[index].IsCurrent && playback.IsPlaying);
            int previous = QueueSurfaceRows.IndexOf(rows[index]);
            if (previous < 0) QueueSurfaceRows.Insert(index, rows[index]); else if (previous != index) QueueSurfaceRows.Move(previous, index);
        }
        RaisePropertyChanged(nameof(CurrentEntryId)); RaisePropertyChanged(nameof(QueueSurfaceCountText)); RaisePropertyChanged(nameof(CanClearQueueSurface));
    }
    public Task PlayQueueSurfaceItemAsync(MusicQueueSurfaceRow row) => row.IsCurrent && playback.OwnsCurrent ? playback.TogglePlaybackAsync() : play.SelectAsync(row.EntryId);
    public async Task RemoveQueueSurfaceItemAsync(MusicQueueSurfaceRow row) { var saved = await queue.RemoveQueueEntryAsync(row.EntryId); await playback.RefreshQueueAsync(saved); }
    public async Task ClearQueueSurfaceAsync() { var saved = await queue.ClearQueueAsync(); await playback.RefreshQueueAsync(saved); }
    public async Task FavoriteQueueSurfaceAsync()
    {
        var snapshot = await queue.ReadQueueAsync();
        var records = await songs.ReadSongsAsync(snapshot.Entries.Select(item => item.SongId).Distinct().ToArray());
        await collections.AddSongsToCollectionAsync("favorites", null, records.Values.ToArray());
    }
    public Task ChooseRecommendationAsync(MusicRecommendationCandidate candidate) => recommendations.ChooseAsync(candidate.SessionId, candidate.Id);
    public Task ReturnRecommendationAsync() => recommendation is { } active ? recommendations.ReturnAsync(active.Id) : Task.CompletedTask;
    public Task ChangeRecommendationContinueAsync(bool enabled) => recommendation is { } active ? recommendations.SetContinueAsync(active.Id, enabled) : Task.CompletedTask;
    public Task RecommendCurrentAsync(string key) => StartCurrentAsync("queue", key);
    public Task HeartbeatCurrentAsync(string key) => StartCurrentAsync("heartbeat", key);
    private Task StartCurrentAsync(string kind, string key)
    {
        if (key != playback.PlaybackPresentationKey || playback.CurrentSong is not { } selected) return Task.CompletedTask;
        string id = NativeMusicSong.InfoId(selected.Record.Sources.First(item => item.Platform == "wy"));
        var context = state?.Entries.FirstOrDefault(item => item.EntryId == selected.EntryId)?.Context;
        return recommendations.StartAsync(new(kind, "wy", Entry: kind == "heartbeat" ? "current" : null,
            SongId: id, PlaylistId: context?.HeartbeatPlaylistId, SeedEntryId: selected.EntryId, Restore: true));
    }
    public Task ChangePlaybackFmAsync(string mode, string scene, string key) => key == PlaybackFmActionKey
        ? recommendations.StartAsync(new("fm", "wy", mode, scene, Restore: false)) : Task.CompletedTask;
    private void QueueChanged(MusicQueueStateRecord value) => Observe(dispatcher.EnqueueAsync(async () => { state = value; if (open) await PublishRowsAsync(value); RaisePropertyChanged(nameof(CurrentEntryId)); RaisePropertyChanged(nameof(QueueSurfaceCountText)); }));
    private void RecommendationChanged(MusicRecommendationSnapshot value) => Observe(dispatcher.EnqueueAsync(() =>
    {
        recommendation = value;
        var retained = RecommendationCandidates.ToDictionary(item => item.Id);
        var next = value.Candidates.Select(item => retained.GetValueOrDefault(item.Id) ?? new MusicRecommendationCandidate(value.Id, item.Id, SongRow.FromRecord(item.Song))).ToArray();
        for (int i = RecommendationCandidates.Count - 1; i >= 0; i--) if (!next.Contains(RecommendationCandidates[i])) RecommendationCandidates.RemoveAt(i);
        for (int i = 0; i < next.Length; i++) if (!RecommendationCandidates.Contains(next[i])) RecommendationCandidates.Insert(i, next[i]);
        foreach (var name in new[] { nameof(HasActiveRecommendation), nameof(HasRecommendationSession), nameof(HasQueueRecommendations), nameof(HasRecommendationPanel), nameof(CanChooseRecommendation), nameof(CanChangeRecommendationContinue), nameof(CanReturnRecommendation), nameof(HasPlaybackFm), nameof(HasPlaybackHeartbeat), nameof(PlaybackFmMode), nameof(PlaybackFmTitle), nameof(PlaybackFmScene), nameof(PlaybackFmRuleId), nameof(PlaybackFmTabTagId), nameof(PlaybackModeActionKey), nameof(PlaybackFmActionKey), nameof(PlaybackSpecialModeText), nameof(PlaybackSpecialModeIcon), nameof(PlaybackModeText), nameof(PlaybackModeIcon), nameof(CanRecommendCurrent), nameof(CanHeartbeatCurrent), nameof(RecommendationTitle), nameof(RecommendationLoading), nameof(RecommendationContinue) }) RaisePropertyChanged(name);
    }));
    private void PlaybackChanged(object? sender, PropertyChangedEventArgs args)
    {
        if (open && (string.IsNullOrEmpty(args.PropertyName) || args.PropertyName is nameof(MusicPlaybackCoordinator.IsPlaying) or nameof(MusicPlaybackCoordinator.IsBuffering) or nameof(MusicPlaybackCoordinator.IsOpening)))
            foreach (var row in QueueSurfaceRows) row.SetPlaying(row.IsCurrent && playback.IsPlaying);
        if (string.IsNullOrEmpty(args.PropertyName) || args.PropertyName is nameof(MusicPlaybackCoordinator.PlaybackPresentationKey) or nameof(MusicPlaybackCoordinator.CurrentQueueSource) or nameof(MusicPlaybackCoordinator.CurrentSong))
        {
            RaisePropertyChanged(nameof(PlaybackSourceActionKey));
            RaisePropertyChanged(nameof(PlaybackModeActionKey));
            RaisePropertyChanged(nameof(PlaybackFmActionKey));
            RaisePropertyChanged(nameof(HasCurrentRecommendationIdentity));
            RaisePropertyChanged(nameof(CanRecommendCurrent));
            RaisePropertyChanged(nameof(CanHeartbeatCurrent));
        }
        if (string.IsNullOrEmpty(args.PropertyName) || args.PropertyName is nameof(MusicPlaybackCoordinator.Mode) or nameof(MusicPlaybackCoordinator.CanPlay)) { RaisePropertyChanged(nameof(CanChangePlaybackMode)); RaisePropertyChanged(nameof(PlaybackModeText)); RaisePropertyChanged(nameof(PlaybackModeIcon)); }
    }
    private void MetadataChanged(IReadOnlySet<string> ids) => Observe(dispatcher.EnqueueAsync(async () =>
    {
        if (!open) return;
        var matching = QueueSurfaceRows.Select(row => row.Song.Id).Where(ids.Contains).Distinct(StringComparer.Ordinal).ToArray();
        if (matching.Length == 0) return;
        var records = await songs.ReadSongsAsync(matching);
        if (!open) return;
        foreach (var row in QueueSurfaceRows)
            if (records.TryGetValue(row.Song.Id, out var record))
                row.ApplySong(record);
    }));
    private async void Observe(Task task) { try { await task; } catch (OperationCanceledException) { } catch (Exception error) { Failed?.Invoke(error); } }
    public void Dispose() { queue.QueueChanged -= QueueChanged; recommendations.Changed -= RecommendationChanged; playback.PropertyChanged -= PlaybackChanged; songs.SongMetadataChanged -= MetadataChanged; }
}
