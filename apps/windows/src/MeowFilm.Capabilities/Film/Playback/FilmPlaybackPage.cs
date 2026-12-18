using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Text.Json;
using MeowFilm.Media;
using MeowFilm.Threading;
using Microsoft.UI.Xaml;

namespace MeowFilm.Capabilities;

/// <summary>Stable presentation projection of runtime-owned film session snapshots.</summary>
public sealed class FilmPlaybackPage : INotifyPropertyChanged
{
    public FilmPlaybackSession Session { get; }
    private readonly OwnerDispatcher dispatcher;
    private readonly FilmLibrary? library;
    private readonly FilmPlaybackSettings? preferences;
    private readonly ObservableCollection<FilmCardItem> recommendations = [];
    private readonly ObservableCollection<FilmSelection> sources = [];
    private readonly ObservableCollection<FilmSelection> sourcePickerItems = [];
    private readonly ObservableCollection<FilmSelection> metadataSources = [];
    private readonly ObservableCollection<FilmSelection> lines = [];
    private readonly ObservableCollection<FilmSelection> seasons = [];
    private FilmPlaybackSnapshot? snapshot;
    private FilmWorkSnapshot? workInfo;
    private bool isListLayout, overviewExpanded, favorite, favoriteBusy, searchMoreBusy, episodesMoreBusy;
    private string connectionError = "";

    internal FilmPlaybackPage(FilmCardItem item, FilmEntry entry,
        FilmPlaybackSession session, FilmLibrary? library, OwnerDispatcher dispatcher, FilmPlaybackSettings? preferences = null)
    {
        entry.Validate();
        Entry = entry.Own();
        Item = item with { Entry = Entry };
        Session = session;
        this.dispatcher = dispatcher;
        this.library = library;
        this.preferences = preferences;
        NavigationIdentity = Guid.NewGuid().ToString("N");
    }

    public FilmCardItem Item { get; private set; }
    public FilmEntry Entry { get; private set; }
    public string NavigationIdentity { get; }
    public FilmSearchContext? SearchContext => Item.SearchContext;

    internal void UpdateItem(FilmCardItem item)
    {
        if (item.Entry is { } nextEntry)
        {
            nextEntry.Validate();
            Entry = nextEntry.Own();
        }
        Item = item with { Entry = Entry };
        Changed("");
    }

    internal void Release()
    {
        selectedMetadataSource = null;
        DirectoryView = null;
        EpisodeDirectory.Apply("empty", default, "", "");
        Changed(nameof(Episodes));
        Changed(nameof(Candidates));
    }

    internal FilmPlaybackSnapshot? Snapshot => snapshot;
    internal FilmWorkSnapshot? Work => workInfo;
    internal string TargetId => snapshot?.TargetId is { Length: > 0 } id ? id : Entry.TargetId;
    internal bool NoSources => snapshot?.NoSources == true;
    internal bool HasPlaybackSnapshot => snapshot is not null;
    public bool HasExecution => Session.IsCurrentPage(this) && Session.HasSession && !ConnectionFailed;
    internal double PageOffset { get; set; }
    internal double MetadataOffset { get; set; }
    internal double RecommendationOffset { get; set; }

    public FilmEpisodeDirectory EpisodeDirectory { get; } = new();
    internal FilmEpisodeDirectoryView? DirectoryView { get; set; }
    public IReadOnlyList<FilmEpisodeItem> Episodes => EpisodeDirectory.Episodes;
    public IReadOnlyList<FilmCandidateItem> Candidates => EpisodeDirectory.Candidates;
    public IReadOnlyList<FilmCardItem> Recommendations => recommendations;
    public IReadOnlyList<FilmSelection> Sources => sources;
    public IReadOnlyList<FilmSelection> SourcePickerItems => sourcePickerItems;
    public IReadOnlyList<FilmSelection> MetadataSources => metadataSources;
    public IReadOnlyList<FilmSelection> Lines => lines;
    public IReadOnlyList<FilmSelection> Seasons => seasons;

