using System.Collections;
using System.ComponentModel;
using System.Text.Json;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Capabilities;

internal sealed class FilmHomeException(string code) : Exception(code)
{
    internal string Code { get; } = code;
}

internal sealed class FilmHomePage(IReadOnlyList<FilmCardItem> items, FilmMetadataCache? cache) : IReadOnlyList<FilmCardItem>
{
    internal FilmMetadataCache? Cache { get; } = cache;
    public int Count => items.Count;
    public FilmCardItem this[int index] => items[index];
    public IEnumerator<FilmCardItem> GetEnumerator() => items.GetEnumerator();
    IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
}

public sealed class FilmCatalogController : ICatalogBrowseController
{
    private const int DataPageSize = 24;
    private readonly FilmPlaybackSession.Transport client;
    private readonly Func<FilmCardItem, Task> openPlayback;
    private readonly Func<Task> openData;
    private readonly Dictionary<FilmHomeSection, TaskCompletionSource> requests = [];
    private readonly HashSet<Task> operations = [];
    private TaskCompletionSource? dataRequest;
    private FilmDataSection? dataRequestSection;
    private FilmSectionDefinition? dataRequestDefinition;
    private bool stopping;
    private bool disposed;
    public IReadOnlyList<FilmHomeSection> Sections { get; } = FilmSectionDefinition.Home.Select(d => new FilmHomeSection(d)).ToArray();
    public IReadOnlyList<FilmDataSection> DataSections { get; } = FilmSectionDefinition.Home.Select(d => new FilmDataSection(d)).ToArray();
    public FilmDataSection ActiveData { get; private set; }
    public bool IsHome { get; private set; } = true;
    public bool IsData { get; private set; }
    public CatalogCardMetrics CardMetrics => CatalogCardMetrics.Film;
    public event PropertyChangedEventHandler? PropertyChanged;
    internal event EventHandler<string>? OperationFailed;
    internal FilmCatalogController(IRuntimeClient runtime, Func<FilmCardItem, Task> openPlayback, Func<Task> openData)
    {
        client = new(runtime); this.openPlayback = openPlayback; this.openData = openData;
        ActiveData = DataSections[0];
    }
    public string OperationErrorText(Exception error) => error is ArgumentException ? "无法打开影片页面" : "影片内容加载失败";
    private void Changed(string name) => PropertyChanged?.Invoke(this, new(name));
    internal void SelectData(FilmDataSection selected)
    {
        if (ReferenceEquals(ActiveData, selected)) return;
        RetireDataRequest(); ActiveData = selected;
        Changed(nameof(ActiveData)); Changed(nameof(BrowseActiveData));
    }
    internal Task NavigateAsync(bool home)
    {
        IsHome = home; IsData = !home;
        Changed(nameof(IsHome)); Changed(nameof(IsData));
        if (home)
        {
            foreach (var section in Sections.Where(s => s.State != CatalogSectionState.Ready && !requests.ContainsKey(s)))
                _ = StartSectionLoad(section);
        }
        else
        {
            if (ActiveData.CanSeedFromHome) ActiveData.Seed(Sections.Single(s => s.Key == ActiveData.Key).Items);
            if (dataRequest is null && ActiveData.State != CatalogSectionState.Ready)
                _ = StartDataLoad(ActiveData, DataPageSize, replace: true);
        }
        return Task.CompletedTask;
    }
    internal Task OpenDataAsync(FilmHomeSection? section = null)
    {
        section ??= Sections[0];
        SelectData(DataSections.Single(data => data.Key == section.Key));
        return openData();
    }
    internal void Suspend() { IsHome = IsData = false; RetireRequests(); }
    internal async Task DrainAsync()
    {
        stopping = true; Suspend();
        while (operations.Count > 0) await Task.WhenAll(operations.ToArray());
        disposed = true;
    }
    System.Collections.IEnumerable ICatalogBrowseController.BrowseSections => Sections;
    bool ICatalogBrowseController.HasSections => true;
    bool ICatalogBrowseController.ShowHomeLoading => false;
    bool ICatalogBrowseController.ShowHomeStatus => false;
    string ICatalogBrowseController.HomeStatusText => "";
    bool ICatalogBrowseController.CanRetryHome => false;
    bool ICatalogBrowseController.CanImportHome => false;
    public CatalogDataSection BrowseActiveData => ActiveData;
    string ICatalogBrowseController.DataRefreshAutomationName => "刷新影片数据";
    string ICatalogBrowseController.DataListAutomationName => "影片列表";
    string ICatalogBrowseController.DataRetryAutomationName => "重试加载影片数据";
    string ICatalogBrowseController.DataMoreAutomationName => "加载更多影片";
    internal async Task RetrySectionAsync(FilmHomeSection section)
    {
        ArgumentNullException.ThrowIfNull(section);
        if (stopping || disposed || !IsHome || !Sections.Contains(section) ||
            requests.ContainsKey(section) || !section.CanRetry)
            return;
        await StartSectionLoad(section, refresh: true);
    }

