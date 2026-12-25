using System.Collections.ObjectModel;
using System.Text.Json;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Accounts;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

/// <summary>Online detail header and members; saves network references and owns batch selection.</summary>
public sealed class MusicPlaylistDetailController : MusicContentController
{
    private sealed class Detail(CatalogTarget target)
    {
        internal CatalogTarget Target = target;
        internal List<SongRow> Songs = [];
        internal MusicCatalogSection[] Sections = [];
        internal JsonElement? Continuation;
        internal bool More, Loaded;
        internal int Page;
        internal string Name = target.Title, Cover = target.Artwork, Subtitle = target.Subtitle, Description = "";
        internal int? Count = target.Count;
    }
    private readonly MusicNativeCatalogOwner catalog;
    private readonly MusicCollectionService collections;
    private readonly MusicAccountOwner accounts;
    private readonly IMusicContentActions actions;
    private readonly Func<string, Task> synchronizeNetworkPlaylist;
    private readonly Dictionary<string, Detail> details = [];
    private readonly Dictionary<(Detail Detail, int Page, string Cursor), Task> flights = [];
    private string active = "";
    private bool isBatchMode;
    private bool dailyStylePendingVerify;
    private Detail? Current => details.GetValueOrDefault(active);
    public ObservableCollection<MusicCatalogSection> CatalogSections { get; } = [];
    public bool IsSongDetail => Current?.Target.Operation is "playlist" or "daily" or "album" or "artist";
    public bool IsSalesChart => Current?.Target is { Operation: "chart" } target && target.Params.Kind != "user-recommendations";
    public string ChartKind => Current?.Target.Params.Kind ?? "albums";
    public string ChartPeriod => Current?.Target.Params.Period ?? "daily";
    public int ChartYear => Current?.Target.Params.Year ?? DateTime.UtcNow.Year;
    public bool IsDailyStyle => Current?.Target is { Operation: "daily", Params.Branch: "style" };
    public bool IsDailyStylePendingVerification => dailyStylePendingVerify;
    public ObservableCollection<SongRow> CatalogSongsSource { get; } = [];
    public ObservableCollection<SongRow> SelectedSongs { get; } = [];
    internal event Action<string?>? SelectionChanged;
    public SongRow? CatalogSelectedSong { get; set; }
    public string CatalogHeading => Current?.Name ?? "";
    public string CatalogDetailArtwork => Current?.Cover ?? "";
    public string DetailSubtitle => Current?.Subtitle ?? "";
    public string PlaylistDescription => Current?.Description ?? "";
    public int CatalogTotal => Current?.Count ?? CatalogSongsSource.Count;
    public bool IsLoading => flights.Keys.Any(key => ReferenceEquals(key.Detail, Current));
    public bool CanLoadMore => IsActive && !IsLoading && Current is { More: true };
    public bool CanSaveNetworkPlaylist => Current?.Target is { Operation: "playlist", ManagedPlaylist: false, Params.Personal: null };
    public bool HasBatchSelection => SelectedSongs.Count > 0;
    public bool IsBatchMode => isBatchMode;
    public bool IsAllSelected
    {
        get
        {
            if (CatalogSongsSource.Count == 0) return false;
            var selected = SelectedSongs.Select(row => row.SelectionKey).ToHashSet(StringComparer.Ordinal);
            return CatalogSongsSource.All(row => selected.Contains(row.SelectionKey));
        }
    }
    internal CatalogTarget? Target => Current?.Target;
    internal MusicCatalogPlaybackState CatalogPlayback => actions.CatalogPlayback;

    internal MusicPlaylistDetailController(MusicNativeCatalogOwner catalog, MusicCollectionService collections,
        MusicAccountOwner accounts, IMusicContentActions actions, OwnerDispatcher dispatcher,
        Func<string, Task> synchronizeNetworkPlaylist) : base(dispatcher)
    {
        (this.catalog, this.collections, this.accounts, this.actions) = (catalog, collections, accounts, actions);
        this.synchronizeNetworkPlaylist = synchronizeNetworkPlaylist;
        accounts.SessionChanged += SessionChanged;
    }
    private void SessionChanged(string platform) => _ = Dispatcher.EnqueueAsync(async () =>
    {
        var target = Current?.Target;
        foreach (var key in details.Where(pair => pair.Value.Target.Platform == platform).Select(pair => pair.Key).ToArray()) details.Remove(key);
        if (target?.Platform != platform) return;
        active = ""; ReconcileSections(CatalogSections, []); MusicSongRowReconciler.Reconcile(CatalogSongsSource, []); NotifyAll();
        if (IsActive) await OpenAsync(target, true);
    });

