using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;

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
    private string? musicLocation;
    private FilmSearchSession? session;
    private double aggregateScroll, rawScroll, novelScroll;
    private long submission;
    private bool disposed, changingMusic;
    private CancellationTokenSource? novelPresentation;
    private readonly SemaphoreSlim musicGate = new(1, 1);
    private readonly ObservableCollection<FilmSearchCardItem> emptyCards = [];
    private ObservableCollection<FilmSearchCardItem> shownCards;
    public IDebugModuleAdapter DebugAdapter => debugAdapter;
    internal bool FilmLoading => session?.Loading ?? false;
    public SearchResultsPage(MusicCapability music, FilmCapability film, NovelCapability? novel = null)
    {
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
        if (novel is not null) novel.Search.Changed += NovelChanged;
        subscribed = true;
    }
    private void UnsubscribeDomains()
    {
        if (!subscribed) return;
        film.Search.Changed -= FilmChanged;
        film.RuntimeRestored -= RuntimeRestored;
        Music.Search.PropertyChanged -= MusicSearchChanged;
        if (novel is not null) novel.Search.Changed -= NovelChanged;
        subscribed = false;
    }
    private void NovelChanged(object? sender, EventArgs e) { if (!disposed && active && tab == "novel") view.PublishNovel(); }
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
        if (e.PropertyName != nameof(MusicSearchController.SearchTab)) return;
        if (!disposed && active && !changingMusic && tab is not ("film" or "novel"))
        { tab = Music.Search.SearchTab; musicLocation = Music.CaptureNavigationLocation(); RefreshTabs(); view.Present(); }
    }
    public void Dispose()
    {
        if (disposed) return;
        Deactivate(); disposed = true;
        NavigateToPlaybackAsync = null; NavigationToken = null;
        NavigateToNovelAsync = null; NovelNavigationToken = null;
        musicGate.Dispose();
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
    public IReadOnlyList<SearchResultTab> Tabs { get; }
    public ObservableCollection<FilmSearchCardItem> Cards => shownCards;
    public string Error => error;
    public bool RawListMode
    {
        get => raw;
        set
        {
            if (raw == value) return;
            RememberScroll(); raw = value; Changed(); PublishFilm(); RestoreScroll();
        }
    }
    public bool CanLoadMore => canLoadMore;
    public bool HasMore => hasMore;
    public string MetadataStatus => metadataStatus;
    public string Status => status;
    public Func<FilmCardItem, CancellationToken, Task>? NavigateToPlaybackAsync { get; set; }
    public Func<CancellationToken>? NavigationToken { get; set; }
    public Func<NovelBook, CancellationToken, Task>? NavigateToNovelAsync { get; set; }
    public Func<CancellationToken>? NovelNavigationToken { get; set; }
    internal NovelCapability? Novel => novel;
    public event PropertyChangedEventHandler? PropertyChanged;

    public async Task ActivateAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ObjectDisposedException.ThrowIf(disposed, this);
        RetireNovel();
        active = true;
        SubscribeDomains();
        long operation = ++submission;
        if (tab is not ("film" or "novel") && musicLocation is not null)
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
        UnsubscribeDomains();
        submission++;
        view.ReleaseMusic();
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
        long operation = ++submission;
        query = query.Trim();
        ArgumentException.ThrowIfNullOrEmpty(query);
        if (target is not ("music" or "film" or "novel")) throw new ArgumentException("Unknown search target.", nameof(target));
        RetireNovel();
        RememberScroll();
        if (this.query != query)
        {
            this.query = query;
            aggregateScroll = rawScroll = novelScroll = 0;
            musicLocation = null;
            film.Search.InvalidateQuery(query);
            session = null;
            if (target != "film") PublishFilm();
            Changed(nameof(Query));
        }
        error = ""; Changed(nameof(Error));
        tab = target is "film" or "novel" ? target : "overview";
        RefreshTabs();
        if (target == "film") { session = film.Search.Start(query, token); PublishFilm(); }
        else
        {
            await film.Search.StopAsync();
            if (!IsCurrent(operation, token)) return;
            if (target == "novel") await PresentNovelAsync(operation, query, BeginNovel(token));
            else await PresentMusicAsync(operation, query, "overview", submit: true, token);
        }
        if (IsCurrent(operation, token)) { view.Present(); RestoreScroll(); }
    }
    public async Task OpenTabAsync(string next)
    {
        if (!active || next == tab || !Tabs.Any(item => item.Id == next) || query.Length == 0) return;
        long operation = ++submission;
        string word = query;
        var token = next == "novel" ? NovelNavigationToken?.Invoke() ?? default : NavigationToken?.Invoke() ?? default;
        RememberScroll();
        bool leavingFilm = tab == "film" && next != "film";
        RetireNovel();
        tab = next;
        RefreshTabs();
        error = ""; Changed(nameof(Error));
        if (leavingFilm) await film.Search.StopAsync();
        if (!IsCurrent(operation, token)) return;
        try
        {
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
        novelPresentation = CancellationTokenSource.CreateLinkedTokenSource(token);
        return novelPresentation.Token;
    }
    private void RetireNovel()
    {
        var previous = novelPresentation; novelPresentation = null;
        previous?.Cancel(); previous?.Dispose();
        // Retire admission and in-flight pages, not the retained results or cursors.
        novel?.Search.Cancel();
    }
    private bool IsCurrentNovel(long operation, string word, CancellationToken token) =>
        IsCurrent(operation, token) && tab == "novel" && query == word;
    private async Task PresentNovelAsync(long operation, string word, CancellationToken token)
    {
        if (novel is null) throw new InvalidOperationException("Novel search is not composed.");
        await novel.Sources.EnsureReadyAsync(token);
        if (!IsCurrentNovel(operation, word, token)) return;
        StartNovel(operation, word, token);
    }
    private void StartNovel(long operation, string word, CancellationToken token)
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
        long operation = submission; string word = query; var token = novelPresentation.Token;
        try { await novel.Search.LoadMoreAsync(token); }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            DebugLog.Warn(DebugCategories.Search, "search.results", "novel.loadMore.failed",
                new { query = word }, error: ex);
            if (IsCurrentNovel(operation, word, token)) { error = "小说搜索失败"; Changed(nameof(Error)); }
        }
    }
    public async Task OpenNovelAsync(NovelBook book)
    {
        if (!active || tab != "novel" || novel is null || !novel.Search.Books.Contains(book) || NavigateToNovelAsync is null) return;
        long operation = submission; string word = query;
        using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(NovelNavigationToken?.Invoke() ?? default,
            novelPresentation?.Token ?? default);
        try { await NavigateToNovelAsync(book, lifetime.Token); }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            DebugLog.Warn(DebugCategories.Search, "search.results", "novel.open.failed",
                new { query = word, name = book.Name }, error: ex);
            if (IsCurrentNovel(operation, word, lifetime.Token)) { error = "无法打开书籍"; Changed(nameof(Error)); }
        }
    }
    private bool IsCurrent(long operation, CancellationToken token) =>
        !disposed && active && operation == submission && !token.IsCancellationRequested;
    private async Task PresentMusicAsync(long operation, string word, string next, bool submit, CancellationToken token)
    {
        await musicGate.WaitAsync(token);
        try
        {
            if (!IsCurrent(operation, token)) return;
            changingMusic = true;
            if (submit || musicLocation is null) await Music.SearchOnlineAsync(word, token);
            else await Music.RestoreNavigationAsync(musicLocation, token);
            if (!IsCurrent(operation, token)) return;
            await Music.Search.OpenSearchTabAsync(next);
            if (IsCurrent(operation, token)) musicLocation = Music.CaptureNavigationLocation();
        }
        finally
        {
            changingMusic = false;
            try { musicGate.Release(); }
            catch (ObjectDisposedException) when (disposed) { }
        }
    }
    public Task LoadMoreAsync() => film.Search.LoadMoreAsync();
    public Task OpenCardAsync(FilmSearchCardItem item) =>
        Cards.Contains(item) ? OpenCardAsync(item.ToCard()) : Task.CompletedTask;
    public async Task OpenCardAsync(FilmCardItem item)
    {
        if (!active || tab != "film" || item.SearchContext is null ||
            !Cards.Any(card => ReferenceEquals(card.SearchContext, item.SearchContext)) || NavigateToPlaybackAsync is null) return;
        long operation = submission;
        var token = NavigationToken?.Invoke() ?? default;
        try { await NavigateToPlaybackAsync(item, token); }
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
            FilmSearchChannelState.Error => "TMDB 请求失败",
            FilmSearchChannelState.Loading => "TMDB 加载中…",
            _ => ""
        };
        if (metadataStatus != nextMetadataStatus) { metadataStatus = nextMetadataStatus; Changed(nameof(MetadataStatus)); }
        string nextStatus = session is null ? "" : session.Loading ? "搜索中…" :
            session.SitesState == FilmSearchChannelState.Cancelled ? "已取消" : Cards.Count > 0 ? "" :
            session.SitesState == FilmSearchChannelState.NoSources ? "无可用搜索来源" :
            session.SitesState == FilmSearchChannelState.Error ? "搜索不可用" : "无搜索结果";
        if (status != nextStatus) { status = nextStatus; Changed(nameof(Status)); }
    }
    private void RefreshTabs()
    {
        foreach (var item in Tabs) item.Select(item.Id == tab);
        Changed(nameof(SelectedTab)); Changed(nameof(SelectedTarget));
    }
    private void RememberScroll()
    {
        if (tab == "novel") { novelScroll = view.NovelScroll.VerticalOffset; return; }
        if (tab != "film") return;
        if (raw) rawScroll = view.FilmScroll?.VerticalOffset ?? 0; else aggregateScroll = view.FilmScroll?.VerticalOffset ?? 0;
    }
    private void RestoreScroll()
    {
        if (!active || tab is not ("film" or "novel")) return;
        if (tab == "film") view.RestoreFilmScroll(raw ? rawScroll : aggregateScroll);
        else if (Math.Abs(view.NovelScroll.VerticalOffset - novelScroll) >= .5)
        {
            view.NovelScroll.UpdateLayout();
            view.NovelScroll.ChangeView(null, novelScroll, null, true);
        }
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