    internal Task RefreshSectionAsync(FilmHomeSection section) =>
        !stopping && !disposed && IsHome && Sections.Contains(section) && !requests.ContainsKey(section)
            ? StartSectionLoad(section, refresh: true)
            : Task.CompletedTask;

    internal Task RefreshDataAsync() =>
        !stopping && !disposed && IsData && dataRequest is null
            ? StartDataLoad(ActiveData, DataPageSize, replace: true, refresh: true)
            : Task.CompletedTask;

    internal async Task RetryDataAsync()
    {
        var section = ActiveData;
        if (stopping || disposed || !IsData || dataRequest is not null || !section.CanRetry)
            return;
        await StartDataLoad(section, NextDataLimit(section),
            replace: section.ReloadPending, refresh: true);
    }

    internal async Task LoadMoreDataAsync()
    {
        var section = ActiveData;
        if (stopping || disposed || !IsData || dataRequest is not null || !section.CanPage)
            return;
        await StartDataLoad(section, NextDataLimit(section),
            replace: section.ReloadPending,
            refresh: section.State is CatalogSectionState.Failed or CatalogSectionState.Cancelled);
    }

    internal async Task SelectDataFilterAsync(CatalogFilterOption option)
    {
        ArgumentNullException.ThrowIfNull(option);
        var section = ActiveData;
        if (stopping || disposed || !IsData) return;
        if (!section.Contains(option))
            throw new ArgumentException("Unknown film filter option.", nameof(option));
        if (option.IsSelected) return;

        RetireDataRequest();
        if (!section.SelectFilter(option)) return;
        await StartDataLoad(section, DataPageSize);
    }

    Task ICatalogBrowseController.OpenSectionAsync(CatalogHomeSection section) => OpenDataAsync(section as FilmHomeSection);
    Task ICatalogBrowseController.RefreshSectionAsync(CatalogHomeSection section) =>
        section is FilmHomeSection s ? RefreshSectionAsync(s) : Task.CompletedTask;
    Task ICatalogBrowseController.RetrySectionAsync(CatalogHomeSection section) =>
        section is FilmHomeSection s ? RetrySectionAsync(s) : Task.CompletedTask;
    Task ICatalogBrowseController.RetryHomeAsync() => Task.CompletedTask;
    Task ICatalogBrowseController.ImportHomeAsync(Microsoft.UI.Xaml.FrameworkElement owner) => Task.CompletedTask;
    Task ICatalogBrowseController.ActivateCardAsync(ICatalogCardDisplay card) =>
        card is IFilmCardDisplay film ? openPlayback(film.ToCard()) : Task.CompletedTask;
    Task ICatalogBrowseController.RefreshDataAsync() => RefreshDataAsync();
    Task ICatalogBrowseController.RetryDataAsync() => RetryDataAsync();
    Task ICatalogBrowseController.LoadMoreDataAsync() => LoadMoreDataAsync();
    Task ICatalogBrowseController.SelectDataFilterAsync(CatalogFilterOption option) => SelectDataFilterAsync(option);
    void ICatalogBrowseController.ReportBrowseError(string message) => OperationFailed?.Invoke(this, message);

    private Task StartSectionLoad(FilmHomeSection section, bool refresh = false)
    {
        var request = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        requests.Add(section, request);
        section.Begin();
        return RunLoadAsync(request,
            () => LoadAsync(section.Definition with { Refresh = refresh }, CancellationToken.None),
            () => requests.TryGetValue(section, out var current) && ReferenceEquals(current, request),
            items => { section.Complete(items); NotifyCacheError(section.Cache); },
            section.Cancel, () => section.Fail(), "栏目加载失败",
            () => { if (requests.TryGetValue(section, out var current) && ReferenceEquals(current, request)) requests.Remove(section); });
    }

    private Task StartDataLoad(FilmDataSection section, int limit, bool replace = false, bool refresh = false)
    {
        int start = replace ? 0 : section.NextStart;
        var definition = section.Definition;
        var request = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        dataRequest = request;
        dataRequestSection = section;
        dataRequestDefinition = definition;
        section.Begin(replace);
        return RunLoadAsync(request,
            () => LoadAsync(definition with { Refresh = refresh }, start, limit, CancellationToken.None),
            () => ReferenceEquals(dataRequest, request) && ReferenceEquals(ActiveData, section) && section.Definition == dataRequestDefinition,
            items =>
            {
                if (replace) section.Replace(items, items.Count, items.Count >= limit, (items as FilmHomePage)?.Cache);
                else section.Complete(items, start, limit);
                NotifyCacheError(section.Cache);
            }, section.Cancel, () => section.Fail(), "影片数据加载失败",
            () => { if (ReferenceEquals(dataRequest, request)) { dataRequest = null; dataRequestSection = null; } });
    }

