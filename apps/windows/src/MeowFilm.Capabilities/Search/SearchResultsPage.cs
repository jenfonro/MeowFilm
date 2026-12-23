using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

/// <summary>App-level composition of existing music results and film-owned search. Owns no domain requests.</summary>
public sealed partial class SearchResultsPage : IDesktopSearchPage, IDebugModuleAdapterSource, INotifyPropertyChanged, IDisposable
{
    private readonly FilmCapability film;
    private readonly NovelCapability? novel;
    private readonly SearchResultsView view;
    private readonly SearchResultsDebugAdapter debugAdapter;
    private string query = "", tab = "overview", error = "";
    private bool canLoadMore, hasMore;
    private string metadataStatus = "", status = "";
    private bool raw, active;
    private FilmSearchSession? session;
    private double aggregateScroll, rawScroll, novelAggregateScroll, novelRawScroll;
    private readonly OwnerDispatcher dispatcher;
    private sealed record SearchPresentation(string Query, string Tab);
    public ObservableCollection<NovelSearchDisplay> NovelCards { get; } = [];
    private void SyncNovelCards(IReadOnlyList<NovelSearchDisplay> next) { var keep = next.Select(x => x.DisplayKey).ToHashSet(StringComparer.Ordinal); for (int i = NovelCards.Count - 1; i >= 0; i--) if (!keep.Contains(NovelCards[i].DisplayKey)) NovelCards.RemoveAt(i); for (int i = 0; i < next.Count; i++) { int oldIdx = -1; for (int j = 0; j < NovelCards.Count; j++) if (StringComparer.Ordinal.Equals(NovelCards[j].DisplayKey, next[i].DisplayKey)) { oldIdx = j; break; } if (oldIdx >= 0) { var existing = NovelCards[oldIdx]; existing.Apply(next[i]); if (oldIdx != i) NovelCards.Move(oldIdx, i); } else NovelCards.Insert(i, next[i]); } Changed(nameof(NovelCards)); Changed(nameof(ShowNovelLoading)); }
    public bool ShowNovelLoading => NovelCards.Count > 0 && NovelLoading;
    public string NovelProgressText => novel is { } n && n.Search.States.Count > 0 ? $"书源 {n.Search.States.Count(s => s.Status is "完成" or "失败" or "已取消")}/{n.Search.States.Count}" : "";
    public bool NovelLoading => novel?.Search.Loading == true;
    private SearchPresentation? presentation;
    private bool disposed;
    private CancellationTokenSource? novelPresentation;
    private readonly ObservableCollection<FilmSearchCardItem> emptyCards = [];
    private ObservableCollection<FilmSearchCardItem> shownCards;
    public IDebugModuleAdapter DebugAdapter => debugAdapter;
    internal bool FilmLoading => session?.Loading ?? false;
    public SearchResultsPage(OwnerDispatcher dispatcher, MusicCapability music, FilmCapability film, NovelCapability? novel = null)
    {
        this.dispatcher = dispatcher;
        Music = music;
        shownCards = emptyCards;
        this.film = film;
        this.novel = novel;
        Tabs = Array.AsReadOnly(new[] { new SearchResultTab("overview", "综合"), new("songs", "单曲"),
            new("playlists", "歌单"), new("film", "影视"), new("novel", "小说") });
        view = new(this);
        debugAdapter = new(this);
    }
    private bool subscribed;
    private void SubscribeDomains()
    {
        if (subscribed) return;
        film.Search.Changed += FilmChanged;
        film.RuntimeRestored += RuntimeRestored;
        Music.Search.PropertyChanged += MusicSearchChanged;
        if (novel is not null) novel.SearchChanged += NovelChanged;
        subscribed = true;
    }
    private void UnsubscribeDomains()
    {
        if (!subscribed) return;
        film.Search.Changed -= FilmChanged;
        film.RuntimeRestored -= RuntimeRestored;
        Music.Search.PropertyChanged -= MusicSearchChanged;
        if (novel is not null) novel.SearchChanged -= NovelChanged;
        subscribed = false;
    }
    private void NovelChanged(object? sender, EventArgs e)
    {
        Changed(nameof(IsLoading));
        Changed(nameof(NovelLoading)); Changed(nameof(ShowNovelLoading)); Changed(nameof(NovelProgressText));
        if (!disposed && active && tab == "novel") { SyncNovelCards(novel?.Search.Cards ?? []); view.PublishNovel(); }
    }
    private void FilmChanged(object? sender, EventArgs e)
    {
        if (disposed || !active || tab != "film") return;
        var current = film.Search.Current;
        if (!ReferenceEquals(session, current)) session = current;
        PublishFilm();
    }
    private void RuntimeRestored(object? sender, EventArgs e)
    {
        if (!disposed && active && tab == "film" && query.Length > 0)
        {
            session = film.Search.Start(query);
            PublishFilm();
        }
    }
    private void MusicSearchChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (string.IsNullOrEmpty(e.PropertyName) || e.PropertyName == nameof(MusicSearchController.IsLoading))
            Changed(nameof(IsLoading));
        if (!string.IsNullOrEmpty(e.PropertyName) && e.PropertyName != nameof(MusicSearchController.SearchTab)) return;
        if (!disposed && active && tab is not ("film" or "novel") && tab != Music.Search.SearchTab)
        { tab = Music.Search.SearchTab; RefreshTabs(); view.Present(); }
    }
    public void Dispose()
    {
        if (disposed) return;
        Deactivate(); disposed = true;
        NavigateToPlaybackAsync = null; NavigationToken = null;
        NavigateToNovelAsync = null; NovelNavigationToken = null;
    }
    public string Id => "search-results";
    public string Title => "搜索";
    public string Glyph => "\uE721";
    public bool ShowInSidebar => false;
    public FrameworkElement View => view;
    public IDesktopModule ContentOwner => Music;
    internal MusicCapability Music { get; }
    public IReadOnlyList<DesktopSearchTarget> Targets { get; } = [new("music", "音乐"), new("film", "影视"), new("novel", "小说")];
    public string SelectedTarget => tab is "film" or "novel" ? tab : "music";
    public string SelectedTab => tab;
    public string Query => query;
    public bool IsLoading => active && (tab == "film" ? FilmLoading : tab == "novel" ? (novel?.Search.Loading ?? false) : Music.Search.IsLoading);
    public IReadOnlyList<SearchResultTab> Tabs { get; }
    public ObservableCollection<FilmSearchCardItem> Cards => shownCards;
    public string Error => error;
    public bool NovelToolsVisible => tab == "novel";
    public bool FilmToolsOnlyVisible => tab == "film";
    public bool RawListMode
    {
        get => raw;
        set
        {
            if (raw == value) return;
            RememberScroll(); raw = value; Changed();
            if (tab == "novel" && novel is not null) _ = SetNovelRawModeAsync(value);
            else { PublishFilm(); RestoreScroll(); }
        }
    }
    private async Task SetNovelRawModeAsync(bool value)
    {
        try
        {
            await novel!.Search.SetRawModeAsync(value);
            if (!disposed && active && tab == "novel") RestoreScroll();
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { MeowFilm.Core.Debug.DebugLog.Warn(MeowFilm.Core.Debug.DebugCategories.Search, "novel.raw_mode", "Toggle novel raw mode failed", error: ex); }
    }
    public bool CanLoadMore => canLoadMore;
    public bool HasMore => hasMore;
    public string MetadataStatus => metadataStatus;
    internal int FilmSitesCompleted => session?.SitesCompleted ?? 0;
    internal int FilmSitesTotal => session?.SitesTotal ?? 0;
    internal string FilmMetadataError => session?.MetadataError ?? "";
    public string SiteProgressText => session is { SitesTotal: > 0 } current ? $"站源 {current.SitesCompleted}/{current.SitesTotal}" : "";
    public string Status => status;
    public bool ShowFilmState => Cards.Count == 0 && Status.Length > 0 && !IsLoading;
    public bool ShowFilmEmptyLoading => Cards.Count == 0 && IsLoading;
    public bool ShowFilmLoading => Cards.Count > 0 && IsLoading;
    internal void ReportNavigationError() { error = "搜索暂时不可用"; Changed(nameof(Error)); }
    public Func<FilmCardItem, CancellationToken, Task>? NavigateToPlaybackAsync { get; set; }
    public Func<CancellationToken>? NavigationToken { get; set; }
    public Func<NovelOpenRequest, CancellationToken, Task>? NavigateToNovelAsync { get; set; }
    public Func<CancellationToken>? NovelNavigationToken { get; set; }
    internal NovelCapability? Novel => novel;
    public event PropertyChangedEventHandler? PropertyChanged;

    public async Task ActivateAsync(CancellationToken cancellationToken = default)
    {
        dispatcher.VerifyAccess();
        cancellationToken.ThrowIfCancellationRequested();
        ObjectDisposedException.ThrowIf(disposed, this);
        RetireNovel();
        active = true;
        SubscribeDomains();
        var operation = presentation = new SearchPresentation(query, tab);
        if (tab is not ("film" or "novel") && query.Length > 0)
            await PresentMusicAsync(operation, query, tab, submit: false, cancellationToken);
        else if (tab == "film" && query.Length > 0) session = film.Search.Start(query, cancellationToken);
        else if (tab == "novel" && novel is not null && query.Length > 0)
            await PresentNovelAsync(operation, query, BeginNovel(cancellationToken));
        if (!IsCurrent(operation, cancellationToken)) return;
        view.Present();
        if (tab == "film") PublishFilm();
        RestoreScroll();
    }
    public void Deactivate()
    {
        RememberScroll();
        active = false;
        Changed(nameof(IsLoading));
        UnsubscribeDomains();
        presentation = null;
        Music.Search.Deactivate();
        _ = film.Search.StopAsync();
        RetireNovel();
        if (novel is not null) novel.SearchWebOwner = null;
    }
    public async Task SubmitAsync(string query, string target, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        ObjectDisposedException.ThrowIf(disposed, this);
        active = true;
        SubscribeDomains();
        query = query.Trim();
        ArgumentException.ThrowIfNullOrEmpty(query);
        if (target is not ("music" or "film" or "novel")) throw new ArgumentException("Unknown search target.", nameof(target));
        RetireNovel();
        RememberScroll();
        if (this.query != query)
        {
            this.query = query;
            aggregateScroll = rawScroll = novelAggregateScroll = novelRawScroll = 0;
            film.Search.InvalidateQuery(query);
            session = null;
            if (target != "film") PublishFilm();
            Changed(nameof(Query));
        }
        error = ""; Changed(nameof(Error));
        tab = target is "film" or "novel" ? target : "overview";
        var operation = presentation = new SearchPresentation(query, tab);
        RefreshTabs();
        view.Present();
        if (target == "film") { session = film.Search.Start(query, token); PublishFilm(); }
        else
        {
            _ = film.Search.StopAsync();
            if (!IsCurrent(operation, token)) return;
            if (target == "novel") await PresentNovelAsync(operation, query, BeginNovel(token));
            else await PresentMusicAsync(operation, query, "overview", submit: true, token);
        }
        if (IsCurrent(operation, token)) { view.Present(); RestoreScroll(); }
    }
    public async Task OpenTabAsync(string next)
    {
        if (!active || next == tab || !Tabs.Any(item => item.Id == next) || query.Length == 0) return;
        string word = query;
        RememberScroll();
        bool leavingFilm = tab == "film" && next != "film";
        RetireNovel();
        tab = next;
        var operation = presentation = new SearchPresentation(word, next);
        RefreshTabs();
        error = ""; Changed(nameof(Error));
        view.Present();
        if (leavingFilm) _ = film.Search.StopAsync();
        CancellationToken token = default;
        try
        {
            token = next == "novel" ? NovelNavigationToken?.Invoke() ?? default : NavigationToken?.Invoke() ?? default;
            if (!IsCurrent(operation, token)) return;
            if (next == "film") { session = film.Search.Start(word, token); PublishFilm(); }
            else if (next == "novel") await PresentNovelAsync(operation, word, BeginNovel(token));
            else await PresentMusicAsync(operation, word, next, submit: false, token);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            DebugLog.Warn(DebugCategories.Search, "search.results", "tab.open.failed",
                new { tab = next, query = word }, error: ex);
            if (IsCurrent(operation, token)) { error = "搜索暂时不可用"; Changed(nameof(Error)); }
        }
        if (IsCurrent(operation, token)) { view.Present(); RestoreScroll(); }
    }
    private CancellationToken BeginNovel(CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        novelPresentation = new CancellationTokenSource();
        return novelPresentation.Token;
    }
    private void RetireNovel()
    {
        var previous = novelPresentation; novelPresentation = null;
        previous?.Cancel(); previous?.Dispose();
        // Stop further admission and the UI waiter; dispatched runtime calls finish normally.
        novel?.Search.Cancel();
    }
    private bool IsCurrentNovel(SearchPresentation? operation, string word, CancellationToken token) =>
        IsCurrent(operation, token) && tab == "novel" && query == word;
    private async Task PresentNovelAsync(SearchPresentation? operation, string word, CancellationToken token)
    {
        if (novel is null) throw new InvalidOperationException("Novel search is not composed.");
        await novel.Sources.EnsureReadyAsync(token);
        await novel.Library.InitializeAsync(token);
        if (!IsCurrentNovel(operation, word, token)) return;
        var (shared, clean) = await novel.ActivateSearchAsync(word, token);
        if (!IsCurrentNovel(operation, word, token)) return;
        await shared.SetRawModeAsync(raw, token);
        SyncNovelCards(shared.Cards);
        Changed(nameof(NovelProgressText)); Changed(nameof(NovelLoading)); Changed(nameof(ShowNovelLoading)); Changed(nameof(IsLoading));
        view.PublishNovel();
        _ = ObserveNovelSearchAsync(operation, word, shared, clean, token);
    }
    private async Task ObserveNovelSearchAsync(SearchPresentation? operation, string word, NovelSearch shared, string clean, CancellationToken token)
    {
        try { await shared.StartAsync(clean, token); }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            DebugLog.Warn(DebugCategories.Search, "search.results", "novel.search.failed", new { query = word }, error: ex);
            if (IsCurrentNovel(operation, word, token)) { error = "小说搜索失败"; Changed(nameof(Error)); }
        }
    }
    private void StartNovel(SearchPresentation? operation, string word, CancellationToken token)
    {
        _ = Observe();
        async Task Observe()
        {
            try { await novel!.Search.StartAsync(word, token); }
            catch (OperationCanceledException) { }
            catch (Exception ex)
            {
                DebugLog.Warn(DebugCategories.Search, "search.results", "novel.search.failed",
                    new { query = word }, error: ex);
                if (IsCurrentNovel(operation, word, token)) { error = "小说搜索失败"; Changed(nameof(Error)); }
            }
        }
    }
    internal async Task LoadMoreNovelAsync()
    {
        if (!active || tab != "novel" || novel is null || novelPresentation is null) return;
        var operation = presentation; string word = query; var token = novelPresentation.Token;
        try { await novel.Search.LoadMoreAsync(token); }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            DebugLog.Warn(DebugCategories.Search, "search.results", "novel.loadMore.failed",
                new { query = word }, error: ex);
            if (IsCurrentNovel(operation, word, token)) { error = "小说搜索失败"; Changed(nameof(Error)); }
        }
    }
    public async Task OpenNovelAsync(NovelSearchDisplay card)
    {
        if (!active || tab != "novel" || novel is null || NavigateToNovelAsync is null) return;
        var operation = presentation; string word = query;
        CancellationToken token = default;
        try
        {
            token = NovelNavigationToken?.Invoke() ?? default;
            using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(token,
                novelPresentation?.Token ?? default);
            var frozen = new NovelOpenRequest(card.PrimaryBook, card.Candidates.ToArray(), card.Title);
            await NavigateToNovelAsync(frozen, lifetime.Token);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            DebugLog.Warn(DebugCategories.Search, "search.results", "novel.open.failed",
                new { query = word, name = card.Title }, error: ex);
            if (IsCurrentNovel(operation, word, token)) { error = "无法打开书籍"; Changed(nameof(Error)); }
        }
    }
    private bool IsCurrent(SearchPresentation? operation, CancellationToken token) =>
        !disposed && active && operation is not null && operation == presentation && !token.IsCancellationRequested;
    private async Task PresentMusicAsync(SearchPresentation? operation, string word, string next, bool submit, CancellationToken token)
    {
        if (!IsCurrent(operation, token)) return;
        await Music.Search.BeginSearchAsync(word, next);
    }
    public Task LoadMoreAsync() => film.Search.LoadMoreAsync();
    public Task OpenCardAsync(FilmSearchCardItem item) =>
        Cards.Contains(item) ? OpenCardAsync(item.ToCard()) : Task.CompletedTask;
    public async Task OpenCardAsync(FilmCardItem item)
    {
        if (!active || tab != "film" || item.SearchContext is null ||
            !Cards.Any(card => ReferenceEquals(card.SearchContext, item.SearchContext)) || NavigateToPlaybackAsync is null) return;
        var operation = presentation;
        CancellationToken token = default;
        try { token = NavigationToken?.Invoke() ?? default; await NavigateToPlaybackAsync(item, token); }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            DebugLog.Warn(DebugCategories.Search, "search.results", "film.open.failed",
                new { query, title = item.Title }, error: ex);
            if (IsCurrent(operation, token) && tab == "film") { error = "无法打开影片"; Changed(nameof(Error)); }
        }
    }
    private void PublishFilm()
    {
        Changed(nameof(IsLoading));
        Changed(nameof(SiteProgressText));
        string nextError = session?.Error is { Length: > 0 } failure ? FilmPlaybackError.Message(failure, "搜索不可用") : "";
        if (error != nextError) { error = nextError; Changed(nameof(Error)); }
        var cards = (raw ? session?.RawCardItems : session?.CardItems) ?? emptyCards;
        if (!ReferenceEquals(shownCards, cards))
        {
            shownCards = cards;
            Changed(nameof(Cards));
        }
        bool nextCanLoadMore = session?.CanLoadMore == true;
        if (canLoadMore != nextCanLoadMore) { canLoadMore = nextCanLoadMore; Changed(nameof(CanLoadMore)); }
        bool nextHasMore = session?.HasMore == true;
        if (hasMore != nextHasMore) { hasMore = nextHasMore; Changed(nameof(HasMore)); }
        string nextMetadataStatus = session?.MetadataState switch
        {
            FilmSearchChannelState.Error => session?.MetadataError switch
            {
                "NETWORK_ERROR" => "TMDB 网络异常",
                "TIMEOUT" => "TMDB 请求超时",
                "AUTH_FAILED" or "PERMISSION_DENIED" or "UNAUTHORIZED" => "TMDB 认证失败",
                "UPSTREAM_FORMAT" => "TMDB 数据格式错误",
                "UPSTREAM_HTTP" => "TMDB 服务异常",
                "NOT_CONFIGURED" => "TMDB 未配置",
                "CLOSED" or "CANCELLED" => "",
                _ => "TMDB 请求失败"
            },
            FilmSearchChannelState.Loading => "TMDB 加载中…",
            _ => ""
        };
        if (metadataStatus != nextMetadataStatus) { metadataStatus = nextMetadataStatus; Changed(nameof(MetadataStatus)); }
        string nextStatus = session is null ? "" : session.Loading ? "" :
            Cards.Count > 0 ? "" : session.SitesState == FilmSearchChannelState.Cancelled ? "已取消" :
            session.SitesState == FilmSearchChannelState.NoSources ? "无可用搜索来源" :
            !string.IsNullOrEmpty(nextError) ? nextError : "暂无结果";
        if (status != nextStatus) { status = nextStatus; Changed(nameof(Status)); }
        Changed(nameof(ShowFilmState));
        Changed(nameof(ShowFilmEmptyLoading));
        Changed(nameof(ShowFilmLoading));
    }
    private void RefreshTabs()
    {
        foreach (var item in Tabs) item.Select(item.Id == tab);
        Changed(nameof(SelectedTab)); Changed(nameof(SelectedTarget)); Changed(nameof(NovelToolsVisible)); Changed(nameof(FilmToolsOnlyVisible));
    }
    private void RememberScroll()
    {
        if (tab == "novel") { if (raw) novelRawScroll = view.NovelScroll?.VerticalOffset ?? 0; else novelAggregateScroll = view.NovelScroll?.VerticalOffset ?? 0; return; }
        if (tab != "film") return;
        if (raw) rawScroll = view.FilmScroll?.VerticalOffset ?? 0; else aggregateScroll = view.FilmScroll?.VerticalOffset ?? 0;
    }
    private void RestoreScroll()
    {
        if (!active || tab is not ("film" or "novel")) return;
        if (tab == "film") view.RestoreFilmScroll(raw ? rawScroll : aggregateScroll);
        else view.RestoreNovelScroll(raw ? novelRawScroll : novelAggregateScroll);
    }
    private void Changed([CallerMemberName] string? name = null) => PropertyChanged?.Invoke(this, new(name));
}

public sealed class SearchResultTab(string id, string label) : INotifyPropertyChanged
{
    public string Id { get; } = id;
    public string Label { get; } = label;
    public string AccessibleName => Label + "搜索结果";
    public bool Selected { get; private set; }
    public event PropertyChangedEventHandler? PropertyChanged;
    internal void Select(bool value)
    {
        if (Selected == value) return;
        Selected = value;
        PropertyChanged?.Invoke(this, new(nameof(Selected)));
    }
}
