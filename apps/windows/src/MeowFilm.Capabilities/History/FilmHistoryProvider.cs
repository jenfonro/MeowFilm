using System.Collections;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Text.Json;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;

namespace MeowFilm.Capabilities;

// Film and novel history providers share the catalog contract while keeping domain ownership explicit.

internal abstract class HistoryProviderBase : IHistoryDomainProvider
{
    internal const string FavoritesKey = "favorites";
    internal const string HistoryKey = "history";
    private const int FilmHistoryPageSize = 100;

    private readonly string domain;
    private readonly FilmCapability film;
    private readonly NovelCapability novel;
    private readonly Func<FilmCardItem, Task> openFilmAsync;
    private readonly Func<NovelEntry, Task> openNovelAsync;
    private readonly Action<string> reportError;
    private readonly Action onModeChanged;
    private readonly Func<CancellationToken> getVisibilityToken;
    private JsonElement? filmHistoryCursor;
    private bool isData;
    private bool loading;

    protected HistoryProviderBase(
        string domain,
        FilmCapability film,
        NovelCapability novel,
        Func<FilmCardItem, Task> openFilmAsync,
        Func<NovelEntry, Task> openNovelAsync,
        Action<string> reportError,
        Action onModeChanged,
        Func<CancellationToken> getVisibilityToken)
    {
        this.domain = domain;
        this.film = film;
        this.novel = novel;
        this.openFilmAsync = openFilmAsync;
        this.openNovelAsync = openNovelAsync;
        this.reportError = reportError;
        this.onModeChanged = onModeChanged;
        this.getVisibilityToken = getVisibilityToken;

        bool isFilm = domain == "film";
        string favEmpty = isFilm ? "暂无收藏" : "暂无收藏";
        string histEmpty = isFilm ? "暂无历史记录" : "暂无历史记录";

        FavoritesSection = new HistoryHomeSection(FavoritesKey, "我的收藏", favEmpty);
        HistorySection = new HistoryHomeSection(HistoryKey, "历史记录", histEmpty, actionText: "清空历史");
        Sections = [HistorySection];
        FavoritesSection.PropertyChanged += (_, args) =>
        {
            if (args.PropertyName == nameof(FavoritesSection.HasItems) && FavoritesSection.HasItems != (Sections.Count == 2))
            {
                Sections = FavoritesSection.HasItems ? [FavoritesSection, HistorySection] : [HistorySection];
                Changed(nameof(Sections));
                Changed(nameof(BrowseSections));
            }
        };

        FavoritesDataSection = new HistoryDataSection(FavoritesKey, "我的收藏", favEmpty);
        HistoryDataSection = new HistoryDataSection(HistoryKey, "历史记录", histEmpty, actionText: "清空历史");
        DataSections = [FavoritesDataSection, HistoryDataSection];
        ActiveData = FavoritesDataSection;
    }

    public string Domain => domain;
    public IReadOnlyList<HistoryHomeSection> Sections { get; private set; }
    internal IReadOnlyList<HistoryDataSection> DataSections { get; }
    internal HistoryHomeSection FavoritesSection { get; }
    public HistoryHomeSection HistorySection { get; }
    internal HistoryDataSection FavoritesDataSection { get; }
    internal HistoryDataSection HistoryDataSection { get; }
    public HistoryDataSection ActiveData { get; private set; }
    public bool IsLoading => loading;

    public bool IsHome => !isData;
    public bool IsData => isData;
    public IEnumerable BrowseSections => Sections;
    public bool HasSections => true;
    public bool ShowHomeLoading => false;
    public bool ShowHomeStatus => false;
    public string HomeStatusText => "";
    public bool CanRetryHome => false;

    public CatalogDataSection BrowseActiveData => ActiveData;
    public CatalogCardMetrics CardMetrics => domain == "film" ? CatalogCardMetrics.Portrait : CatalogCardMetrics.Default;
    public string DataRefreshAutomationName => "刷新";
    public string DataActionAutomationName => ActiveData.ActionText;
    public string DataListAutomationName => ActiveData.Title;
    public string DataRetryAutomationName => "重试";
    public string DataMoreAutomationName => "加载更多";

    public event PropertyChangedEventHandler? PropertyChanged;

    public bool TryExitData()
    {
        if (!isData) return false;
        isData = false;
        Changed(nameof(IsHome));
        Changed(nameof(IsData));
        onModeChanged();
        return true;
    }

    public void OpenDataSection(string key)
    {
        var target = DataSections.FirstOrDefault(s => string.Equals(s.Key, key, StringComparison.OrdinalIgnoreCase) ||
            string.Equals(s.Title, key, StringComparison.OrdinalIgnoreCase)) ?? FavoritesDataSection;
        bool changedData = !ReferenceEquals(ActiveData, target);
        ActiveData = target;
        if (changedData) Changed(nameof(BrowseActiveData));
        if (!isData)
        {
            isData = true;
            Changed(nameof(IsHome));
            Changed(nameof(IsData));
            onModeChanged();
        }
        Changed(nameof(DataActionAutomationName));
        Changed(nameof(DataListAutomationName));
    }