    public string? SourceId => snapshot?.SourceMenu.SelectedId;
    public string? LineId => snapshot?.LineMenu.SelectedId;
    public int? Season => snapshot?.Directory.SelectedSeason;
    public FilmSelection? SelectedSource => SourceId is { } id ? Sources.FirstOrDefault(s => s.Id == id) : null;
    public FilmSelection? SelectedLine => LineId is { } id ? Lines.FirstOrDefault(l => l.Id == id) : null;
    public FilmSelection? SelectedSeason => Season is { } s
        ? Seasons.FirstOrDefault(x => x.Season == s) ?? Seasons.FirstOrDefault()
        : Seasons.FirstOrDefault();
    public FilmEpisodeItem? SelectedEpisode => Episodes.FirstOrDefault(e => e.IsSelected);

    public bool CanBrowseSources => HasExecution && !NoSources && snapshot?.SourceMenu.Disabled != true &&
        (Sources.Count > 0 || HasMoreCandidates);
    public bool ShowLinePicker => snapshot?.LineMenu.Visible == true;
    public bool CanBrowseLines => HasExecution && ShowLinePicker && Lines.Count > 0 &&
        (!ListLoading || snapshot?.Directory.Refreshing == true);
    public string SourcePlaceholder => NoSources ? "暂无可用视频源" : snapshot?.SourceMenu.Placeholder ?? "加载中…";
    public string LinePlaceholder => ListLoading ? "加载中…" : "选择线路";

    public bool IsListLayout => isListLayout;
    public bool IsHorizontalLayout => !isListLayout;
    public bool OverviewExpanded => overviewExpanded;
    public bool IsFavorite => favorite;
    public bool CanFavorite => library is not null && !favoriteBusy;
    public bool Applying { get; private set; }

    private string DirectoryMode => snapshot?.Directory.Mode ?? "empty";
    public bool HasMetadataMappings => MetadataSources.Count > 1;
    public bool HasSeasons => Seasons.Count > 1;
    public bool HasImageEpisodes => DirectoryMode is "episodes" or "files" && Episodes.Count > 0;
    public bool ShowEpisodeCards => !ShowListStatus && HasImageEpisodes && IsHorizontalLayout;
    public bool ShowEpisodeList => !ShowListStatus && HasImageEpisodes && IsListLayout;
    public bool ShowMovieCandidates => !ShowListStatus && DirectoryMode == "movies" && Candidates.Count > 0;

    internal JsonElement DirectoryRawItems => snapshot?.Directory.RawItems ?? default;
    internal string ActiveItemId =>
        Episodes.FirstOrDefault(e => e.IsSelected)?.Identity ??
        Candidates.FirstOrDefault(c => c.IsSelected)?.Id ??
        snapshot?.Player.Current?.CandidateId ?? "";

    public bool CanBrowseRaw => HasExecution && ShowLinePicker &&
        DirectoryRawItems.ValueKind == JsonValueKind.Array && DirectoryRawItems.GetArrayLength() > 0 &&
        ListError.Length == 0 && !ListLoading;

    public bool HasMoreCandidates => snapshot?.SourceMenu.CanLoadMore == true || snapshot?.SourceMenu.LoadingMore == true;
    public bool CanSearchMore => HasExecution && !NoSources && !searchMoreBusy &&
        snapshot?.SourceMenu.CanLoadMore == true && !snapshot.SourceMenu.LoadingMore;
    public bool PreviewEpisodes => snapshot?.Directory.PreviewEpisodes == true;
    public bool CanTogglePreview => HasExecution && snapshot?.Directory.CanTogglePreview == true;

