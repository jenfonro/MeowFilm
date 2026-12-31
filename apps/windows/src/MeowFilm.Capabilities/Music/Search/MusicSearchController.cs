using System.Collections.ObjectModel;
using System.Text.Json;
using MeowFilm.Capabilities.Accounts;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Search;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

/// <summary>Search presentation owned exclusively by the search results page.</summary>
public sealed class MusicSearchController : MusicContentController
{
    private readonly MusicSearchCoordinator coordinator;
    private readonly MusicPreferencesService preferences;
    private readonly MusicAccountOwner accounts;
    private readonly MusicNativeCatalogOwner catalog;
    private readonly MusicPlaybackCoordinator playback;
    private readonly IMusicContentActions actions;
    private readonly Dictionary<string, Task> starts = [];
    private readonly Dictionary<string, MusicSearchSnapshot> snapshots = [];
    private readonly Dictionary<string, string> sessionIds = [];
    private readonly Dictionary<string, MusicCatalogCard> cards = [];
    private readonly Dictionary<string, double> scrollOffsets = new(StringComparer.Ordinal);
    private readonly HashSet<(string Session, string Code)> reportedErrors = [];
    private string signature = "";
    private int loadingKinds;
    public string ActiveQuery { get; private set; } = "";
    public string ActiveTab { get; private set; } = "overview";
    public string SearchKeyword => ActiveQuery;
    public string SearchTab => ActiveTab;
    public bool IsLoading => SearchSongsLoading || SearchPlaylistsLoading;
    public ObservableCollection<MusicCatalogSection> ActiveSections => ActiveTab == "playlists" ? PlaylistSections : OverviewSections;
    public bool IsSearchOverview => ActiveTab == "overview";
    public bool IsSearchSongs => ActiveTab == "songs";
    public bool IsSearchPlaylists => ActiveTab == "playlists";
    public bool SearchSongsLoading => (loadingKinds > 0 && IsActive && ActiveTab is "overview" or "songs") || starts.ContainsKey(ActiveQuery + "\0songs\0" + signature) || snapshots.GetValueOrDefault("songs") is { Loading: true, Cancelled: false };
    public bool SearchPlaylistsLoading => (loadingKinds > 0 && IsActive && ActiveTab is "overview" or "playlists") || starts.ContainsKey(ActiveQuery + "\0playlists\0" + signature) || snapshots.GetValueOrDefault("playlists") is { Loading: true, Cancelled: false };
    public bool ShowSearchLoading => IsActive && (
        IsSearchSongs && SearchSongsLoading && SearchSongsSource.Count == 0 ||
        IsSearchPlaylists && SearchPlaylistsLoading && (PlaylistSections.FirstOrDefault()?.Items.Count ?? 0) == 0 ||
        IsSearchOverview && (SearchSongsLoading || SearchPlaylistsLoading) && OverviewSections.All(section => section.Items.Count == 0));
    public bool ShowSearchLoadingMore => IsActive && ((IsSearchSongs && SearchSongsLoading && SearchSongsSource.Count > 0) ||
        (IsSearchPlaylists && SearchPlaylistsLoading && (PlaylistSections.FirstOrDefault()?.Items.Count ?? 0) > 0));
    public bool ShowSearchEmpty => IsActive && ((IsSearchSongs && !SearchSongsLoading && SearchSongsSource.Count == 0) ||
        (IsSearchPlaylists && !SearchPlaylistsLoading && (PlaylistSections.FirstOrDefault()?.Items.Count ?? 0) == 0) ||
        (IsSearchOverview && !SearchSongsLoading && !SearchPlaylistsLoading && OverviewSections.All(section => section.Items.Count == 0)));
    public string SearchEmptyText
    {
        get
        {
            string? code = ActiveTab switch
            {
                "songs" => snapshots.GetValueOrDefault("songs")?.Code,
                "playlists" => snapshots.GetValueOrDefault("playlists")?.Code,
                _ => snapshots.GetValueOrDefault("songs")?.Code is { Length: > 0 } songsCode ? songsCode : snapshots.GetValueOrDefault("playlists")?.Code
            };
            if (code is { Length: > 0 }) return MusicErrors.ErrorText(code);
            return ActiveTab switch { "songs" => "未找到相关歌曲", "playlists" => "未找到相关歌单", _ => "未找到相关音乐" };
        }
    }
    public bool CanSearchMore => IsActive && ActiveTab != "overview" && snapshots.GetValueOrDefault(ActiveTab) is { More: true, Loading: false, Cancelled: false };
    public bool CanLoadMoreSearchSongs => IsSearchSongs && CanSearchMore;
    public bool CanLoadMoreSearchPlaylists => IsSearchPlaylists && CanSearchMore;
    public string SearchStatus => Status;
    public int SearchTotal => ActiveTab == "playlists" ? snapshots.GetValueOrDefault("playlists")?.ItemCount ?? 0 : SearchSongsSource.Count;
    public ObservableCollection<MusicCatalogSection> OverviewSections { get; } = [];
    public ObservableCollection<MusicCatalogSection> PlaylistSections { get; } = [];
    public ObservableCollection<SongRow> SearchSongsSource { get; } = [];
    public SongRow? SearchSelectedSong { get; set; }
    public string PlaybackCurrentSongId => playback.CurrentSongId;
    internal MusicCatalogPlaybackState CatalogPlayback => actions.CatalogPlayback;
    public double GetScrollOffset(string tab) => scrollOffsets.GetValueOrDefault(tab);
    public void SetScrollOffset(string tab, double offset) => scrollOffsets[tab] = offset;

