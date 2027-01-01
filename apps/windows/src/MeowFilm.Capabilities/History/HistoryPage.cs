using System.ComponentModel;
using System.Runtime.CompilerServices;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;

namespace MeowFilm.Capabilities;

public sealed class HistoryPage : IDesktopPage, IDesktopHeaderSource, IDebugModuleAdapterSource, INotifyPropertyChanged, IDisposable
{
    public const string PageId = "history";
    private const string HistoryOutlinePath = "M12,4 A8,8 0 1 1 4,12 M4,8 L4,12 L8,12 M12,8 L12,12 L15,14";

    private readonly FilmCapability film;
    private readonly NovelCapability novel;
    private readonly HistoryPageView view;
    private readonly HistoryDebugAdapter debugAdapter;
    private volatile string selectedTab = "film";
    private volatile bool active;
    private bool subscribed;
    private volatile bool disposed;
    private bool filmLoaded;
    private volatile bool filmDirty;
    private bool novelLoaded;
    private volatile bool novelDirty;

    public HistoryPage(FilmCapability film, NovelCapability novel)
    {
        this.film = film ?? throw new ArgumentNullException(nameof(film));
        this.novel = novel ?? throw new ArgumentNullException(nameof(novel));
        Tabs = Array.AsReadOnly(new[]
        {
            new HistoryTab("film", "影视", selected: true),
            new HistoryTab("novel", "小说", selected: false)
        });
        FilmController = new FilmHistoryProvider(
            film,
            novel,
            OpenFilmCardAsync,
            OpenNovelEntryAsync,
            ReportError,
            () => HeaderChanged?.Invoke(this, EventArgs.Empty),
            () => visibilityCts?.Token ?? lifetime.Token);
        NovelController = new NovelHistoryProvider(
            film,
            novel,
            OpenFilmCardAsync,
            OpenNovelEntryAsync,
            ReportError,
            () => HeaderChanged?.Invoke(this, EventArgs.Empty),
            () => visibilityCts?.Token ?? lifetime.Token);
        view = new HistoryPageView(this);
        debugAdapter = new HistoryDebugAdapter(this);
    }

    public string Id => PageId;
    public string Title => "历史";
    public string Glyph => "\uE81C";
    public string? IconData => HistoryOutlinePath;
    public bool ShowInSidebar => true;
    public FrameworkElement View => view;
    internal FrameworkElement DialogOwner => view;
    public IDebugModuleAdapter DebugAdapter => debugAdapter;

    public IReadOnlyList<HistoryTab> Tabs { get; }
    public string SelectedTab => selectedTab;
    public bool IsFilmSelected => selectedTab == "film";
    public bool IsNovelSelected => selectedTab == "novel";

    internal FilmHistoryProvider FilmController { get; }
    internal NovelHistoryProvider NovelController { get; }
    internal IHistoryDomainProvider ActiveController => selectedTab == "novel" ? NovelController : FilmController;

    public Func<FilmCardItem, CancellationToken, Task>? NavigateToPlaybackAsync { get; set; }
    public Func<CancellationToken>? FilmNavigationToken { get; set; }
    public Func<NovelEntry, CancellationToken, Task>? NavigateToNovelAsync { get; set; }
    public Func<CancellationToken>? NovelNavigationToken { get; set; }

    public DesktopHeaderContribution Header => new(
        ActiveController.IsData ? ActiveController.ActiveData.Title : "历史",
        SearchVisible: true,
        SearchEnabled: true)
    {
        SearchTargetId = selectedTab,
        SearchContextId = selectedTab
    };

    public event EventHandler? HeaderChanged;
    public event PropertyChangedEventHandler? PropertyChanged;

    private readonly CancellationTokenSource lifetime = new();
    private CancellationTokenSource? visibilityCts;