    public bool ShowLoadMoreEpisodes => snapshot is not null && !ShowListStatus &&
        (snapshot.Directory.CanLoadMore || snapshot.Directory.LoadingMore || episodesMoreBusy);
    public bool CanLoadMoreEpisodes => HasExecution && !episodesMoreBusy &&
        snapshot?.Directory.CanLoadMore == true && !snapshot.Directory.LoadingMore;
    public string LoadMoreEpisodesText => (episodesMoreBusy || snapshot?.Directory.LoadingMore == true) ? "加载中…" : "加载更多";

    public bool ListLoading => snapshot is null || snapshot.Directory.Loading;
    public string ListError => snapshot?.Directory.Error is { Length: > 0 } err && err != "NO_VIDEO_SOURCES"
        ? FilmPlaybackError.Message(err, "加载失败")
        : "";
    public bool ShowListStatus => ListError.Length > 0 ||
        (ListLoading && snapshot?.Directory.Refreshing != true && Episodes.Count == 0 && Candidates.Count == 0) ||
        (Episodes.Count == 0 && Candidates.Count == 0);
    public string ListStatus => ListError.Length > 0 ? ListError :
        NoSources ? "暂无可用视频源" :
        (ListLoading || PlayerBusy) ? "加载中…" : "暂无选集";
    public string ListMessage => ListStatus;
    public bool ShowListMessage => ShowListStatus;

    public bool CanPlay => HasExecution && snapshot is not null && !NoSources;
    public bool CanPrevious => HasExecution && snapshot?.Player.CanPrevious == true && !NoSources;
    public bool CanNext => HasExecution && snapshot?.Player.CanNext == true && !NoSources;
    public bool CanSelectDirectory => HasExecution && !NoSources &&
        (Episodes.Count > 0 || Candidates.Count > 0);
    public bool CanRetryMedia => HasExecution && !NoSources &&
        snapshot?.Player.CanRetry == true;

    public bool CanBlockAttempt => HasExecution && !ExecutionFailed && !NoSources &&
        (snapshot?.Player.CanBlockSource == true || Session.BlockOccurrenceId is { Length: > 0 });
    internal string CurrentStage => PlayerStage;
    internal string CurrentSnapshotError => Session.SnapshotFor(this)?.Error ?? snapshot?.Error ?? "";
    public bool ShortVideo => snapshot?.Player.ShortVideo == true;
    public bool HasCurrent => HasExecution && Session.CurrentOccurrenceId is { Length: > 0 };
    public string PlayerSourceLabel => snapshot?.Player.ActiveSourceLabel is { Length: > 0 } source
        ? source : snapshot?.Player.Current?.SourceLabel ?? "";
    public string PlayerEpisodeLabel => snapshot?.Player.ActiveEpisodeLabel is { Length: > 0 } episode
        ? episode : snapshot?.Player.Current?.EpisodeLabel ?? "";

    public string StatusText =>
        ExecutionFailed ? FilmPlaybackError.Message(Session.ExecutionError, "播放状态提交失败") :
        connectionError.Length > 0 ? FilmPlaybackError.Message(connectionError, "连接失败") :
        NoSources ? "暂无可用视频源" :
        PlayerStage switch
        {
            "loading" => "加载中…",
            "searching" or "history" or "manual" or "cached" => "匹配中…",
            "resolving" => "取址中…",
            "prepared" => "已准备",
            "pending" => "准备播放…",
            "playing" => PlayerBuffering ? "缓冲中…" :
                Session.HasOutput ? Session.IsPlaying ? "播放中" : "已暂停" :
                Session.IsTransitioning ? "准备播放…" :
                CurrentSnapshotError.Length > 0 ? FilmPlaybackError.Message(CurrentSnapshotError, "播放失败") :
                ListError.Length > 0 ? ListError : "待播放",
            "error" => FilmPlaybackError.Message(CurrentSnapshotError, "播放失败"),
            "unavailable" => FilmPlaybackError.Message(CurrentSnapshotError, "未找到匹配片源"),
            "ended" => "已结束",
            "stopped" => "已停止",
            _ => ""
        };