    internal MusicSearchController(MusicSearchCoordinator coordinator, MusicPreferencesService preferences,
        MusicAccountOwner accounts, MusicNativeCatalogOwner catalog, MusicPlaybackCoordinator playback, IMusicContentActions actions, OwnerDispatcher dispatcher) : base(dispatcher)
    {
        (this.coordinator, this.preferences, this.accounts, this.catalog, this.playback, this.actions) = (coordinator, preferences, accounts, catalog, playback, actions);
        coordinator.Changed += SearchChanged; preferences.SearchPolicyChanged += PolicyChanged; accounts.SessionChanged += AccountChanged;
    }
    public Task BeginSearchAsync(string query, string tab) => TrackAsync(async () =>
    {
        string word = query.Trim();
        MusicRules.Require(word.Length > 0 && tab is "overview" or "songs" or "playlists");
        bool changed = ActiveQuery != word;
        ActiveQuery = word; ActiveTab = tab; Activate(); ClearStatus();
        foreach (var (kind, id) in sessionIds)
        {
            if (changed) _ = coordinator.CancelAsync(id);
            else if (tab != "overview" && tab != kind) coordinator.Pause(id);
        }
        if (changed)
        {
            scrollOffsets.Clear();
            ClearResults();
        }
        NotifyAll();
        await LoadKindsAsync(word, tab, false);
    });
    private async Task LoadKindsAsync(string query, string tab, bool refresh)
    {
        loadingKinds++; NotifyAll();
        try
        {
            var policy = await preferences.GetSearchPolicyAsync();
            var identities = await Task.WhenAll(new[] { "wy", "tx", "kg" }.Select(async platform =>
            {
                var session = await accounts.AcquireAsync(platform);
                return platform + ":" + (session is null ? "public" : session.Scope + "/" + session.UserId);
            }));
            string scope = NativeSearchCache.Fingerprint(identities);
            string capturedSignature = NativeSearchCache.Fingerprint(policy) + "/" + scope;
            if (!IsActive || ActiveQuery != query || ActiveTab != tab) return;
            signature = capturedSignature;
            var kinds = tab == "overview" ? new[] { "songs", "playlists" } : new[] { tab };
            await Task.WhenAll(kinds.Select(kind => StartKindAsync(query, kind, capturedSignature, scope,
                kind == "songs" ? policy.Songs : policy.Playlists, refresh)));
        }
        finally { loadingKinds--; ReconcileResultSections(); NotifyAll(); }
    }
    private Task StartKindAsync(string query, string kind, string capturedSignature, string scope, MusicSearchKindRecord policy, bool refresh)
    {
        string key = query + "\0" + kind + "\0" + capturedSignature;
        if (starts.TryGetValue(key, out var pending)) return pending;
        return starts[key] = Start();
        async Task Start()
        {
            await Task.Yield(); NotifyAll();
            try
            {
                if (!IsActive || ActiveQuery != query || signature != capturedSignature || ActiveTab != "overview" && ActiveTab != kind) return;
                var value = await coordinator.StartAdmittedAsync(query, kind, policy.Order.Where(policy.Enabled.Contains).Union(policy.Enabled).ToArray(), (int)policy.Pages,
                    (int)policy.Concurrency, (int)policy.CacheMinutes, refresh, CancellationToken.None, NativeSearchCache.Fingerprint(policy), scope);
                if (ActiveQuery != query || signature != capturedSignature) return;
                sessionIds[kind] = value.Id;
                starts.Remove(key);
                Accept(await coordinator.GetAsync(value.Id));
            }
            finally { starts.Remove(key); NotifyAll(); }
        }
    }
    private void SearchChanged(MusicSearchSnapshot value) => _ = Dispatcher.EnqueueAsync(() => Accept(value));
    private void Accept(MusicSearchSnapshot value)
    {
        if (!IsActive || value.Keyword != ActiveQuery || sessionIds.GetValueOrDefault(value.Kind) != value.Id) return;
        if (snapshots.TryGetValue(value.Kind, out var previous) && (previous.Id == value.Id ? previous.Revision > value.Revision : value.Loading && value.ItemCount == 0)) return;
        snapshots[value.Kind] = value;
        if (value.Kind == "songs") MusicSongRowReconciler.Reconcile(SearchSongsSource, value.Songs.Select(song => SongRow.FromRecord(song)).ToArray());
        ReconcileResultSections();
        if (IsActive && (ActiveTab == "overview" || ActiveTab == value.Kind) && value.Code.Length > 0 &&
            reportedErrors.Add((value.Id, value.Code)))
            ReportUiError(new MusicOperationException(value.Code));
        NotifyAll();
    }
    private void ClearResults()
    {
        sessionIds.Clear(); snapshots.Clear(); cards.Clear(); reportedErrors.Clear();
        MusicSongRowReconciler.Reconcile(SearchSongsSource, []);
        ReconcileSections(OverviewSections, []); ReconcileSections(PlaylistSections, []);
    }
    private void ReconcileResultSections()
    {
        var songSnapshot = snapshots.GetValueOrDefault("songs");
        var playlistSnapshot = snapshots.GetValueOrDefault("playlists");
        var songs = songSnapshot?.Songs.Select(MusicCatalogDto.SongCard).Select(Retain).ToArray() ?? [];
        var playlists = playlistSnapshot?.Playlists.Select(MusicCatalogDto.Collection).Select(Retain).ToArray() ?? [];
        var activeKeys = songs.Concat(playlists).Select(card => card.Key).ToHashSet(StringComparer.Ordinal);
        foreach (var key in cards.Keys.Where(key => !activeKeys.Contains(key)).ToArray()) cards.Remove(key);
        reportedErrors.RemoveWhere(error => !sessionIds.ContainsValue(error.Session));
        ReconcileSections(OverviewSections, [new("单曲", songs.Take(5).ToArray(), "search-songs", Layout: "song-columns", IsLoading: SearchSongsLoading,
                ShowMore: songs.Length > 5 || songSnapshot?.More == true),
            new("歌单", playlists.Take(5).ToArray(), "search-playlists", Layout: "playlist-rail", IsLoading: SearchPlaylistsLoading,
                ShowMore: playlists.Length > 5 || playlistSnapshot?.More == true)]);
        ReconcileSections(PlaylistSections, [new("歌单", playlists, "search-playlists", Layout: "playlist-grid")]);
    }
    private MusicCatalogCard Retain(MusicCatalogCard card)
    {
        if (cards.TryGetValue(card.Key, out var old) && old.Title == card.Title && old.Subtitle == card.Subtitle && old.Cover == card.Cover && old.Count == card.Count)
        { if (card.Song is { } song) old.RefreshSong(song.Record); return old; }
        return cards[card.Key] = card;
    }
    public Task OpenSearchTabAsync(string tab) => BeginSearchAsync(ActiveQuery, tab);
    public Task RefreshAsync() => TrackAsync(() => LoadKindsAsync(ActiveQuery, ActiveTab, true));
    public Task LoadMoreAsync() => !CanSearchMore || !sessionIds.TryGetValue(ActiveTab, out var id) ? Task.CompletedTask :
        TrackAsync(async () => Accept(await coordinator.NextAsync(id)));
    private Task PlaySongCoreAsync(SongRow song) => actions.PlayAsync([song.Record], 0,
        MusicPlayContextRecord.Empty with { SourceType = "search", SearchKeyword = ActiveQuery },
        new(ActiveQuery, ActiveQuery, "search", ""), searchDirect: true);
    public Task PlaySongAsync(SongRow song) => TrackAsync(() => PlaySongCoreAsync(song));
    public Task AppendLoadedSongsAsync() => SearchSongsSource.Count == 0 ? Task.CompletedTask :
        TrackAsync(() => actions.AppendAsync(SearchSongsSource.Select(song => song.Record).ToArray(),
            MusicPlayContextRecord.Empty with { SourceType = "search", SearchKeyword = ActiveQuery }, next: false));
    public Task AppendSongAsync(SongRow song) => TrackAsync(() => actions.AppendAsync([song.Record],
        MusicPlayContextRecord.Empty with { SourceType = "search", SearchKeyword = ActiveQuery }));
    public Task OpenCardAsync(MusicCatalogCard card) => card.Song is { } song
        ? TrackAsync(() => CatalogPlayback.OpenCardAsync(card, () => PlaySongCoreAsync(song)))
        : TrackAsync(() => CatalogPlayback.OpenCardAsync(card, () => MusicCatalogActions.OpenAsync(actions, card)));
    public Task PlayCardAsync(MusicCatalogCard card) => TrackAsync(() => CatalogPlayback.PlayCardAsync(card, () =>
        card.Song is { } song ? PlaySongCoreAsync(song) : MusicCatalogActions.PlayAsync(catalog, actions, card)));
    public Task AppendCardAsync(MusicCatalogCard card) => TrackAsync(() => MusicCatalogActions.PlayAsync(catalog, actions, card, append: true));
    private void PolicyChanged(MusicSearchPolicyRecord policy) => _ = Dispatcher.EnqueueAsync(async () =>
    { if (IsActive && ActiveQuery.Length > 0) await RefreshAsync(); });
    private void AccountChanged(string platform) => _ = Dispatcher.EnqueueAsync(async () =>
    {
        coordinator.Invalidate(platform);
        ClearResults();
        if (IsActive && ActiveQuery.Length > 0) await RefreshAsync();
    });
    public override void Deactivate()
    {
        foreach (var id in sessionIds.Values) coordinator.Pause(id);
        base.Deactivate();
    }
    public override async ValueTask DisposeAsync()
    {
        coordinator.Changed -= SearchChanged; preferences.SearchPolicyChanged -= PolicyChanged; accounts.SessionChanged -= AccountChanged;
        await base.DisposeAsync();
    }
}