    public async Task ActivateAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ObjectDisposedException.ThrowIf(disposed, this);
        active = true;
        visibilityCts?.Cancel(); visibilityCts?.Dispose(); visibilityCts = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token, cancellationToken);
        Subscribe();
        await EnsureActiveTabLoadedAsync(visibilityCts!.Token);
    }

    public Task<bool> TryGoBackAsync(CancellationToken cancellationToken = default) =>
        Task.FromResult(ActiveController.TryExitData());

    public void Deactivate()
    {
        active = false;
        visibilityCts?.Cancel();
    }

    public async Task SelectTabAsync(string tabId, CancellationToken cancellationToken = default)
    {
        if (disposed || tabId is not ("film" or "novel")) return;
        if (selectedTab == tabId)
        {
            ActiveController.TryExitData();
            return;
        }
        visibilityCts?.Cancel(); visibilityCts?.Dispose();
        visibilityCts = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token, cancellationToken);
        selectedTab = tabId;
        foreach (var tab in Tabs) tab.Select(tab.Id == tabId);
        Changed(nameof(SelectedTab));
        Changed(nameof(IsFilmSelected));
        Changed(nameof(IsNovelSelected));
        HeaderChanged?.Invoke(this, EventArgs.Empty);
        if (active) await EnsureActiveTabLoadedAsync(visibilityCts!.Token);
    }

    private async Task EnsureActiveTabLoadedAsync(CancellationToken token)
    {
        if (IsNovelSelected)
        {
            if (novelLoaded && !novelDirty) return;
            novelDirty = false;
            await NovelController.ReloadAsync(token);
            if (token.IsCancellationRequested) novelDirty = true;
            else novelLoaded = true;
        }
        else
        {
            if (filmLoaded && !filmDirty) return;
            filmDirty = false;
            await FilmController.ReloadAsync(token);
            if (token.IsCancellationRequested) filmDirty = true;
            else filmLoaded = true;
        }
    }

    private async Task OpenFilmCardAsync(FilmCardItem card)
    {
        if (!active || NavigateToPlaybackAsync is null) return;
        try
        {
            var token = FilmNavigationToken?.Invoke() ?? default;
            await NavigateToPlaybackAsync(card, token);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            DebugLog.Warn(DebugCategories.FilmPlayback, "history.open", "film.open.failed",
                new { title = card.Title }, error: ex);
            if (active) ReportError("无法打开影片");
        }
    }

    private async Task OpenNovelEntryAsync(NovelEntry entry)
    {
        if (!active || NavigateToNovelAsync is null) return;
        try
        {
            var token = NovelNavigationToken?.Invoke() ?? default;
            await NavigateToNovelAsync(entry, token);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            DebugLog.Warn(DebugCategories.Novel, "history.open", "novel.open.failed",
                new { bookId = entry.BookId, name = entry.Book.Name }, error: ex);
            if (active) ReportError("无法打开书籍");
        }
    }

    private void Subscribe()
    {
        if (subscribed) return;
        film.Library.Changed += OnFilmFavoritesChanged;
        film.Library.HistoryInvalidated += OnFilmHistoryInvalidated;
        novel.Library.Changed += OnNovelChanged;
        novel.Sources.Changed += OnNovelChanged;
        subscribed = true;
    }

    private void Unsubscribe()
    {
        if (!subscribed) return;
        film.Library.Changed -= OnFilmFavoritesChanged;
        film.Library.HistoryInvalidated -= OnFilmHistoryInvalidated;
        novel.Library.Changed -= OnNovelChanged;
        novel.Sources.Changed -= OnNovelChanged;
        subscribed = false;
    }

    private void OnFilmFavoritesChanged(object? sender, EventArgs e)
    {
        if (disposed) return;
        if (!active || !IsFilmSelected)
        {
            filmDirty = true;
            return;
        }
        _ = view.DispatcherQueue.TryEnqueue(async () =>
        {
            if (disposed) return;
            if (!active || !IsFilmSelected)
            {
                filmDirty = true;
                return;
            }
            var token = visibilityCts?.Token ?? lifetime.Token;
            try { await FilmController.RefreshFavoritesOnlyAsync(token); }
            catch (OperationCanceledException) when (lifetime.IsCancellationRequested || !active || token.IsCancellationRequested)
            {
                filmDirty = true;
            }
            catch (Exception error)
            {
                filmDirty = true;
                DebugLog.Warn(DebugCategories.Storage, "history", "refresh.failed", error: error);
                if (active && !disposed) ReportError("历史加载失败");
            }
        });
    }

    private void OnFilmHistoryInvalidated(object? sender, EventArgs e)
    {
        if (disposed) return;
        if (!active || !IsFilmSelected)
        {
            filmDirty = true;
            return;
        }
        _ = view.DispatcherQueue.TryEnqueue(async () =>
        {
            if (disposed) return;
            if (!active || !IsFilmSelected)
            {
                filmDirty = true;
                return;
            }
            var token = visibilityCts?.Token ?? lifetime.Token;
            try { await FilmController.RefreshHistoryOnlyAsync(token); }
            catch (OperationCanceledException) when (lifetime.IsCancellationRequested || !active || token.IsCancellationRequested)
            {
                filmDirty = true;
            }
            catch (Exception error)
            {
                filmDirty = true;
                DebugLog.Warn(DebugCategories.Storage, "history", "refresh.failed", error: error);
                if (active && !disposed) ReportError(FilmPlaybackError.Code(error) == "CORRUPT_STORAGE" ? "历史记录损坏" : "历史加载失败");
            }
        });
    }

    private void OnNovelChanged(object? sender, EventArgs e)
    {
        if (e is PropertyChangedEventArgs changed && changed.PropertyName is not (null or "Entries")) return;
        if (e is NovelLibraryChangeEventArgs { Entries: false }) return;
        if (disposed) return;
        if (!active || !IsNovelSelected)
        {
            novelDirty = true;
            return;
        }
        _ = view.DispatcherQueue.TryEnqueue(async () =>
        {
            if (disposed) return;
            if (!active || !IsNovelSelected)
            {
                novelDirty = true;
                return;
            }
            var token = visibilityCts?.Token ?? lifetime.Token;
            novelDirty = false;
            try
            {
                await NovelController.ReloadAsync(token);
                if (token.IsCancellationRequested) novelDirty = true;
                else novelLoaded = true;
            }
            catch (OperationCanceledException) when (lifetime.IsCancellationRequested || !active || token.IsCancellationRequested)
            {
                novelDirty = true;
            }
            catch (Exception error)
            {
                novelDirty = true;
                DebugLog.Warn(DebugCategories.Storage, "history", "refresh.failed", error: error);
                if (active && !disposed) ReportError("历史加载失败");
            }
        });
    }

    private void ReportError(string message) => view.PostNotice(message);

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        Deactivate();
        Unsubscribe();
        lifetime.Cancel();
        visibilityCts?.Cancel(); visibilityCts?.Dispose();
        lifetime.Dispose();
        NavigateToPlaybackAsync = null;
        FilmNavigationToken = null;
        NavigateToNovelAsync = null;
        NovelNavigationToken = null;
    }

    private void Changed([CallerMemberName] string? property = null) =>
        PropertyChanged?.Invoke(this, new(property));
}