    public bool ConnectionFailed => connectionError.Length > 0;
    public bool ExecutionFailed => Session.IsCurrentPage(this) && Session.ExecutionError.Length > 0;
    public bool ReportFailed => (snapshot?.ReportError.Length ?? 0) > 0;
    public event PropertyChangedEventHandler? PropertyChanged;

    internal void Apply(FilmPlaybackSnapshot value)
    {
        bool wasApplying = Applying;
        Applying = true;
        try
        {
            string previousTargetId = TargetId;
            var previous = snapshot;
            var previousWork = workInfo;

            snapshot = value;
            workInfo = value.Work;

            if (previousTargetId != TargetId) favorite = false;

            bool metadataChanged = previous is null || (previousWork is { } oldWork
                ? !oldWork.SameContent(workInfo)
                : workInfo is not null);

            if (SynchronizeSelections(sources, value.SourceMenu.Options)) Changed(nameof(Sources));
            SyncSourcePickerItems();

            var nextMetadataSources = value.SourceMenu.Options
                .Where(opt => opt.Kind is "tmdb" or "douban")
                .ToArray();
            if (SynchronizeSelections(metadataSources, nextMetadataSources)) Changed(nameof(MetadataSources));

            if (SynchronizeSelections(lines, value.LineMenu.Options)) Changed(nameof(Lines));
            if (SynchronizeSelections(seasons, value.Directory.Seasons)) Changed(nameof(Seasons));

            bool directoryChanged = false;
            bool keepExistingWhileRefreshing = value.Directory.Loading && value.Directory.Refreshing &&
                (Episodes.Count > 0 || Candidates.Count > 0) &&
                value.Directory.Items.ValueKind == JsonValueKind.Array &&
                value.Directory.Items.GetArrayLength() == 0;
            if (!keepExistingWhileRefreshing)
            {
                directoryChanged = EpisodeDirectory.Apply(value.Directory.Mode, value.Directory.Items, Poster, Overview);
            }

            if (metadataChanged)
            {
                var related = value.Work.RelatedCards;
                if (!recommendations.Select(c => (c.Id, c.Title, c.Poster, c.Score))
                    .SequenceEqual(related.Select(c => (c.Id, c.Title, c.Poster, c.Score))))
                {
                    SynchronizeCards(recommendations, related);
                    Changed(nameof(Recommendations));
                }
                Changed("");
            }

            if (directoryChanged)
            {
                Changed(nameof(Episodes));
                Changed(nameof(Candidates));
            }
            if (previous is null || !previous.SourceMenu.SameContent(value.SourceMenu) || !previous.LineMenu.SameContent(value.LineMenu) || !previous.Directory.SameContent(value.Directory) || metadataChanged) Changed("");
            if (previous?.ReportError != value.ReportError) Changed(nameof(ReportFailed));
            if (previous is null || !previous.Player.SamePresentation(value.Player) || previous.Stage != value.Stage || previous.Error != value.Error || previous.ReportError != value.ReportError) NotifyPlayback();
        }
        finally
        {
            Applying = wasApplying;
        }
    }

    internal void ExecutionEnded()
    {
        selectedMetadataSource = null;
        NotifyPlayback();
    }

    internal void SetConnectionError(string code)
    {
        if (connectionError == code) return;
        connectionError = code;
        NotifyPlayback();
    }

    private void NotifyPlayback() => Changed("");

    internal void NotifyExecutionError()
    {
        NotifyPlayback();
    }

    internal void SetListLayout(bool value)
    {
        if (isListLayout == value) return;
        isListLayout = value;
        Changed(nameof(IsListLayout));
        Changed(nameof(IsHorizontalLayout));
        Changed(nameof(ShowEpisodeCards));
        Changed(nameof(ShowEpisodeList));
    }

    internal void ToggleOverview()
    {
        if (!HasOverview) return;
        overviewExpanded = !overviewExpanded;
        Changed(nameof(OverviewExpanded));
    }

