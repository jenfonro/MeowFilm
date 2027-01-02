using System.Collections;
using System.ComponentModel;
using System.Text.Json;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;
using System.Collections.ObjectModel;
using Microsoft.UI.Dispatching;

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
    private readonly FilmSourceService sources;
    private readonly DispatcherQueue? dispatcher = DispatcherQueue.GetForCurrentThread();
    private readonly CatFilmHomeSource catHome;
    private readonly Func<FilmCardItem, Task> openPlayback;
    private readonly Func<Task> openData;
    private readonly Dictionary<FilmHomeSection, TaskCompletionSource> requests = [];
    private readonly HashSet<Task> operations = [];
    private TaskCompletionSource? dataRequest;
    private TaskCompletionSource? homeRequest;
    private FilmDataSection? dataRequestSection;
    private FilmSectionDefinition? dataRequestDefinition;
    private bool stopping;
    private bool disposed;
    private readonly Dictionary<FilmSourceKey, CatFilmHomeSnapshot> catSnapshots = [];
    private readonly FilmHomeSection[] doubanSections;
    private readonly FilmDataSection[] doubanDataSections;
    private readonly Dictionary<FilmSourceKey, (long Generation, string Api, string State)> catStamps = [];
    private FilmSourceKey? renderedSourceKey;
    private (long Generation, string Api, string State)? renderedCatStamp;
    private string homeStatusText = "";
    private bool showHomeStatus;
    private bool homeLoading;
    public ObservableCollection<FilmHomeSection> Sections { get; } = new(FilmSectionDefinition.Home.Select(d => new FilmHomeSection(d)));
    public ObservableCollection<FilmDataSection> DataSections { get; } = new(FilmSectionDefinition.Home.Select(d => new FilmDataSection(d)));
    public FilmDataSection ActiveData { get; private set; }
    public bool IsHome { get; private set; }
    public bool IsData { get; private set; }
    public CatalogCardMetrics CardMetrics => CatalogCardMetrics.Portrait;
    public event PropertyChangedEventHandler? PropertyChanged;
    internal event EventHandler<string>? OperationFailed;
    internal FilmCatalogController(FilmSourceService sources, IRuntimeClient runtime, Func<FilmCardItem, Task> openPlayback, Func<Task> openData)
    {
        this.sources = sources; client = new(runtime); catHome = new(runtime); this.openPlayback = openPlayback; this.openData = openData;
        ActiveData = DataSections[0];
        doubanSections = Sections.ToArray();
        doubanDataSections = DataSections.ToArray();
        sources.Changed += SourcesChanged;
        if (sources.IsLoaded) RefreshSources();
    }
    public FilmSourceKey? SelectedSourceKey { get; private set; }
    public bool HasSections => Sections.Count > 0;
    public bool ShowHomeLoading => homeLoading;
    public bool ShowHomeStatus => showHomeStatus;
    public string HomeStatusText => homeStatusText;
    public bool CanRetryHome => showHomeStatus && SelectedSourceKey is not null;
    private void SourcesChanged(object? sender, EventArgs e)
    {
        if (dispatcher?.HasThreadAccess == true) RefreshSources();
        else dispatcher?.TryEnqueue(RefreshSources);
    }
    internal void RefreshSources()
    {
        var available = sources.Videos.Where(video => video.Options.Enabled && video.Options.HomeVisible).OrderBy(video => video.Order).ToArray();
        foreach (var stale in catStamps.Keys.Where(key => !sources.Cats.Any(cat => cat.InstallationId == key.InstallationId)).ToArray())
        { catStamps.Remove(stale); catSnapshots.Remove(stale); }
        foreach (var video in available.Where(video => !video.IsBuiltin))
        {
            var cat = sources.Cats.FirstOrDefault(item => item.InstallationId == video.Key.InstallationId);
            if (cat is null) continue;
            var stamp = (cat.Generation, video.Api, cat.State);
            if (catStamps.TryGetValue(video.Key, out var previous) && previous != stamp) catSnapshots.Remove(video.Key);
            catStamps[video.Key] = stamp;
        }
        var selected = available.FirstOrDefault(video => !video.IsConfigSite && video.Key == SelectedSourceKey)
            ?? available.FirstOrDefault(video => !video.IsConfigSite);
        if (selected is null)
        {
            SelectedSourceKey = null;
            renderedSourceKey = null;
            renderedCatStamp = null;
            Sections.Clear(); DataSections.Clear();
            showHomeStatus = true; homeStatusText = "暂无已启用的首页视频源";
            homeLoading = false;
            Changed(nameof(SelectedSourceKey)); Changed("BrowseSections"); Changed(nameof(HasSections));
            Changed(nameof(ShowHomeStatus)); Changed(nameof(HomeStatusText)); Changed(nameof(ShowHomeLoading)); Changed(nameof(CanRetryHome));
            return;
        }
        (long Generation, string Api, string State)? selectedStamp = !selected.IsBuiltin && catStamps.TryGetValue(selected.Key, out var currentStamp)
            ? currentStamp : null;
        if (!IsHome)
        {
            bool sourceChanged = SelectedSourceKey != selected.Key;
            if (sourceChanged)
            {
                SelectedSourceKey = selected.Key;
                Changed(nameof(SelectedSourceKey));
            }
            if (!sourceChanged && renderedSourceKey == selected.Key && renderedCatStamp == selectedStamp && Sections.Count > 0)
            {
                Changed(nameof(HasSections));
                return;
            }
            if (selected.IsBuiltin)
            {
                SyncSections(doubanSections, doubanDataSections, preserveActiveKey: !sourceChanged);
                renderedSourceKey = selected.Key;
                renderedCatStamp = null;
            }
            else if (catSnapshots.TryGetValue(selected.Key, out var cachedSnap))
            {
                SyncCatSnapshot(cachedSnap, preserveActiveKey: !sourceChanged && renderedSourceKey == selected.Key);
                renderedSourceKey = selected.Key;
                renderedCatStamp = selectedStamp;
            }
            else
            {
                renderedSourceKey = null;
                renderedCatStamp = null;
                Sections.Clear(); DataSections.Clear();
                ActiveData = new FilmDataSection(new FilmSectionDefinition("empty", "影片数据", "cat", "", ""));
            }
            Changed(nameof(HasSections)); Changed("BrowseSections"); Changed(nameof(BrowseActiveData));
            return;
        }
        if (IsHome && !stopping && !disposed && (SelectedSourceKey != selected.Key || renderedSourceKey != selected.Key ||
            renderedCatStamp != selectedStamp || (!selected.IsBuiltin && !catSnapshots.ContainsKey(selected.Key))))
            _ = SelectSourceAsync(selected.Key);
        Changed(nameof(HasSections));
    }
    internal async Task SelectSourceAsync(FilmSourceKey key)
    {
        var video = sources.Videos.FirstOrDefault(item => item.Key == key && item.Options.Enabled && item.Options.HomeVisible);
        if (video is null || video.IsConfigSite) return;
        bool sourceChanged = SelectedSourceKey != key;
        SelectedSourceKey = key;
        if (sourceChanged) Changed(nameof(SelectedSourceKey));
        RetireRequests();
        if (video.IsBuiltin)
        {
            bool unchanged = renderedSourceKey == key && renderedCatStamp is null && Sections.Count > 0;
            SyncSections(doubanSections, doubanDataSections, preserveActiveKey: unchanged);
            renderedSourceKey = key;
            renderedCatStamp = null;
            showHomeStatus = false; homeLoading = false; homeStatusText = "";
            Changed(nameof(ShowHomeStatus)); Changed(nameof(ShowHomeLoading)); Changed(nameof(HomeStatusText)); Changed(nameof(CanRetryHome));
            Changed(nameof(HasSections)); Changed("BrowseSections"); Changed(nameof(BrowseActiveData));
            if (IsHome) foreach (var section in Sections.Where(section => section.State != CatalogSectionState.Ready)) _ = StartSectionLoad(section);
            return;
        }
        var cat = sources.Cats.FirstOrDefault(item => item.InstallationId == key.InstallationId);
        (long Generation, string Api, string State)? stamp = cat is not null ? (cat.Generation, video.Api, cat.State) : null;
        bool sameSourceAndStamp = renderedSourceKey == key && renderedCatStamp == stamp && Sections.Count > 0;
        if (cat is null || !cat.CanDetect)
        {
            if (SelectedSourceKey != key) return;
            renderedSourceKey = null;
            renderedCatStamp = null;
            if (Sections.Count > 0) Sections.Clear();
            if (DataSections.Count > 0) DataSections.Clear();
            ActiveData = new FilmDataSection(new FilmSectionDefinition("empty", "影片数据", "cat", "", ""));
            showHomeStatus = true; homeLoading = false; homeStatusText = "视频源暂不可用";
            Changed("BrowseSections"); Changed(nameof(HasSections)); Changed(nameof(BrowseActiveData));
            Changed(nameof(ShowHomeLoading)); Changed(nameof(ShowHomeStatus)); Changed(nameof(HomeStatusText)); Changed(nameof(CanRetryHome)); return;
        }
        if (!catSnapshots.TryGetValue(key, out var snap))
        {
            if (!sameSourceAndStamp)
            {
                renderedSourceKey = null;
                renderedCatStamp = null;
                Sections.Clear(); DataSections.Clear();
                ActiveData = new FilmDataSection(new FilmSectionDefinition("empty", "影片数据", "cat", "", ""));
                Changed("BrowseSections"); Changed(nameof(HasSections)); Changed(nameof(BrowseActiveData));
            }
            var request = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            homeRequest = request;
            operations.Add(request.Task);
            homeLoading = true; showHomeStatus = false; homeStatusText = "";
            Changed(nameof(ShowHomeStatus)); Changed(nameof(ShowHomeLoading)); Changed(nameof(HomeStatusText)); Changed(nameof(CanRetryHome));
            try
            {
                var loaded = await catHome.LoadHomeAsync(cat, video,
                    () => ReferenceEquals(homeRequest, request) && !stopping && !disposed && SelectedSourceKey == key,
                    CancellationToken.None);
                if (!ReferenceEquals(homeRequest, request) || SelectedSourceKey != key || sources.Cats.FirstOrDefault(item => item.InstallationId == key.InstallationId) is not { } current ||
                    current.Generation != cat.Generation || current.State != cat.State)
                    return;
                snap = loaded; catSnapshots[key] = snap;
            }
            catch (Exception error) when (error is not OperationCanceledException)
            {
                if (!ReferenceEquals(homeRequest, request) || SelectedSourceKey != key) return;
                homeLoading = false; showHomeStatus = true; homeStatusText = "首页加载失败";
                Changed(nameof(ShowHomeLoading)); Changed(nameof(ShowHomeStatus)); Changed(nameof(HomeStatusText)); Changed(nameof(CanRetryHome));
                return;
            }
            finally
            {
                if (ReferenceEquals(homeRequest, request)) homeRequest = null;
                operations.Remove(request.Task);
                request.TrySetResult();
            }
        }
        SyncCatSnapshot(snap, preserveActiveKey: sameSourceAndStamp);
        renderedSourceKey = key;
        renderedCatStamp = stamp;
        showHomeStatus = Sections.Count == 0; homeLoading = false; if (!showHomeStatus) homeStatusText = "";
        Changed("BrowseSections"); Changed(nameof(HasSections)); Changed(nameof(ShowHomeStatus)); Changed(nameof(HomeStatusText)); Changed(nameof(BrowseActiveData));
        Changed(nameof(ShowHomeLoading)); Changed(nameof(CanRetryHome));
    }

    private void SyncCatSnapshot(CatFilmHomeSnapshot snap, bool preserveActiveKey)
    {
        var nextData = snap.Categories
            .Select(category => new FilmDataSection(new FilmSectionDefinition(category.Id, category.Title, "cat", "", ""), category))
            .ToArray();
        SyncSections(snap.Sections, nextData, preserveActiveKey);
    }

    private void SyncSections(IReadOnlyList<FilmHomeSection> nextSections, IReadOnlyList<FilmDataSection> nextDataSections, bool preserveActiveKey)
    {
        SyncCollection(Sections, nextSections, static (left, right) => ReferenceEquals(left, right));
        string? activeKey = preserveActiveKey ? ActiveData?.Key : null;
        if (preserveActiveKey && DataSections.Count == nextDataSections.Count &&
            DataSections.Select(item => item.Key).SequenceEqual(nextDataSections.Select(item => item.Key), StringComparer.Ordinal))
        {
            if (DataSections.Count == 0)
                ActiveData = new FilmDataSection(new FilmSectionDefinition("empty", "影片数据", "cat", "", ""));
            else if (ActiveData is null || !DataSections.Contains(ActiveData))
                ActiveData = DataSections[0];
            return;
        }
        SyncCollection(DataSections, nextDataSections, static (left, right) => ReferenceEquals(left, right));
        if (DataSections.Count == 0)
            ActiveData = new FilmDataSection(new FilmSectionDefinition("empty", "影片数据", "cat", "", ""));
        else if (activeKey is not null && DataSections.FirstOrDefault(item => item.Key == activeKey) is { } matched)
            ActiveData = matched;
        else
            ActiveData = DataSections[0];
    }

    private static void SyncCollection<T>(ObservableCollection<T> target, IReadOnlyList<T> next, Func<T, T, bool> equals)
    {
        if (target.Count == next.Count)
        {
            bool identical = true;
            for (int index = 0; index < next.Count; index++)
            {
                if (!equals(target[index], next[index])) { identical = false; break; }
            }
            if (identical) return;
        }
        int common = Math.Min(target.Count, next.Count);
        for (int index = 0; index < common; index++)
        {
            if (!equals(target[index], next[index])) target[index] = next[index];
        }
        while (target.Count > next.Count) target.RemoveAt(target.Count - 1);
        for (int index = common; index < next.Count; index++) target.Add(next[index]);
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
            if (SelectedSourceKey is { } key &&
                !sources.Videos.Any(video => video.Key == key && video.IsBuiltin) &&
                (Sections.Count == 0 || !catSnapshots.ContainsKey(key)))
                _ = SelectSourceAsync(key);
            else
                foreach (var section in Sections.Where(s => s.State != CatalogSectionState.Ready && !requests.ContainsKey(s)))
                    _ = StartSectionLoad(section);
        }
        else
        {
            if (ActiveData.CanSeedFromHome) ActiveData.Seed(Sections.FirstOrDefault(s => s.Key == ActiveData.Key)?.Items ?? []);
            if (dataRequest is null && ActiveData.State != CatalogSectionState.Ready)
                _ = StartDataLoad(ActiveData, DataPageSize, replace: true);
        }
        return Task.CompletedTask;
    }
    internal void SetInactive() { IsHome = IsData = false; }
    internal Task OpenDataAsync(FilmHomeSection? section = null)
    {
        section ??= Sections.FirstOrDefault();
        if (section is null) return Task.CompletedTask;
        var data = DataSections.FirstOrDefault(candidate => candidate.Key == section.Key);
        if (data is null) return Task.CompletedTask;
        SelectData(data);
        return openData();
    }
    internal void Suspend() { IsHome = IsData = false; RetireRequests(); }
    internal async Task DrainAsync()
    {
        stopping = true; Suspend();
        sources.Changed -= SourcesChanged;
        while (operations.Count > 0) await Task.WhenAll(operations.ToArray());
        disposed = true;
    }
    System.Collections.IEnumerable ICatalogBrowseController.BrowseSections => Sections;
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
        if (section.IsCat && section.CatCategory is null)
        {
            if (SelectedSourceKey is { } key) await SelectSourceAsync(key);
            return;
        }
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
    Task ICatalogBrowseController.RetryHomeAsync() => SelectedSourceKey is { } key ? SelectSourceAsync(key) : Task.CompletedTask;
    Task ICatalogBrowseController.ActivateCardAsync(ICatalogCardDisplay card) =>
        card is IFilmCardDisplay film ? openPlayback(film.ToCard()) : Task.CompletedTask;
    Task ICatalogBrowseController.RefreshDataAsync() => RefreshDataAsync();
    Task ICatalogBrowseController.RetryDataAsync() => RetryDataAsync();
    Task ICatalogBrowseController.LoadMoreDataAsync() => LoadMoreDataAsync();
    Task ICatalogBrowseController.SelectDataFilterAsync(CatalogFilterOption option) => SelectDataFilterAsync(option);
    void ICatalogBrowseController.ReportBrowseError(string message) => OperationFailed?.Invoke(this, message);

    private Task StartSectionLoad(FilmHomeSection section, bool refresh = false)
    {
        if (section.IsCat)
        {
            if (section.CatCategory is null) return Task.CompletedTask;
            var categoryRequest = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            requests.Add(section, categoryRequest);
            section.Begin();
            return RunLoadAsync(categoryRequest,
                async () => (await catHome.LoadCategoryAsync(section.CatCategory, new Dictionary<string, string>(), 1, CancellationToken.None).ConfigureAwait(false)).Items,
                () => requests.TryGetValue(section, out var current) && ReferenceEquals(current, categoryRequest),
                items => section.Complete(items), section.Cancel, () => section.Fail(),
                "栏目加载失败",
                () => { if (requests.TryGetValue(section, out var current) && ReferenceEquals(current, categoryRequest)) requests.Remove(section); });
        }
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
        int? categoryNext = null;
        dataRequest = request;
        dataRequestSection = section;
        dataRequestDefinition = definition;
        section.Begin(replace);
        return RunLoadAsync(request,
            async () =>
            {
                if (section.CatCategory is not { } category)
                {
                    if (definition.Kind == "cat") return Array.Empty<FilmCardItem>();
                    return await LoadAsync(definition with { Refresh = refresh }, start, limit, CancellationToken.None);
                }
                var filters = section.FilterRows.ToDictionary(row => row.Key, row => row.SelectedValue, StringComparer.Ordinal);
                var page = await catHome.LoadCategoryAsync(category, filters, replace ? 1 : section.NextPage, CancellationToken.None);
                categoryNext = page.NextPage;
                return page.Items;
            },
            () => ReferenceEquals(dataRequest, request) && ReferenceEquals(ActiveData, section) && section.Definition == dataRequestDefinition,
            items =>
            {
                if (section.CatCategory is not null) section.CompleteCategory(items, replace ? 1 : section.NextPage, categoryNext);
                else if (replace) section.Replace(items, items.Count, items.Count >= limit, (items as FilmHomePage)?.Cache);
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
        homeRequest = null;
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