    private Task RunLoadAsync(TaskCompletionSource request, Func<Task<IReadOnlyList<FilmCardItem>>> load,
        Func<bool> isCurrent, Action<IReadOnlyList<FilmCardItem>> publish, Action cancel, Action fail,
        string failure, Action retire)
    {
        operations.Add(request.Task);
        _ = RunAsync();
        return request.Task;
        async Task RunAsync()
        {
            bool CanPublish() => !stopping && !disposed && isCurrent();
            try
            {
                var items = await load();
                if (CanPublish()) publish(items);
            }
            catch (OperationCanceledException) { if (CanPublish()) cancel(); }
            catch (Exception error)
            {
                if (CanPublish())
                {
                    fail();
                    OperationFailed?.Invoke(this, error is FilmHomeException home ? FilmPlaybackError.Message(home.Code, failure) : failure);
                }
            }
            finally
            {
                retire(); operations.Remove(request.Task); request.TrySetResult();
            }
        }
    }

    private void NotifyCacheError(FilmMetadataCache? cache)
    {
        if (cache?.ErrorCode is { Length: > 0 } code)
            OperationFailed?.Invoke(this, FilmPlaybackError.Message(code, "影片数据刷新失败"));
    }

    private static int NextDataLimit(FilmDataSection section) =>
        section.NextStart < DataPageSize ? DataPageSize - section.NextStart : DataPageSize;

    internal void RetireRequests()
    {
        foreach (var section in requests.Keys) section.Cancel();
        requests.Clear();
        RetireDataRequest();
    }

    private void RetireDataRequest()
    {
        dataRequestSection?.Cancel();
        dataRequest = null;
        dataRequestSection = null;
        dataRequestDefinition = null;
    }
    private Task<IReadOnlyList<FilmCardItem>> LoadAsync(
        FilmSectionDefinition section,
        CancellationToken cancellationToken) =>
        LoadAsync(section, 0, 12, cancellationToken);

    private async Task<IReadOnlyList<FilmCardItem>> LoadAsync(
        FilmSectionDefinition section,
        int start,
        int limit,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(section);
        if (start < 0) throw new ArgumentOutOfRangeException(nameof(start));
        if (limit < 1) throw new ArgumentOutOfRangeException(nameof(limit));
        cancellationToken.ThrowIfCancellationRequested();

        try
        {
            var entry = await client.CallAsync("data.metadata.entry", new
            {
                provider = "douban",
                path = "/rexxar/api/v2/subject/recent_hot/" + section.Kind,
                query = new { start, limit, category = section.Category, type = section.Type },
                refresh = section.Refresh ? true : (bool?)null
            }, CancellationToken.None).ConfigureAwait(false);
            var cache = FilmMetadataCache.Read(FilmJson.Member(entry, "cache"));
            return new FilmHomePage(Parse(FilmJson.Member(entry, "value")), cache);
        }
        catch (FilmPlaybackException error)
        {
            throw new FilmHomeException(error.Code);
        }
        catch (BridgeException error)
        {
            throw new FilmHomeException(error.Code);
        }
    }

    private static IReadOnlyList<FilmCardItem> Parse(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object ||
            !root.TryGetProperty("items", out var items) ||
            items.ValueKind != JsonValueKind.Array)
            throw new FilmHomeException("INVALID_RESPONSE");

        var result = new List<FilmCardItem>();
        foreach (var item in items.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object) continue;
            var cardObj = FilmJson.Member(item, "card");
            if (cardObj.ValueKind != JsonValueKind.Object) continue;
            try
            {
                string id = FilmJson.RequiredText(cardObj, "id");
                var entry = FilmEntry.Read(cardObj);
                result.Add(new(id, entry.Title, entry.Poster, entry.Score)
                {
                    TextBadge = entry.TextBadge,
                    Subtitle = entry.Subtitle,
                    Entry = entry
                });
            }
            catch (FilmPlaybackException error) when (error.Code is "INVALID_RESPONSE" or "INVALID_REQUEST")
            {
                DebugLog.Warn(DebugCategories.FilmCatalog, "douban", "row.skipped", new { code = error.Code }, error: error);
            }
        }
        if (items.GetArrayLength() > 0 && result.Count == 0) throw new FilmHomeException("INVALID_RESPONSE");
        return result;
    }
}