    internal async Task OpenAsync(CatalogTarget target, bool refresh = false)
    {
        Activate();
        var session = target.Platform is "wy" or "tx" or "kg" ? await accounts.AcquireAsync(target.Platform) : null;
        if (!IsActive || session is not null && !accounts.IsCurrent(session)) return;
        var nextIdentity = (session is null ? "public" : session.Scope + "/" + session.UserId) + "/" + target.Operation + "/" + target.Platform + "/" + target.Params.CanonicalKey();
        bool switching = active != nextIdentity;
        active = nextIdentity;
        if (switching) isBatchMode = false;
        if (!details.TryGetValue(active, out var detail)) details[active] = detail = new(target);
        SelectedSongs.Clear(); SelectionChanged?.Invoke(null); Publish(detail);
        if (!detail.Loaded || refresh) await LoadAsync(active, detail, refresh, false);
    }
    public Task RefreshAsync() => Current is { } detail ? LoadAsync(active, detail, true, false) : Task.CompletedTask;
    public Task LoadMoreAsync() => CanLoadMore && Current is { } detail ? LoadAsync(active, detail, false, true) : Task.CompletedTask;
    private Task LoadAsync(string identity, Detail detail, bool refresh, bool append)
    {
        int page = append ? detail.Page + 1 : 1;
        var cursor = append ? detail.Continuation : null;
        var key = (detail, page, cursor?.GetRawText() ?? "");
        if (flights.TryGetValue(key, out var pending)) return pending;
        return flights[key] = TrackAsync(async () =>
        {
            await Task.Yield(); NotifyAll();
            try
            {
                var target = detail.Target;
                var reply = await MusicCatalogDispatcher.InvokeOperationAsync(catalog, target.Operation, target.Platform,
                    target, null, "", "", page, cursor, refresh, CancellationToken.None);
                var sections = MusicCatalogDto.Read(reply, target.Platform, target.Operation, target.Title).ToArray();
                detail.Sections = append ? MusicCatalogDispatcher.MergeSections(detail.Sections, sections) : sections;
                var rows = sections.SelectMany(section => section.Items)
                    .Where(card => card.Song is not null).Select(card => SongRow.FromRecord(card.Song!.Record, card.MemberId.Length > 0 ? card.Key : null)).ToArray();
                if (!append) detail.Songs.Clear();
                detail.Songs.AddRange(rows);
                detail.Page = page; detail.More = MusicCatalogDto.Boolean(reply, "more", false); detail.Loaded = true;
                detail.Continuation = MusicCatalogDto.Field(reply, "continuation") is { ValueKind: not (JsonValueKind.Null or JsonValueKind.Undefined) } next ? next.Clone() : null;
                if (MusicCatalogDto.Text(reply, "name") is { Length: > 0 } name) detail.Name = name;
                if (string.IsNullOrEmpty(detail.Cover) && MusicCatalogDto.Text(reply, "cover") is { Length: > 0 } cover) detail.Cover = cover;
                detail.Count = MusicCatalogDto.Number(reply, "total") ?? target.Count;
                detail.Description = MusicCatalogDto.Text(reply, "description") ?? "";
                if (IsActive && active == identity && ReferenceEquals(Current, detail)) Publish(detail);
            }
            finally { flights.Remove(key); NotifyAll(); }
        }, () => IsActive && active == identity && ReferenceEquals(Current, detail));
    }
    private void Publish(Detail detail)
    {
        MusicSongRowReconciler.Reconcile(CatalogSongsSource, detail.Songs);
        if (SelectedSongs.Count > 0)
        {
            var keys = SelectedSongs.Select(row => row.SelectionKey).ToHashSet(StringComparer.Ordinal);
            Reconcile(SelectedSongs, CatalogSongsSource.Where(row => keys.Contains(row.SelectionKey)).ToArray(), row => row.SelectionKey);
            SelectionChanged?.Invoke(null);
        }
        ReconcileSections(CatalogSections, detail.Sections); NotifyAll();
    }
    public void SetSelection(IEnumerable<SongRow> rows)
    {
        var wanted = rows.Select(row => row.SelectionKey).ToHashSet(StringComparer.Ordinal);
        Reconcile(SelectedSongs, CatalogSongsSource.Where(row => wanted.Contains(row.SelectionKey)).ToArray(), row => row.SelectionKey);
        NotifySelectionChanged(null);
    }
    public bool IsSongSelected(SongRow song) => SelectedSongs.Any(selected => selected.SelectionKey == song.SelectionKey);
    public void ToggleBatchMode()
    {
        isBatchMode = !isBatchMode;
        if (!isBatchMode && SelectedSongs.Count > 0) SelectedSongs.Clear();
        Changed(nameof(IsBatchMode));
        NotifySelectionChanged(null);
    }
    public void ToggleSongSelection(SongRow row)
    {
        if (!isBatchMode) return;
        var candidate = CatalogSongsSource.FirstOrDefault(song => song.SelectionKey == row.SelectionKey);
        if (candidate is null) return;
        int index = -1;
        for (int i = 0; i < SelectedSongs.Count; i++)
            if (SelectedSongs[i].SelectionKey == candidate.SelectionKey) { index = i; break; }
        if (index >= 0) SelectedSongs.RemoveAt(index);
        else SelectedSongs.Add(candidate);
        NotifySelectionChanged(candidate.SelectionKey);
    }
    public void SetAllSelected(bool selected)
    {
        if (!isBatchMode) return;
        Reconcile(SelectedSongs, selected ? CatalogSongsSource.ToArray() : Array.Empty<SongRow>(), row => row.SelectionKey);
        NotifySelectionChanged(null);
    }
    public void ClearSelection()
    {
        if (SelectedSongs.Count == 0) return;
        SelectedSongs.Clear();
        NotifySelectionChanged(null);
    }
    private void NotifySelectionChanged(string? selectionKey)
    {
        Changed(nameof(HasBatchSelection));
        Changed(nameof(IsAllSelected));
        SelectionChanged?.Invoke(selectionKey);
    }
    private MusicPlayContextRecord Context => MusicPlayContextRecord.Empty with { SourceId = Current?.Target.Params.Id,
        SourceType = Current?.Target.Operation, SourcePlatform = Current?.Target.Platform, SourceTitle = CatalogHeading,
        HeartbeatPlaylistId = Current?.Target.Platform == "wy" && Current.Target.Operation == "playlist" ? Current.Target.Params.Id : null };
    public Task PlayAsync(SongRow? row = null) => TrackAsync(async () =>
    {
        if (Current is not { } detail) return;
        var records = detail.Songs.Select(song => song.Record).ToArray();
        var context = Context;
        string? sourceId = detail.Target.Operation == "daily"
            ? (detail.Target.Params.Branch == "style" ? "daily:style" : "daily")
            : detail.Target.Params.Id;
        var source = new MusicQueueSourceRecord(sourceId, detail.Name, detail.Target.Operation, detail.Target.Platform);
        if (detail.Target.Operation == "playlist")
        {
            if (detail.Target.Platform == "wy") context = context with { HeartbeatPlaylistId = detail.Target.Params.Id };
            var target = detail.Target;
            var reply = await catalog.QueryAsync(target.Platform, MusicPlatformSongShape.Page,
                (port, token) => port.CompletePlaylistAsync(new(target.Platform, target.Params.Id!, Personal: target.Params.Personal), token));
            records = reply.GetProperty("items").EnumerateArray().Select(item => MusicNodeSongCodec.ReadSong(item)).ToArray();
        }
        int occurrence = row is null ? 0 : detail.Songs.TakeWhile(song => song.SelectionKey != row.SelectionKey).Count(song => song.Id == row.Id);
        int seen = 0;
        int index = row is null ? 0 : Array.FindIndex(records, record => record.SongId == row.Id && seen++ == occurrence);
        if (records.Length > 0 && index >= 0) await actions.PlayAsync(records, index, context, source);
    });
    public Task AppendSelectedAsync() => SelectedSongs.Count == 0 ? Task.CompletedTask
        : TrackAsync(() => actions.AppendAsync(SelectedSongs.Select(row => row.Record).ToArray(), Context, next: false));
    public Task AddSelectedToPlaylistAsync(string id, long revision) => SelectedSongs.Count == 0 ? Task.CompletedTask
        : TrackAsync(() => collections.AddSongsToCollectionAsync(id, revision, SelectedSongs.Select(row => row.Record).ToArray()));
    public Task OpenCardAsync(MusicCatalogCard card) => TrackAsync(() => CatalogPlayback.OpenCardAsync(card, () => MusicCatalogActions.PlaySongFromSectionsAsync(catalog, actions, CatalogSections, card, true)));
    public Task PlayCardAsync(MusicCatalogCard card) => TrackAsync(() => CatalogPlayback.PlayCardAsync(card, () => MusicCatalogActions.PlaySongFromSectionsAsync(catalog, actions, CatalogSections, card, false)));
    public Task AppendCardAsync(MusicCatalogCard card) => TrackAsync(() => MusicCatalogActions.PlayAsync(catalog, actions, card, append: true));
    public void SelectSectionTab(MusicCatalogTab tab)
    { foreach (var section in CatalogSections.Where(section => section.Tabs?.Contains(tab) == true)) section.SelectTab(tab); }
    public Task ChangeDailyBranchAsync() => Current is { Target.Operation: "daily" } detail
        ? actions.OpenAsync(detail.Target with { Params = detail.Target.Params with { Branch = IsDailyStyle ? "default" : "style" } }) : Task.CompletedTask;
    public Task<MusicDailyStyleEditor> OpenDailyStyleEditorAsync() => catalog.OpenDailyStyleEditorAsync();
    public Task SaveDailyStyleAsync(MusicDailyStyleEditor editor, MusicDailyStyleSelection selection) => TrackAsync(async () =>
    {
        var target = Current?.Target;
        var result = await catalog.SaveDailyStyleAsync(editor, selection);
        if (result.Status != MusicDailyStyleWriteStatus.Confirmed || result.Readback is not { } readback)
        {
            dailyStylePendingVerify = result.Status is MusicDailyStyleWriteStatus.Unknown or MusicDailyStyleWriteStatus.Confirmed;
            Changed(nameof(IsDailyStylePendingVerification));
            throw new MusicOperationException(result.ErrorCode ?? "COMMIT_UNKNOWN");
        }
        dailyStylePendingVerify = false; Changed(nameof(IsDailyStylePendingVerification));
        if (target is not null && Current?.Target == target && IsActive)
        {
            var sections = MusicCatalogDto.Read(readback, target.Platform, target.Operation, target.Title).ToArray();
            var detail = Current!; detail.Sections = sections; detail.Songs = sections.SelectMany(section => section.Items)
                .Where(card => card.Song is not null).Select(card => SongRow.FromRecord(card.Song!.Record, card.MemberId.Length > 0 ? card.Key : null)).ToList();
            Publish(detail);
        }
    });
    public Task ChangeChartAsync(string kind, string period, int? year) => Current is { Target.Operation: "chart" } detail
        ? actions.OpenAsync(detail.Target with { Params = detail.Target.Params with { Kind = kind, Period = period, Year = year } }) : Task.CompletedTask;
    public override async ValueTask DisposeAsync() { accounts.SessionChanged -= SessionChanged; await base.DisposeAsync(); }
    public Task SaveNetworkPlaylistAsync() => TrackAsync(async () =>
    {
        if (!CanSaveNetworkPlaylist || Current is not { } detail) return;
        await collections.SaveNetworkPlaylistAsync(detail.Target.Platform, detail.Target.Params.Id!, detail.Name, detail.Cover, detail.Count);
        await synchronizeNetworkPlaylist(detail.Target.Platform);
    });
}