    internal async Task SearchMoreSourcesAsync()
    {
        if (!CanSearchMore) return;
        searchMoreBusy = true;
        SyncSourcePickerItems();
        Changed(nameof(CanSearchMore));
        try { await Session.CommandAsync("search.more"); }
        finally
        {
            searchMoreBusy = false;
            SyncSourcePickerItems();
            Changed(nameof(CanSearchMore));
        }
    }

    internal const string SearchMoreActionId = "__action__:search-more";
    internal const string SearchMoreActionKind = "action:search-more";

    private void SyncSourcePickerItems()
    {
        var next = new List<FilmSelection>(sources);
        if (HasMoreCandidates)
            next.Add(new FilmSelection(SearchMoreActionId,
                (searchMoreBusy || snapshot?.SourceMenu.LoadingMore == true) ? "加载中…" : "加载更多",
                Kind: SearchMoreActionKind));
        if (SynchronizeSelections(sourcePickerItems, next)) Changed(nameof(SourcePickerItems));
    }

    internal async Task LoadMoreEpisodesAsync()
    {
        if (!CanLoadMoreEpisodes) return;
        episodesMoreBusy = true;
        Changed(nameof(ShowLoadMoreEpisodes));
        Changed(nameof(CanLoadMoreEpisodes));
        Changed(nameof(LoadMoreEpisodesText));
        try { await Session.CommandAsync("episodes.more"); }
        finally
        {
            episodesMoreBusy = false;
            Changed(nameof(ShowLoadMoreEpisodes));
            Changed(nameof(CanLoadMoreEpisodes));
            Changed(nameof(LoadMoreEpisodesText));
        }
    }

    internal Task SelectEpisodeAsync(FilmEpisodeItem item)
    {
        if (!CanSelectDirectory || !Episodes.Contains(item) || !item.CanSelect)
            throw new FilmPlaybackException("INVALID_REQUEST");
        return SelectItemAsync(item.Identity);
    }

    internal Task SelectCandidateAsync(string id)
    {
        if (!CanSelectDirectory || Candidates.All(item => item.Id != id))
            throw new FilmPlaybackException("INVALID_REQUEST");
        return SelectItemAsync(id);
    }

    internal Task SelectItemAsync(string itemId)
    {
        if (string.IsNullOrWhiteSpace(itemId)) throw new FilmPlaybackException("INVALID_REQUEST");
        if (itemId.StartsWith("ep:", StringComparison.Ordinal) || itemId.StartsWith("smart:", StringComparison.Ordinal))
        {
            string coordinates = itemId[(itemId.StartsWith("ep:", StringComparison.Ordinal) ? 3 : 6)..];
            var parts = coordinates.Split(':').Select(value => int.TryParse(value, out int parsed) ? parsed : 0).ToArray();
            if (parts.Length < 2 || parts[0] <= 0 || parts[1] <= 0)
                throw new FilmPlaybackException("INVALID_REQUEST");
            if (parts.Length > 2 && parts[2] > 0)
                return Session.PlayEpisodeAsync(this, parts[0], parts[1], parts[2]);
            return Session.PlayEpisodeAsync(this, parts[0], parts[1]);
        }
        if (Episodes.FirstOrDefault(item => item.Identity == itemId) is { } selectedEpisode &&
            selectedEpisode.Direct.ValueKind == JsonValueKind.Object)
            return Session.ResolveDirectAsync(this, selectedEpisode.Direct);
        return Session.ResolveDirectAsync(this, itemId);
    }

    internal async Task LoadFavoriteAsync()
    {
        if (library is null) return;
        string identity = TargetId;
        bool contains = await library.ContainsAsync(identity);
        if (identity != TargetId) return;
        favorite = contains;
        Changed(nameof(IsFavorite));
    }