    public async Task ReloadAsync(CancellationToken cancellationToken)
    {
        loading = true;
        try
        {
            if (domain == "film")
                await ReloadFilmAsync(cancellationToken);
            else
                await ReloadNovelAsync(cancellationToken);
        }
        finally
        {
            loading = false;
        }
    }

    public async Task RefreshFavoritesOnlyAsync(CancellationToken cancellationToken)
    {
        if (domain != "film")
        {
            await ReloadNovelAsync(cancellationToken);
            return;
        }
        var favorites = await film.Library.ReadAsync(CancellationToken.None);
        cancellationToken.ThrowIfCancellationRequested();
        FavoritesSection.PresentItems(favorites);
        FavoritesDataSection.PresentItems(favorites, more: false);
    }

    public async Task RefreshHistoryOnlyAsync(CancellationToken cancellationToken)
    {
        if (domain != "film")
        {
            await ReloadNovelAsync(cancellationToken);
            return;
        }
        var (historyItems, nextCursor) = await film.Library.ReadHistoryCardsAsync(FilmHistoryPageSize, null, CancellationToken.None);
        cancellationToken.ThrowIfCancellationRequested();
        filmHistoryCursor = nextCursor;
        HistorySection.PresentItems(historyItems);
        HistoryDataSection.PresentItems(historyItems, more: nextCursor is not null);
    }

    private async Task ReloadFilmAsync(CancellationToken cancellationToken)
    {
        FavoritesDataSection.Begin();
        FavoritesSection.Begin();
        HistorySection.Begin();
        HistoryDataSection.Begin();
        var favoritesTask = film.Library.ReadAsync(CancellationToken.None);
        var historyTask = film.Library.ReadHistoryCardsAsync(FilmHistoryPageSize, null, CancellationToken.None);

        try
        {
            var favorites = await favoritesTask;
            cancellationToken.ThrowIfCancellationRequested();
            FavoritesSection.PresentItems(favorites);
            FavoritesDataSection.PresentItems(favorites, more: false);
        }
        catch (OperationCanceledException)
        {
            FavoritesSection.Cancel();
            FavoritesDataSection.Cancel();
        }
        catch (Exception ex)
        {
            DebugLog.Warn(DebugCategories.FilmCatalog, "history.favorites", "load.failed", error: ex);
            FavoritesSection.Fail("收藏读取失败");
            FavoritesDataSection.Fail("收藏读取失败");
        }

        try
        {
            var (historyItems, nextCursor) = await historyTask;
            cancellationToken.ThrowIfCancellationRequested();
            filmHistoryCursor = nextCursor;
            HistorySection.PresentItems(historyItems);
            HistoryDataSection.PresentItems(historyItems, more: nextCursor is not null);
        }
        catch (OperationCanceledException)
        {
            HistorySection.Cancel();
            HistoryDataSection.Cancel();
        }
        catch (Exception ex)
        {
            DebugLog.Warn(DebugCategories.FilmPlayback, "history.list", "load.failed", error: ex);
            string message = FilmPlaybackError.Code(ex) == "CORRUPT_STORAGE" ? "历史记录损坏" : "历史记录读取失败";
            HistorySection.Fail(message);
            HistoryDataSection.Fail(message);
            reportError(message);
        }
    }

