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
    private readonly ObservableCollection<FilmSelection> lines = [];
    private readonly ObservableCollection<FilmSelection> seasons = [];
    private IReadOnlyList<FilmEpisodeRange> episodeRanges = [];
    private FilmPlaybackSnapshot? snapshot;
    private FilmWorkSnapshot? workInfo;
    private bool isListLayout, overviewExpanded, favorite, favoriteBusy, searchMoreBusy, episodesMoreBusy;
    private string connectionError = "";
    private bool seededFromCache, retainingLoadedPresentation;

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
        retainingLoadedPresentation = false;
        selectedMetadataSource = null;
        DirectoryView = null;
        EpisodeDirectory.Apply("empty", default, "", "", []);
        Changed(nameof(Episodes));
        Changed(nameof(Candidates));
    }

    internal FilmPlaybackSnapshot? Snapshot => snapshot;
    internal FilmWorkSnapshot? Work => workInfo;
    public string TargetId => snapshot?.TargetId is { Length: > 0 } id ? id : Entry.TargetId;
    public bool NoSources => snapshot?.NoSources == true;
    public bool SourcesPending => snapshot?.SourcesPending == true;
    private bool TerminalNoSources => NoSources && !SourcesPending;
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
    public IReadOnlyList<FilmSelection> Lines => lines;
    public IReadOnlyList<FilmSelection> Seasons => seasons;
    public IReadOnlyList<FilmEpisodeRange> EpisodeRanges => episodeRanges;

    public string DisplayBackdrop
    {
        get
        {
            if (!ConnectionFailed && !IsAlreadySearchedSiteCard && !HasOfficialBackdropReady &&
                (snapshot is null || snapshot.EntryResolution == "loading")) return Entry.Poster;
            return snapshot?.Work.Backdrop is { Length: > 0 } backdrop ? backdrop :
                snapshot?.Work.Poster is { Length: > 0 } poster ? poster : Entry.Poster;
        }
    }
    public IReadOnlyList<string> DisplayBackdropCandidates
    {
        get
        {
            var values = new List<string>();
            void Add(string? address) { if (!string.IsNullOrWhiteSpace(address) && !values.Contains(address, StringComparer.Ordinal)) values.Add(address); }
            Add(DisplayBackdrop);
            Add(snapshot?.Work.Backdrop);
            Add(snapshot?.Work.Poster);
            Add(Entry.Backdrop);
            foreach (var address in Entry.PosterCandidates) Add(address);
            return values;
        }
    }
    private bool IsAlreadySearchedSiteCard => SearchContext is not null && Entry.Tmdb is null && Entry.Douban is null;
    private bool HasOfficialBackdropReady => !string.IsNullOrEmpty(snapshot?.Work.Backdrop);
    public bool IsFallbackPosterBackdrop => snapshot is { Work: { } work } &&
        (string.IsNullOrEmpty(work.Backdrop) || string.Equals(work.Backdrop, work.Poster, StringComparison.Ordinal));
    public bool CanTogglePlayback => CanPlay || Session.IsTransitioning || PlayerBusy;

    public string? SourceId => snapshot?.SourceMenu.SelectedId;
    public string? LineId => snapshot?.LineMenu.SelectedId;
    public int? Season => snapshot?.Directory.SelectedSeason;
    public FilmSelection? SelectedSource => SourceId is { } id ? Sources.FirstOrDefault(s => s.Id == id) : null;
    public FilmSelection? SelectedLine => LineId is { } id ? Lines.FirstOrDefault(l => l.Id == id) : null;
    public FilmSelection? SelectedSeason => Season is { } s
        ? Seasons.FirstOrDefault(x => x.Season == s) ?? Seasons.FirstOrDefault()
        : Seasons.FirstOrDefault();
    public FilmEpisodeItem? SelectedEpisode => Episodes.FirstOrDefault(e => e.IsSelected);

    public bool CanBrowseSources => HasExecution && !TerminalNoSources && snapshot?.SourceMenu.Disabled != true &&
        (Sources.Count > 0 || HasMoreCandidates || SourcesPending);
    public bool ShowLinePicker => snapshot?.LineMenu.Visible == true && Lines.Count > 1;
    public bool CanBrowseLines => HasExecution && ShowLinePicker && Lines.Count > 0 &&
        (!ListLoading || Episodes.Count > 0 || Candidates.Count > 0);
    public string SourcePlaceholder =>
        NoSources && SourcesPending ? "正在加载站点源…" :
        TerminalNoSources ? "暂无可用视频源" :
        snapshot?.SourceMenu.Placeholder ?? "加载中…";
    public string LinePlaceholder => ListLoading ? "加载中…" : "选择线路";

    public bool IsListLayout => isListLayout;
    public bool IsHorizontalLayout => !isListLayout;
    public bool OverviewExpanded => overviewExpanded;
    public bool IsFavorite => favorite;
    public bool CanFavorite => library is not null && !favoriteBusy;
    public bool Applying { get; private set; }

    private string DirectoryMode => snapshot?.Directory.Mode ?? "empty";
    public bool HasMultipleSeasons => Seasons.Count > 1;
    public bool HasSingleNonFirstSeason => Seasons.Count == 1 && Seasons[0].Season >= 2;
    public string SingleSeasonLabel => HasSingleNonFirstSeason ? Seasons[0].Label : "";
    public bool HasSeasons => HasMultipleSeasons || HasSingleNonFirstSeason;
    public bool HasEpisodeRanges => episodeRanges.Count > 1;
    public bool HasEpisodeNavigation => HasSeasons || HasEpisodeRanges;
    public bool HasSeasonsAndRanges => HasSeasons && HasEpisodeRanges;
    public bool HasImageEpisodes => DirectoryMode is "episodes" or "files" && Episodes.Count > 0;
    public bool ShowEpisodeCards => HasImageEpisodes && IsHorizontalLayout;
    public bool ShowEpisodeList => HasImageEpisodes && IsListLayout;
    public bool ShowMovieCandidates => DirectoryMode == "movies" && Candidates.Count > 0;

    internal JsonElement DirectoryRawItems => snapshot?.Directory.RawItems ?? default;
    internal string ActiveItemId =>
        Episodes.FirstOrDefault(e => e.IsSelected)?.Identity ??
        Candidates.FirstOrDefault(c => c.IsSelected)?.Id ??
        snapshot?.Player.Current?.CandidateId ?? "";

    public bool CanBrowseRaw => HasExecution &&
        DirectoryRawItems.ValueKind == JsonValueKind.Array && DirectoryRawItems.GetArrayLength() > 0 &&
        ListError.Length == 0 && (!ListLoading || Episodes.Count > 0 || Candidates.Count > 0);

    public bool HasMoreCandidates => snapshot?.SourceMenu.CanLoadMore == true || snapshot?.SourceMenu.LoadingMore == true;
    public bool CanSearchMore => HasExecution && !NoSources && !searchMoreBusy &&
        snapshot?.SourceMenu.CanLoadMore == true && !snapshot.SourceMenu.LoadingMore;
    public bool SearchingMore => searchMoreBusy || snapshot?.SourceMenu.LoadingMore == true;
    public bool PreviewEpisodes => snapshot?.Directory.PreviewEpisodes == true;
    public bool CanTogglePreview => HasExecution && snapshot?.Directory.CanTogglePreview == true;

    public bool CanLoadMoreEpisodes => SourceId == "smart" && HasExecution && !episodesMoreBusy &&
        snapshot?.Directory.CanLoadMore == true && !snapshot.Directory.LoadingMore;

    public bool ListLoading => !(retainingLoadedPresentation && (Episodes.Count > 0 || Candidates.Count > 0)) && (snapshot is null || snapshot.Directory.Loading);
    public string ListError => ShowListStatus && snapshot?.Directory.Error is { Length: > 0 } err && err != "NO_VIDEO_SOURCES"
        ? FilmPlaybackError.Message(err, "加载失败")
        : "";
    public bool ShowListStatus => !TerminalNoSources && Episodes.Count == 0 && Candidates.Count == 0;
    public bool ShowListLoading => ShowListStatus && ListError.Length == 0 && (ListLoading || (NoSources && SourcesPending));
    public string ListStatus => ListError.Length > 0 ? ListError :
        NoSources && SourcesPending ? "正在加载站点源…" :
        ListLoading ? "加载中…" :
        DirectoryMode == "movies" ? "暂无片源" : "暂无选集";
    public string ListMessage => ListStatus;
    public bool ShowListMessage => ShowListStatus && !ShowListLoading;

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
    public bool IsMovie => string.Equals(snapshot?.Work.Kind ?? Entry.Kind, "movie", StringComparison.Ordinal) || string.Equals(DirectoryMode, "movies", StringComparison.Ordinal);
    public bool CanShortVideo => HasExecution && !NoSources;
    public string ShortVideoTitle
    {
        get
        {
            string episodeLabel = snapshot?.Player.ActiveEpisode is int episode && episode > 0
                ? $"第{episode:D2}集" : PlayerEpisodeLabel;
            return !string.IsNullOrWhiteSpace(Title) && !string.IsNullOrWhiteSpace(episodeLabel)
                ? $"{Title}·{episodeLabel}" : !string.IsNullOrWhiteSpace(Title) ? Title : episodeLabel;
        }
    }
    public string PlayerTopTitle => !string.IsNullOrWhiteSpace(Title) && !string.IsNullOrWhiteSpace(PlayerEpisodeLabel)
        ? $"{Title}·{PlayerEpisodeLabel}" : Title;

    public bool HasCurrent => HasExecution && Session.CurrentOccurrenceId is { Length: > 0 };
    public string PlayerSourceLabel => Session.FastStartDisplaySourceLabel is { Length: > 0 } cachedSource
        ? cachedSource : snapshot?.Player.ActiveSourceLabel is { Length: > 0 } source
            ? source : snapshot?.Player.Current?.SourceLabel ?? "";
    public string PlayerEpisodeLabel => snapshot?.Player.ActiveEpisodeLabel ?? "";

    public string StatusText =>
        ExecutionFailed ? FilmPlaybackError.Message(Session.ExecutionError, "播放状态提交失败") :
        connectionError.Length > 0 ? FilmPlaybackError.Message(connectionError, "连接失败") :
        NoSources && SourcesPending ? "正在加载站点源…" :
        TerminalNoSources ? "暂无可用视频源" :
        PlayerStage switch
        {
            "loading" => "加载片源…",
            "searching" or "history" or "manual" or "cached" => "匹配片源…",
            "resolving" => "正在获取播放地址…",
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

    internal void SeedCachedPresentation(FilmPlaybackSnapshot? cached)
    {
        if (cached is null) return;
        snapshot = cached;
        workInfo = cached.Work;
        SynchronizeSelections(sources, cached.SourceMenu.Options);
        SynchronizeSelections(lines, cached.LineMenu.Options);
        SynchronizeSelections(seasons, cached.Directory.Seasons);
        foreach (var season in seasons) season.IsSelected = season.Season == cached.Directory.SelectedSeason;
        EpisodeDirectory.Apply(cached.Directory.Mode, cached.Directory.Items, Poster, Overview, EpisodeFallbackCandidates);
        SynchronizeCards(recommendations, cached.Work.RelatedCards);
        UpdateEpisodeRanges();
        seededFromCache = true;
        retainingLoadedPresentation = true;
        Changed("");
    }

    internal void Apply(FilmPlaybackSnapshot value, bool preserveExistingPresentation = false)
    {
        bool oldCanShortVideo = CanShortVideo;
        bool oldCanLoadMore = CanLoadMoreEpisodes;
        bool oldIsMovie = IsMovie;
        bool wasApplying = Applying;
        Applying = true;
        try
        {
            string previousTargetId = TargetId;
            var previous = snapshot;
            string previousTitle = Title;
            string previousEpisodeLabel = PlayerEpisodeLabel;
            int? previousActiveEpisode = previous?.Player.ActiveEpisode;
            string previousBackdrop = DisplayBackdrop;
            var previousBackdropCandidates = DisplayBackdropCandidates;
            var previousWork = workInfo;

            if (preserveExistingPresentation && snapshot is not null && !snapshot.NoSources &&
                (Episodes.Count > 0 || Candidates.Count > 0 || !string.IsNullOrEmpty(workInfo?.Summary) || snapshot.EntryResolution == "matched"))
            {
                retainingLoadedPresentation = true;
            }
            bool transitionalRestore = retainingLoadedPresentation && (value.EntryResolution == "loading" ||
                (value.Directory.Loading && value.Directory.Items.ValueKind == JsonValueKind.Array && value.Directory.Items.GetArrayLength() == 0) ||
                (value.NoSources && value.SourcesPending)) && string.IsNullOrEmpty(value.Directory.Error);
            if (transitionalRestore) return;
            retainingLoadedPresentation = false;

            bool onlySourceMenuChanged = previous is not null && !previous.SourceMenu.SameContent(value.SourceMenu) &&
                previous.SourceMenu.SelectedId == value.SourceMenu.SelectedId && previous.LineMenu.SameContent(value.LineMenu) &&
                previous.Directory.SameContent(value.Directory) && previous.Work.SameContent(value.Work) &&
                previous.Player.SamePresentation(value.Player) && previous.NoSources == value.NoSources && previous.SourcesPending == value.SourcesPending;
            snapshot = value;
            if (previousBackdrop != DisplayBackdrop) Changed(nameof(DisplayBackdrop));
            if (!previousBackdropCandidates.SequenceEqual(DisplayBackdropCandidates, StringComparer.Ordinal))
                Changed(nameof(DisplayBackdropCandidates));
            workInfo = value.Work;
            if (previousWork?.Logo != workInfo.Logo) { Changed(nameof(Logo)); Changed(nameof(HasLogo)); }
            if (value.NoSources || !string.IsNullOrEmpty(value.Directory.Error))
            {
                Session.InvalidatePresentationCache(Entry);
            }
            else if (!value.Directory.Loading && value.EntryResolution != "loading" &&
                (value.EntryResolution == "matched" || value.Directory.Items.ValueKind == JsonValueKind.Array && value.Directory.Items.GetArrayLength() > 0 || value.Work.Summary.Length > 0))
            {
                Session.RememberPresentation(Entry, value);
            }

            if (previousTargetId != TargetId) favorite = false;

            bool metadataChanged = previous is null || (previousWork is { } oldWork
                ? !oldWork.SameContent(workInfo)
                : workInfo is not null);

            if (SynchronizeSelections(sources, value.SourceMenu.Options)) Changed(nameof(Sources));

            if (SynchronizeSelections(lines, value.LineMenu.Options)) Changed(nameof(Lines));
            if (SynchronizeSelections(seasons, value.Directory.Seasons))
            {
                Changed(nameof(Seasons));
                Changed(nameof(HasMultipleSeasons));
                Changed(nameof(HasSingleNonFirstSeason));
                Changed(nameof(SingleSeasonLabel));
                Changed(nameof(HasSeasons));
                Changed(nameof(HasEpisodeNavigation));
                Changed(nameof(HasSeasonsAndRanges));
            }
            int? selectedSeason = value.Directory.SelectedSeason;
            foreach (var season in seasons) season.IsSelected = season.Season == selectedSeason;

            bool directoryChanged = false;
            bool sameBrowseScope = previous is not null && previous.SourceMenu.SelectedId == value.SourceMenu.SelectedId && previous.Directory.SelectedSeason == value.Directory.SelectedSeason;
            bool keepExistingWhileRefreshing = value.Directory.Loading && sameBrowseScope &&
                (Episodes.Count > 0 || Candidates.Count > 0) &&
                value.Directory.Items.ValueKind == JsonValueKind.Array &&
                value.Directory.Items.GetArrayLength() == 0;
            if (!keepExistingWhileRefreshing)
            {
                directoryChanged = EpisodeDirectory.Apply(value.Directory.Mode, value.Directory.Items, Poster, Overview, EpisodeFallbackCandidates);
            }
            EpisodeDirectory.SyncPlaying(Session.HasOutput && Session.IsPlaying);
            if (UpdateEpisodeRanges()) directoryChanged = true;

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
            bool sourcesStateChanged = previous is null || previous.SourcesPending != value.SourcesPending || previous.NoSources != value.NoSources;
            if (onlySourceMenuChanged)
            {
                Changed(nameof(Sources)); Changed(nameof(CanBrowseSources)); Changed(nameof(HasMoreCandidates));
                Changed(nameof(CanSearchMore)); Changed(nameof(SearchingMore)); Changed(nameof(SourcePlaceholder));
            }
            else if (previous is null || !previous.SourceMenu.SameContent(value.SourceMenu) || !previous.LineMenu.SameContent(value.LineMenu) || !previous.Directory.SameContent(value.Directory) || metadataChanged || sourcesStateChanged) Changed("");
            if (previous is null || previous.SourceMenu.LoadingMore != value.SourceMenu.LoadingMore) Changed(nameof(SearchingMore));
            if (previous?.ReportError != value.ReportError) Changed(nameof(ReportFailed));
            if (previous is null || previous.Player.ShortVideo != value.Player.ShortVideo) Changed(nameof(ShortVideo));
            if (previous is null || previousTitle != Title || previousEpisodeLabel != PlayerEpisodeLabel || previousActiveEpisode != value.Player.ActiveEpisode) Changed(nameof(ShortVideoTitle));
            if (previous is null || previousTitle != Title || previousEpisodeLabel != PlayerEpisodeLabel || previousActiveEpisode != value.Player.ActiveEpisode) Changed(nameof(PlayerTopTitle));
            if (CanShortVideo != oldCanShortVideo) Changed(nameof(CanShortVideo));
            if (oldCanLoadMore != CanLoadMoreEpisodes) Changed(nameof(CanLoadMoreEpisodes));
            if (IsMovie != oldIsMovie) Changed(nameof(IsMovie));
            if (previous is null || !previous.Player.SamePresentation(value.Player) || previous.Stage != value.Stage || previous.Error != value.Error || previous.ReportError != value.ReportError || sourcesStateChanged) NotifyPlayback();
        }
        finally
        {
            Applying = wasApplying;
        }
    }

    internal void ExecutionEnded()
    {
        retainingLoadedPresentation = false;
        EpisodeDirectory.SyncPlaying(false);
        NotifyPlayback();
    }

    internal void SyncPlaying() => EpisodeDirectory.SyncPlaying(Session.HasOutput && Session.IsPlaying);

    private bool UpdateEpisodeRanges()
    {
        var next = BuildEpisodeRanges(Episodes);
        if (episodeRanges.Count == next.Count &&
            episodeRanges.Zip(next).All(pair => pair.First == pair.Second))
        {
            return false;
        }
        episodeRanges = next;
        Changed(nameof(EpisodeRanges));
        Changed(nameof(HasEpisodeRanges));
        Changed(nameof(HasEpisodeNavigation));
        Changed(nameof(HasSeasonsAndRanges));
        return true;
    }

    internal FilmEpisodeRange? SetVisibleEpisodeRangeByNumber(int? episodeNumber)
    {
        if (episodeNumber is not int number || episodeRanges.Count == 0) return null;
        FilmEpisodeRange? match = null;
        for (int index = 0; index < episodeRanges.Count; index++)
        {
            var range = episodeRanges[index];
            if (number >= range.Start && number <= range.End)
            {
                match = range;
                break;
            }
        }
        if (match is null) return null;
        SetVisibleEpisodeRange(match);
        return match;
    }

    internal void SetVisibleEpisodeRange(FilmEpisodeRange target)
    {
        if (episodeRanges.Count == 0) return;
        for (int index = 0; index < episodeRanges.Count; index++)
        {
            var range = episodeRanges[index];
            bool selected = range == target;
            if (range.IsSelected != selected) range.IsSelected = selected;
        }
    }

    private static IReadOnlyList<FilmEpisodeRange> BuildEpisodeRanges(IReadOnlyList<FilmEpisodeItem> episodes)
    {
        int count = 0, min = int.MaxValue, max = 0;
        for (int index = 0; index < episodes.Count; index++)
        {
            int number = episodes[index].Number ?? 0;
            if (number <= 0) continue;
            count++;
            if (number < min) min = number;
            if (number > max) max = number;
        }
        if (count < 2) return [];
        var ranges = new List<FilmEpisodeRange>();
        int firstBlock = ((min - 1) / FilmEpisodeRange.BlockSize) * FilmEpisodeRange.BlockSize + 1;
        for (int start = firstBlock; start <= max; start += FilmEpisodeRange.BlockSize)
        {
            int end = start + FilmEpisodeRange.BlockSize - 1;
            int targetIndex = -1;
            for (int index = 0; index < episodes.Count; index++)
            {
                if (episodes[index].Number is int number && number >= start && number <= end)
                {
                    targetIndex = index;
                    break;
                }
            }
            if (targetIndex >= 0) ranges.Add(new FilmEpisodeRange($"{start}-{end}", targetIndex, start, end));
        }
        var selectedNumber = episodes.FirstOrDefault(e => e.IsSelected)?.Number;
        foreach (var range in ranges)
            range.IsSelected = selectedNumber is int selected && selected >= range.Start && selected <= range.End;
        return ranges;
    }

    internal void SetConnectionError(string code)
    {
        if (code.Length > 0) retainingLoadedPresentation = false;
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

    internal async Task SearchMoreSourcesAsync(bool manual = true)
    {
        if (!CanSearchMore) return;
        searchMoreBusy = true;
        Changed(nameof(CanSearchMore));
        Changed(nameof(SearchingMore));
        try { await Session.CommandAsync("search.more", new { manual }); }
        finally
        {
            searchMoreBusy = false;
            Changed(nameof(CanSearchMore));
            Changed(nameof(SearchingMore));
        }
    }

    internal async Task LoadMoreEpisodesAsync()
    {
        if (!CanLoadMoreEpisodes) return;
        episodesMoreBusy = true;
        Changed(nameof(CanLoadMoreEpisodes));
        try { await Session.CommandAsync("episodes.more"); }
        finally
        {
            episodesMoreBusy = false;
            Changed(nameof(CanLoadMoreEpisodes));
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

    internal event Action<string>? NoticeRequested;
    internal void NotifyNotice(string message) => NoticeRequested?.Invoke(message);

    private void Changed(string name) => PropertyChanged?.Invoke(this, new(name));
    private FilmSelection? selectedMetadataSource;

    private bool HasSourceId(string id) =>
        Sources.Any(s => string.Equals(s.Id, id, StringComparison.Ordinal));

    internal Task<FilmSourceInspectResult> InspectSourceAsync(FilmSelection value, bool refresh = false, CancellationToken token = default)
    {
        dispatcher.VerifyAccess();
        if (!HasSourceId(value.Id)) throw new FilmPlaybackException("INVALID_REQUEST");
        return Session.InspectBrowseSourceAsync(this, value.Id, refresh, token);
    }

    internal async Task BrowseSourceAsync(FilmSelection value, string? lineId = null, CancellationToken token = default)
    {
        dispatcher.VerifyAccess();
        if (!HasSourceId(value.Id)) throw new FilmPlaybackException("INVALID_REQUEST");
        bool isMetadata = value.Kind is "tmdb" or "douban";
        string? effectiveLineId = value.Kind is "tmdb" or "douban" or "smart" ? null : lineId;
        selectedMetadataSource = isMetadata ? value : null;
        await Session.CommitBrowseSourceAsync(this, value.Id, effectiveLineId, token: token);
        if (isMetadata && preferences is not null && ReferenceEquals(selectedMetadataSource, value) && HasSourceId(value.Id))
        {
            await preferences.SavePreferencesAsync(
                FilmPreferences.Defaults with { MetadataViewProvider = value.Kind },
                "metadataViewProvider");
        }
    }

    internal Task BrowseLineAsync(FilmSelection value, CancellationToken token = default)
    {
        dispatcher.VerifyAccess();
        if (!Lines.Any(l => string.Equals(l.Id, value.Id, StringComparison.Ordinal)))
            throw new FilmPlaybackException("INVALID_REQUEST");
        return Session.CommitBrowseLineAsync(this, value.Id, token);
    }

    internal Task BrowseSeasonAsync(FilmSelection value)
    {
        if (!Seasons.Contains(value) || value.Season is not { } season)
            return Task.CompletedTask;
        return Session.CommandAsync("browse.season", new { season });
    }
    public string Title => workInfo?.Title is { Length: > 0 } t ? t : Entry.Title;
    public string Logo => workInfo?.Logo ?? "";
    public bool HasLogo => Logo.Length > 0;
    internal bool SeededFromCache => seededFromCache;
    internal int EpisodeFallbackCandidatesCount => EpisodeFallbackCandidates.Count;
    private IReadOnlyList<string> EpisodeFallbackCandidates
    {
        get
        {
            var values = new List<string>();
            void Add(string? address) { if (!string.IsNullOrWhiteSpace(address) && !values.Contains(address, StringComparer.Ordinal)) values.Add(address); }
            foreach (var address in DisplayBackdropCandidates) Add(address);
            Add(Poster);
            return values;
        }
    }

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

    public string Overview => workInfo?.Summary ?? "";
    public bool HasOverview => Overview.Length > 0;
    public string SingleLineMetadata
    {
        get
        {
            var values = new List<string>(6);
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
            if (HasScore) values.Add($"★ {Score}");
            if (Genres.Length > 0) values.Add(Genres);
            return string.Join(" · ", values);
        }
    }

    public bool HasSingleLineMetadata => SingleLineMetadata.Length > 0;
    private string PlayerStage => HasExecution ? Session.SnapshotFor(this)?.Stage ?? "idle" : "idle";

    private string PlayerPanValue => PlayerProviderFamily(
        Session.FastStartDisplayPan is { Length: > 0 } cachedPan ? cachedPan :
        snapshot?.Player.ActivePan is { Length: > 0 } pan ? pan : snapshot?.Player.Current?.Provider ?? "");

    private string PlayerQualityValue =>
        Session.FastStartDisplayQuality is { Length: > 0 } cachedQuality ? cachedQuality :
        snapshot?.Player.ActiveQuality is { Length: > 0 } q ? q : snapshot?.Player.Current?.Quality ?? "";

    private bool HasActivePlaybackSource => snapshot?.Player.Current is not null || Session.HasOutput;

    public string PlayerPanLabel => PlayerPanValue.Length > 0
        ? PlayerPanName(PlayerPanValue)
        : HasActivePlaybackSource ? "其他" : "网盘";

    public string PlayerQualityLabel
    {
        get
        {
            if (Session.HasOutput && Session.VideoWidth > 0 && Session.VideoHeight > 0)
            {
                int maxEdge = Math.Max(Session.VideoWidth, Session.VideoHeight);
                int shortEdge = Math.Min(Session.VideoWidth, Session.VideoHeight);
                bool hdr = Session.Output is { } output && (output.NativeHdr || output.ToneMapped || output.DolbyVision);
                double fps = Session.VideoFps;
                if (maxEdge >= 7000) return "8K";
                if (maxEdge >= 3000) return hdr ? "4K·HDR" : fps >= 59 ? "4K·60帧" : "4K";
                if (maxEdge >= 2400) return "2K";
                if (maxEdge >= 1800) return "1080P";
                if (maxEdge >= 1200) return "720P";
                if (shortEdge > 0) return $"{shortEdge}P";
            }
            return PlayerQualityName(PlayerQualityValue);
        }
    }

    private bool PlayerSwitchAllowed => !ConnectionFailed && (!ExecutionFailed || Session.HasOutput);
    public bool PlayerPanVisible => PlayerSwitchAllowed && !NoSources && (PlayerPanOptions.Count > 0 || HasActivePlaybackSource);
    public bool PlayerQualityVisible => PlayerSwitchAllowed && (PlayerHasSmartMode || PlayerQualityValue.Length > 0);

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
            {
                if (!available.Any(option => option.IsSelected) && Session.HasOutput && Session.VideoWidth > 0 && Session.VideoHeight > 0)
                    return available.Select(option => option with { IsSelected = option.Label == PlayerQualityLabel }).ToArray();
                return available;
            }
            string? quality = snapshot?.Player.Current?.Quality;
            return quality is { Length: > 0 } value
                ? [new FilmPlayerOption(value, PlayerQualityName(value), value == PlayerQualityValue)]
                : [];
        }
    }

    public bool PlayerHasSmartMode => snapshot?.Player.Mode == "smart";
    public bool PlayerHasDirectMode => snapshot?.Player.Mode == "direct";

    public bool ShowPlayerSwitchActions => PlayerSwitchAllowed && !NoSources &&
        snapshot?.Player.CanSwitchSource == true && PlayerHasSmartMode;

    public bool PlayerBusy => !ConnectionFailed && !ExecutionFailed && !TerminalNoSources &&
        (snapshot is null || (NoSources && SourcesPending) || HasExecution &&
            PlayerStage is "loading" or "searching" or "history" or "manual" or "cached" or "resolving" or "pending" || Session.IsTransitioning);

    public bool PlayerBuffering => Session.HasOutput && Session.IsBuffering == true;

    public bool PlayerStatusVisible => !(PlayerStage == "idle" && CanPlay && !TerminalNoSources && !ConnectionFailed && !ExecutionFailed && !PlayerBusy) &&
        !Session.HasOutput && PlayerStatusText.Length > 0 &&
        (TerminalNoSources || PlayerBusy || !Session.HasOutput || ConnectionFailed || ExecutionFailed || PlayerStage is "error" or "unavailable");

    public string PlayerStatusText =>
        ConnectionFailed || ExecutionFailed ? StatusText :
        snapshot is null ? "加载中..." :
        NoSources && SourcesPending ? "正在加载站点源…" :
        TerminalNoSources || CurrentSnapshotError == "NO_VIDEO_SOURCES" ? "暂无可用视频源" :
        PlayerStage switch
        {
            "loading" => "加载片源…",
            "searching" or "history" or "manual" or "cached" => "匹配片源…",
            "resolving" => "正在获取播放地址…",
            "pending" => "准备播放…",
            "unavailable" => CurrentSnapshotError == "NO_MATCH" ? "未找到匹配片源"
                : FilmPlaybackError.Message(CurrentSnapshotError, "未找到匹配片源"),
            "idle" => "待播放",
            _ => StatusText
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
        "yidong" => "移动",
        "tianyi" => "天翼",
        "quark" => "夸克",
        "uc" => "UC",
        "baidu" => "百度",
        _ => "未知"
    };

    internal void NotifySessionState()
    {
        foreach (var name in new[] { nameof(CanTogglePlayback), nameof(PlayerBusy), nameof(PlayerBuffering), nameof(PlayerStatusVisible), nameof(PlayerStatusText), nameof(StatusText), nameof(PlayerPanVisible), nameof(PlayerQualityVisible), nameof(PlayerQualityLabel), nameof(PlayerSourceLabel), nameof(PlayerPanLabel) })
            Changed(name);
    }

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

public sealed class FilmEpisodeRange(string Label, int TargetIndex, int Start, int End) :
    System.ComponentModel.INotifyPropertyChanged, IEquatable<FilmEpisodeRange>
{
    internal const int BlockSize = 50;
    private bool isSelected;
    public string Label { get; } = Label;
    public int TargetIndex { get; } = TargetIndex;
    public int Start { get; } = Start;
    public int End { get; } = End;
    public bool IsSelected
    {
        get => isSelected;
        set
        {
            if (isSelected == value) return;
            isSelected = value;
            PropertyChanged?.Invoke(this, new System.ComponentModel.PropertyChangedEventArgs(nameof(IsSelected)));
        }
    }
    public event System.ComponentModel.PropertyChangedEventHandler? PropertyChanged;
    public bool Equals(FilmEpisodeRange? other) => other is not null && Label == other.Label &&
        TargetIndex == other.TargetIndex && Start == other.Start && End == other.End;
    public override bool Equals(object? obj) => obj is FilmEpisodeRange other && Equals(other);
    public override int GetHashCode() => HashCode.Combine(Label, TargetIndex, Start, End);
    public static bool operator ==(FilmEpisodeRange? left, FilmEpisodeRange? right) =>
        ReferenceEquals(left, right) || left is not null && left.Equals(right);
    public static bool operator !=(FilmEpisodeRange? left, FilmEpisodeRange? right) => !(left == right);
}