    internal async Task ToggleFavoriteAsync()
    {
        if (library is null || favoriteBusy) return;
        favoriteBusy = true;
        Changed(nameof(CanFavorite));
        string targetId = TargetId;
        bool nextState = !favorite;
        try
        {
            var favEntry = new FilmEntry(
                TargetId: targetId,
                Keyword: workInfo?.Keyword is { Length: > 0 } kw ? kw : Entry.Keyword,
                Title: Title,
                Subtitle: workInfo?.Subtitle is { Length: > 0 } sub ? sub : Entry.Subtitle,
                Poster: Poster,
                Backdrop: Backdrop,
                Score: Score,
                TextBadge: Entry.TextBadge,
                SiteLabel: Entry.SiteLabel,
                Kind: workInfo?.Kind ?? Entry.Kind,
                Year: int.TryParse(workInfo?.Year, out int yr) && yr > 0 ? yr : Entry.Year,
                Tmdb: workInfo?.Tmdb ?? Entry.Tmdb,
                Douban: workInfo?.Douban ?? Entry.Douban,
                SiteEntry: Entry.SiteEntry);
            await library.SetFavoriteAsync(Item with
            {
                Id = targetId,
                Title = Title,
                Poster = Poster,
                Score = Score,
                SearchContext = null,
                Entry = favEntry
            }, nextState);
            if (TargetId == targetId) favorite = nextState;
        }
        finally
        {
            favoriteBusy = false;
            Changed(nameof(CanFavorite));
            Changed(nameof(IsFavorite));
        }
    }

    private static bool SynchronizeSelections(ObservableCollection<FilmSelection> target, IReadOnlyList<FilmSelection> next) =>
        Synchronize(target, next, item => item.Id, (left, right) => left == right);

    private static void SynchronizeCards(ObservableCollection<FilmCardItem> target, IReadOnlyList<FilmCardItem> next) =>
        Synchronize(target, next, item => item.Id, (left, right) => left.HasSameContent(right));

    private static bool Synchronize<T>(ObservableCollection<T> target, IReadOnlyList<T> next,
        Func<T, string> identity, Func<T, T, bool> same)
    {
        bool changed = false;
        var keys = next.Select(identity).ToHashSet(StringComparer.Ordinal);
        for (int index = target.Count - 1; index >= 0; index--)
            if (!keys.Contains(identity(target[index]))) { target.RemoveAt(index); changed = true; }
        for (int index = 0; index < next.Count; index++)
        {
            var value = next[index];
            int from = index;
            while (from < target.Count && identity(target[from]) != identity(value)) from++;
            if (from == target.Count) { target.Insert(index, value); changed = true; }
            else
            {
                if (from != index) { target.Move(from, index); changed = true; }
                if (!same(target[index], value)) { target[index] = value; changed = true; }
            }
        }
        return changed;
    }

    private void Changed(string name) => PropertyChanged?.Invoke(this, new(name));
    private FilmSelection? selectedMetadataSource;

    internal async Task BrowseSourceAsync(FilmSelection value)
    {
        dispatcher.VerifyAccess();
        if (!Sources.Contains(value)) throw new FilmPlaybackException("INVALID_REQUEST");
        selectedMetadataSource = value;
        if (value.Kind is "tmdb" or "douban" && preferences is not null)
        {
            await preferences.SavePreferencesAsync(
                FilmPreferences.Defaults with { MetadataViewProvider = value.Kind },
                "metadataViewProvider");
            if (!ReferenceEquals(selectedMetadataSource, value) || !Sources.Contains(value)) return;
        }
        await Session.CommandAsync("browse.source", new { sourceId = value.Id });
    }

    internal Task BrowseMetadataMappingAsync(FilmSelection value)
    {
        if (!MetadataSources.Contains(value) || value.Kind is not ("tmdb" or "douban"))
            throw new FilmPlaybackException("INVALID_REQUEST");
        return BrowseSourceAsync(value);
    }