    private async Task ReloadNovelAsync(CancellationToken cancellationToken)
    {
        FavoritesSection.Begin(); FavoritesDataSection.Begin();
        HistorySection.Begin(); HistoryDataSection.Begin();
        try
        {
        await novel.Library.InitializeAsync(CancellationToken.None);
        cancellationToken.ThrowIfCancellationRequested();

        var sourceById = novel.Sources.Sources.ToDictionary(source => source.InstallationId, StringComparer.Ordinal);
        ICatalogCardDisplay Card(NovelEntry entry, string badge)
        {
            var source = sourceById.GetValueOrDefault(entry.Book.InstallationId);
            string subtitle = source?.Name is { Length: > 0 } name ? name : entry.Book.Author;
            return new HistoryNovelCardItem(entry, source?.Revision ?? entry.Book.Revision, badge, subtitle);
        }

        var shelfCards = novel.Library.OrderedShelfEntries()
            .Select(entry => Card(entry, entry.PinnedAt is not null ? "置顶" : entry.Anchor?.ChapterTitle ?? ""))
            .ToArray();
        var historyCards = novel.Library.OrderedHistoryEntries()
            .Select(entry => Card(entry, entry.Anchor?.ChapterTitle ?? ""))
            .ToArray();

        FavoritesSection.PresentItems(shelfCards);
        FavoritesDataSection.PresentItems(shelfCards, more: false);
        HistorySection.PresentItems(historyCards);
        HistoryDataSection.PresentItems(historyCards, more: false);
        }
        catch (OperationCanceledException)
        {
            FavoritesSection.Cancel(); FavoritesDataSection.Cancel();
            HistorySection.Cancel(); HistoryDataSection.Cancel();
        }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.Novel, "history.reload", "load.failed", error: error);
            FavoritesSection.Fail("收藏读取失败"); FavoritesDataSection.Fail("收藏读取失败");
            HistorySection.Fail("历史记录读取失败"); HistoryDataSection.Fail("历史记录读取失败");
        }
    }

    public Task OpenSectionAsync(CatalogHomeSection section)
    {
        OpenDataSection(section.Key);
        return Task.CompletedTask;
    }

    public Task RefreshSectionAsync(CatalogHomeSection section) => ReloadAsync(getVisibilityToken());

    public async Task InvokeSectionActionAsync(CatalogHomeSection section, FrameworkElement owner)
    {
        if (section.Key == HistoryKey)
            await ConfirmAndClearHistoryAsync(owner);
    }

    public Task RetrySectionAsync(CatalogHomeSection section) => ReloadAsync(getVisibilityToken());
    public Task RetryHomeAsync() => ReloadAsync(getVisibilityToken());


    public Task ActivateCardAsync(ICatalogCardDisplay card) => card switch
    {
        IFilmCardDisplay filmCard => openFilmAsync(filmCard.ToCard()),
        HistoryNovelCardItem novelCard => openNovelAsync(novelCard.Entry),
        _ => Task.CompletedTask
    };

    public Task RefreshDataAsync() => ReloadAsync(getVisibilityToken());

    public async Task InvokeDataActionAsync(FrameworkElement owner)
    {
        if (ActiveData.Key == HistoryKey)
            await ConfirmAndClearHistoryAsync(owner);
    }

    public Task RetryDataAsync() => ReloadAsync(getVisibilityToken());

    public async Task LoadMoreDataAsync()
    {
        if (domain != "film" || !ReferenceEquals(ActiveData, HistoryDataSection) || filmHistoryCursor is not { } cursor)
            return;
        HistoryDataSection.Begin(replace: false);
        try
        {
            var (items, nextCursor) = await film.Library.ReadHistoryCardsAsync(FilmHistoryPageSize, cursor, CancellationToken.None);
            filmHistoryCursor = nextCursor;
            HistoryDataSection.AppendPageItems(items, more: nextCursor is not null);
        }
        catch (OperationCanceledException)
        {
            HistoryDataSection.Cancel();
        }
        catch (Exception ex)
        {
            DebugLog.Warn(DebugCategories.FilmPlayback, "history.more", "load.failed", error: ex);
            string message = FilmPlaybackError.Code(ex) == "CORRUPT_STORAGE" ? "历史记录损坏" : "历史记录加载失败";
            HistoryDataSection.Fail(message);
            reportError(message);
        }
    }

    public Task SelectDataFilterAsync(CatalogFilterOption option) => Task.CompletedTask;

    public string OperationErrorText(Exception error) =>
        domain == "film" ? "无法执行影视记录操作" : "无法执行小说记录操作";

    public void ReportBrowseError(string message) => reportError(message);

    public async Task ClearHistoryDirectAsync(CancellationToken cancellationToken)
    {
        if (domain == "film")
        {
            await film.Library.ClearHistoryAsync(cancellationToken);
            filmHistoryCursor = null;
            HistorySection.PresentItems([]);
            HistoryDataSection.PresentItems([], more: false);
        }
        else
        {
            await novel.Library.ClearHistoryAsync(cancellationToken);
            await ReloadNovelAsync(cancellationToken);
        }
    }

    private async Task ConfirmAndClearHistoryAsync(FrameworkElement owner)
    {
        if (!HistorySection.HasItems && !HistoryDataSection.HasItems) return;
        var request = new DesktopDialogRequest
        {
            Title = "清空历史记录",
            Message = domain == "film" ? "确认清空全部影视观看历史记录？" : "确认清空全部小说阅读历史记录？",
            PrimaryButtonText = "清空",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Close
        };
        var token = getVisibilityToken();
        if (await DesktopModalHost.ShowDialogAsync(owner, request, token) == DesktopDialogResult.Primary)
            await ClearHistoryDirectAsync(token);
    }

    private void Changed([CallerMemberName] string? property = null) =>
        PropertyChanged?.Invoke(this, new(property));
}
internal sealed class FilmHistoryProvider : HistoryProviderBase
{
    internal FilmHistoryProvider(
        FilmCapability film,
        NovelCapability novel,
        Func<FilmCardItem, Task> openFilmAsync,
        Func<NovelEntry, Task> openNovelAsync,
        Action<string> reportError,
        Action onModeChanged,
        Func<CancellationToken> getVisibilityToken)
        : base("film", film, novel, openFilmAsync, openNovelAsync, reportError, onModeChanged, getVisibilityToken) { }
}