    internal Task BrowseLineAsync(FilmSelection value)
    {
        if (!Lines.Contains(value)) throw new FilmPlaybackException("INVALID_REQUEST");
        return Session.CommandAsync("browse.line", new { lineId = value.Id });
    }

    internal Task BrowseSeasonAsync(FilmSelection value)
    {
        if (!Seasons.Contains(value) || value.Season is not { } season)
            return Task.CompletedTask;
        return Session.CommandAsync("browse.season", new { season });
    }
    public string Title => workInfo?.Title is { Length: > 0 } t ? t : Entry.Title;

    public string Poster => workInfo?.Poster is { Length: > 0 } p ? p :
        Entry.Poster.Length > 0 ? Entry.Poster : Item.Poster;

    public string Backdrop => workInfo?.Backdrop is { Length: > 0 } b ? b :
        Entry.Backdrop.Length > 0 ? Entry.Backdrop : Poster;

    public string Metadata
    {
        get
        {
            var values = new List<string>(4);
            string year = workInfo?.Year is { Length: > 0 } wy ? wy :
                Entry.Year is > 0 and var ey ? ey.ToString() : "";
            if (year.Length > 0) values.Add(year);
            if (workInfo?.Countries is { Length: > 0 } countries) values.Add(countries);
            if (workInfo?.Duration is { Length: > 0 } duration) values.Add(duration);
            if (workInfo is { Kind: "tv" } tv)
            {
                string totals = tv.SeasonCount is > 0 and var sc ? $"共 {sc} 季" : "";
                if (tv.EpisodeCount is > 0 and var ec) totals += $" {ec} 集";
                if (totals.Length > 0) values.Add(totals.Trim());
            }
            return string.Join(" / ", values);
        }
    }

    public string Genres => workInfo is { Genres.Count: > 0 } info ? string.Join(" / ", info.Genres) : "";

    public string Score => workInfo?.Score is { Length: > 0 } s ? s :
        Entry.Score.Length > 0 ? Entry.Score : Item.Score;

    public bool HasScore => Score.Length > 0;

    public string ScoreProvider => workInfo?.ScoreProvider switch
    {
        "tmdb" => "TMDB",
        "douban" => "豆瓣",
        _ => ""
    };

    public string Directors => workInfo?.Directors ?? "";
    public bool HasDirectors => Directors.Length > 0;

    public string Cast => workInfo?.Cast ?? "";
    public bool HasCast => Cast.Length > 0;

    public string Overview => workInfo?.Summary ?? "";
    public bool HasOverview => Overview.Length > 0;
    private string PlayerStage => HasExecution ? Session.SnapshotFor(this)?.Stage ?? "idle" : "idle";

    private string PlayerPanValue => PlayerProviderFamily(
        snapshot?.Player.ActivePan is { Length: > 0 } pan ? pan :
        snapshot?.Player.Current?.Provider ?? "");

    private string PlayerQualityValue =>
        snapshot?.Player.ActiveQuality is { Length: > 0 } q ? q :
        snapshot?.Player.Current?.Quality ?? "";

    public string PlayerPanLabel => PlayerPanValue.Length > 0
        ? PlayerPanName(PlayerPanValue)
        : "未知";

    public string PlayerQualityLabel => PlayerQualityName(PlayerQualityValue);

    public bool PlayerPanVisible => PlayerHasSmartMode || PlayerPanValue.Length > 0;
    public bool PlayerQualityVisible => PlayerHasSmartMode || PlayerQualityValue.Length > 0;

    public IReadOnlyList<FilmPlayerOption> PlayerPanOptions
    {
        get
        {
            if (NoSources || !CanPlay) return [];
            if (snapshot?.Player.AvailablePans is { Count: > 0 } available)
                return available;
            string? provider = snapshot?.Player.Current?.Provider;
            return provider is { Length: > 0 } value
                ? [new FilmPlayerOption(value, PlayerPanName(value), value == PlayerPanValue)]
                : [];
        }
    }

    public IReadOnlyList<FilmPlayerOption> PlayerQualityOptions
    {
        get
        {
            if (NoSources || !CanPlay) return [];
            if (snapshot?.Player.AvailableQualities is { Count: > 0 } available)
                return available;
            string? quality = snapshot?.Player.Current?.Quality;
            return quality is { Length: > 0 } value
                ? [new FilmPlayerOption(value, PlayerQualityName(value), value == PlayerQualityValue)]
                : [];
        }
    }

    public bool PlayerHasSmartMode => snapshot?.Player.Mode == "smart";
    public bool PlayerHasDirectMode => snapshot?.Player.Mode == "direct";

    public bool ShowPlayerSwitchActions => !NoSources && snapshot?.Player.CanSwitchSource == true && PlayerHasSmartMode;

    public bool PlayerBusy => !ConnectionFailed && !ExecutionFailed && !NoSources &&
        (snapshot is null || HasExecution &&
            PlayerStage is "loading" or "searching" or "history" or "manual" or "cached" or "resolving" or "pending" || Session.IsTransitioning);

    public bool PlayerBuffering => Session.HasOutput && Session.IsBuffering == true;

    public bool PlayerStatusVisible => PlayerStatusText.Length > 0 &&
        (NoSources || PlayerBusy || !Session.HasOutput || ConnectionFailed || ExecutionFailed || PlayerStage is "error" or "unavailable");

    public string PlayerStatusText =>
        ConnectionFailed || ExecutionFailed ? StatusText :
        snapshot is null ? "加载中..." :
        NoSources || CurrentSnapshotError == "NO_VIDEO_SOURCES" ? "暂无可用视频源" :
        PlayerStage switch
        {
            "loading" => "加载中...",
            "searching" or "history" or "manual" or "cached" => "正在搜索片源...",
            "resolving" => "正在获取播放地址...",
            "pending" => "正在准备媒体...",
            "unavailable" => CurrentSnapshotError == "NO_MATCH" ? "未找到匹配片源"
                : FilmPlaybackError.Message(CurrentSnapshotError, "未找到匹配片源"),
            "idle" => "待播放",
            _ => StatusText
        };

    // Discrete search, address and native preparation phases, not download progress.
    public double PlayerStageProgress => ConnectionFailed || ExecutionFailed || NoSources ? 0 : PlayerStage switch
    {
        "cached" or "history" or "manual" or "searching" => 1d / 6,
        "resolving" => 1d / 2,
        "prepared" => 2d / 3,
        "pending" => 5d / 6,
        "playing" => Session.HasOutput ? 1 : Session.IsTransitioning ? 5d / 6 : 0,
        "ended" => 1,
        _ => 0
    };

    internal bool PlayerActionPending(string action, string value = "")
    {
        if (!PlayerBusy || snapshot is null || snapshot.Player.ConstraintAction != action) return false;
        return action == "switch" ||
            (action == "pan" && PlayerProviderFamily(snapshot.Player.ConstraintProvider) == PlayerProviderFamily(value)) ||
            (action == "quality" && snapshot.Player.ConstraintQuality == value);
    }

    private static string PlayerProviderFamily(string provider) => provider switch
    {
        "yidong" or "tianyi" or "quark" or "uc" or "baidu" => provider,
        _ => ""
    };

    private static string PlayerPanName(string provider) => provider switch
    {
        "yidong" => "移动云盘",
        "tianyi" => "天翼云盘",
        "quark" => "夸克",
        "uc" => "UC",
        "baidu" => "百度网盘",
        "" => "未知",
        _ => provider
    };

    private static string PlayerQualityName(string quality) => quality switch
    {
        "8k" => "8K",
        "4k_hdr" => "4K·HDR",
        "4k_fps" => "4K·60帧",
        "4k" => "4K",
        "2k" => "2K",
        "1080p" => "1080P",
        "720p" => "720P",
        "" => "未知",
        _ => quality
    };
}
