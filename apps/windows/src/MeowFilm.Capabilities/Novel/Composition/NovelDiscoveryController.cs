using System.Collections;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Text.Json;
using Microsoft.UI.Xaml;
using MeowFilm.Desktop;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;
using static MeowFilm.Capabilities.NovelCapability;

namespace MeowFilm.Capabilities;

internal sealed partial class NovelDiscoveryController(NovelCapability owner) : ICatalogBrowseController
{
    public event PropertyChangedEventHandler? PropertyChanged;
    public string OperationErrorText(Exception error) => owner.OperationErrorText(error);
    private NovelSourceService Sources => owner.Sources;
    private NovelView view => owner.DebugView;
    private string route => owner.Route;
    private bool stopping => owner.IsStopping;
    private bool disposed => owner.IsStopping;
    private CancellationTokenSource discoveryLifetime = new();
    private readonly Dictionary<NovelHomeSection, CancellationTokenSource> sectionRequests = [];
    private readonly NovelOperationLifetime operationLifetime = new();
    private readonly HashSet<Task> discoveryOperations = [];
    private CancellationTokenSource? homeRequest;
    private CancellationTokenSource? dataRequest;
    private NovelDataSection? dataRequestSection;
    private (string InstallationId, long Revision)? loadedKindsSource;
    private bool discoveryInvalidated = true;
    private string? pendingRestoreSectionKey;

    internal void SetPendingRestoreSectionKey(string? key) => pendingRestoreSectionKey = key;

    public NovelSource? ExploreSource { get; private set; }
    public ObservableCollection<NovelHomeSection> Sections { get; } = [];
    public IReadOnlyList<NovelDataSection> DataSections { get; private set; } = [];
    public NovelDataSection ActiveNovelData { get; internal set; } = new(new("", "", [new("", "", "")]));
    public NovelDiscoveryState HomeState { get; private set; } = NovelDiscoveryState.Idle;
    public string DiscoveryError { get; private set; } = "";

    internal bool IsDiscoveryBusy =>
        homeRequest is not null || sectionRequests.Count > 0 || dataRequest is not null;

    public bool IsHome => route == HomeRoute;
    public bool IsData => route == DataRoute;
    IEnumerable ICatalogBrowseController.BrowseSections => Sections;
    public bool HasSections => Sections.Count > 0;
    public bool ShowHomeLoading => !HasSections && HomeState is NovelDiscoveryState.Idle or NovelDiscoveryState.Loading;
    public bool ShowHomeStatus => !HasSections && !ShowHomeLoading;
    public string HomeStatusText => HomeState switch
    {
        NovelDiscoveryState.Failed => DiscoveryError.Length > 0 ? DiscoveryError : "发现加载失败",
        NovelDiscoveryState.Cancelled => "加载已取消",
        NovelDiscoveryState.Unavailable => ExploreSource is null ? "无可用发现书源" : "书源不可用",
        NovelDiscoveryState.Empty => "暂无可用分类",
        _ => ""
    };
    public bool CanRetryHome => !HasSections && HomeState is NovelDiscoveryState.Failed or NovelDiscoveryState.Cancelled;
    public string HomeActionText => "导入书源";
    public bool CanHomeAction => !HasSections && ExploreSource is null && HomeState == NovelDiscoveryState.Unavailable;
    public Task InvokeHomeActionAsync(FrameworkElement element) =>
        !stopping && !disposed ? owner.ImportSourcesAsync(element, owner.PresentationToken) : Task.CompletedTask;
    CatalogDataSection ICatalogBrowseController.BrowseActiveData =>
        DataSections.Contains(ActiveNovelData) ? ActiveNovelData : CatalogDataSection.Empty;
    string ICatalogBrowseController.DataRefreshAutomationName => "刷新分类书籍";
    string ICatalogBrowseController.DataListAutomationName => "分类书籍列表";
    string ICatalogBrowseController.DataRetryAutomationName => "重试加载分类书籍";
    string ICatalogBrowseController.DataMoreAutomationName => "加载更多书籍";

    internal static bool CanExplore(NovelSource source) =>
        source.Enabled && source.EnabledExplore;

    internal bool HasLoadedKindsFor(NovelSource? source) =>
        loadedKindsSource is { } loaded && source is not null &&
        loaded.InstallationId == source.InstallationId && loaded.Revision == source.Revision &&
        !discoveryInvalidated;

    private bool NeedsHomeKindsLoad =>
        discoveryInvalidated ||
        (!HasLoadedKindsFor(ExploreSource) && HomeState is not (NovelDiscoveryState.Unavailable or NovelDiscoveryState.Failed));

    internal void InvalidateDiscoverySource()
    {
        if (ExploreSource is not { } selected)
        {
            var first = Sources.Sources.FirstOrDefault(CanExplore);
            if (first is null)
            {
                discoveryInvalidated = true;
                PublishBrowseProperties();
                return;
            }
            ExploreSource = first;
            discoveryInvalidated = true;
            DiscoveryError = "";
            HomeState = NovelDiscoveryState.Idle;
            PublishBrowseProperties();
            if (DesktopVisual.IsVisible(view) && route == HomeRoute)
                BeginHomeLoad();
            return;
        }
        var current = Sources.Sources.FirstOrDefault(s => s.InstallationId == selected.InstallationId);
        if (current is not null && current.Revision == selected.Revision &&
            (CanExplore(current) || !CanExplore(selected)))
        {
            ExploreSource = current;
            return;
        }
        RotateDiscoveryLifetime();
        // Keep the selected identity, including a removed source, until the user chooses another.
        ExploreSource = current ?? selected;
        ClearDiscoverySections();
        discoveryInvalidated = true;
        DiscoveryError = "";
        HomeState = current is not null && CanExplore(current) ? NovelDiscoveryState.Idle : NovelDiscoveryState.Unavailable;
        PublishBrowseProperties();
        if (DesktopVisual.IsVisible(view) && route == HomeRoute && HomeState == NovelDiscoveryState.Idle)
            BeginHomeLoad();
    }

    internal void SelectExploreSource(NovelSource source, bool resetScroll = true)
    {
        ArgumentNullException.ThrowIfNull(source);
        if (ExploreSource?.InstallationId == source.InstallationId && ExploreSource?.Revision == source.Revision)
            return;
        RotateDiscoveryLifetime();
        ExploreSource = source;
        ClearDiscoverySections();
        discoveryInvalidated = true;
        DiscoveryError = "";
        HomeState = CanExplore(source) ? NovelDiscoveryState.Idle : NovelDiscoveryState.Unavailable;
        if (resetScroll) view.ResetBrowseScroll();
        PublishBrowseProperties();
        view.Present();
    }

    internal async Task SwitchExploreSourceAsync(NovelSource source, CancellationToken token)
    {
        SelectExploreSource(source);
        if (route == HomeRoute)
            await EnsureHomeLoadedAsync(token, forceReloadKinds: true);
    }

    internal void BeginHomeLoad()
    {
        if (homeRequest is null) owner.RunUi(ct => EnsureHomeLoadedAsync(ct));
    }

    internal void BeginDataLoad() => owner.RunUi(EnsureDataLoadedAsync);

    internal async Task EnsureHomeLoadedAsync(CancellationToken token, bool forceReloadKinds = false)
    {
        token.ThrowIfCancellationRequested();
        if (stopping || disposed) return;
        var sourceLifetime = discoveryLifetime.Token;

        if (forceReloadKinds || NeedsHomeKindsLoad)
        {
            await LoadHomeKindsAsync(token);
        }

        if (token.IsCancellationRequested || sourceLifetime.IsCancellationRequested || stopping || disposed) return;

        if (Sections.Count > 0 && ExploreSource is { } active && CanExplore(active) && HasLoadedKindsFor(active))
        {
            var targets = Sections
                .Where(s => s.State != CatalogSectionState.Ready && !sectionRequests.ContainsKey(s))
                .ToArray();
            if (targets.Length > 0)
            {
                await Task.WhenAll(targets.Select(s => StartNovelSectionLoadAsync(s, token)));
                token.ThrowIfCancellationRequested();
            }
        }
        if (!token.IsCancellationRequested && !stopping && !disposed && Sections.Count > 0 && Sections.All(s => s.State == CatalogSectionState.Failed && s.Items.Count == 0))
        {
            DiscoveryError = Sections.Select(s => s.StatusText).FirstOrDefault(text => !string.IsNullOrWhiteSpace(text)) ?? "书源发现加载失败";
            Sections.Clear();
            HomeState = NovelDiscoveryState.Failed;
            PublishBrowseProperties();
        }
    }

    internal async Task LoadHomeKindsAsync(CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (stopping || disposed) return;
        RetireDiscoveryRequests();
        using var request = CancellationTokenSource.CreateLinkedTokenSource(discoveryLifetime.Token, token);
        homeRequest = request;
        DiscoveryError = "";
        HomeState = NovelDiscoveryState.Loading;
        PublishBrowseProperties();

        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        discoveryOperations.Add(completion.Task);
        try
        {
            await Sources.EnsureExecutionReadyAsync(request.Token);
            request.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(homeRequest, request)) return;

            var target = ExploreSource ?? Sources.Sources.FirstOrDefault(CanExplore);
            var current = target is null
                ? null
                : Sources.Sources.FirstOrDefault(s => s.InstallationId == target.InstallationId);
            bool firstSelection = ExploreSource is null && current is not null;
            ExploreSource = current ?? target;
            if (firstSelection) view.Present();

            if (current is null || !CanExplore(current))
            {
                ClearDiscoverySections();
                discoveryInvalidated = false;
                HomeState = NovelDiscoveryState.Unavailable;
                PublishBrowseProperties();
                return;
            }

            if (stopping || disposed || !ReferenceEquals(homeRequest, request)) return;
            var result = await Sources.InvokeAsync(current, "exploreKinds", new { }, request.Token);
            request.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(homeRequest, request)) return;

            var rawKinds = ReadDiscoveryKinds(result.GetProperty("kinds"));
            var definitions = BuildSectionDefinitions(rawKinds);
            ClearDiscoverySections();
            foreach (var def in definitions)
                Sections.Add(new NovelHomeSection(def));
            DataSections = definitions.Select(def => new NovelDataSection(def)).ToArray();
            if (DataSections.Count > 0)
                ActiveNovelData = DataSections[0];

            loadedKindsSource = (current.InstallationId, current.Revision);
            discoveryInvalidated = false;
            HomeState = Sections.Count == 0 ? NovelDiscoveryState.Empty : NovelDiscoveryState.Ready;
            PublishBrowseProperties();
        }
        catch (OperationCanceledException)
        {
            if (ReferenceEquals(homeRequest, request))
            {
                HomeState = NovelDiscoveryState.Cancelled;
                PublishBrowseProperties();
            }
            throw;
        }
        catch (Exception error)
        {
            if (ReferenceEquals(homeRequest, request))
            {
                DiscoveryError = DiscoveryErrorText(error, "发现加载失败");
                HomeState = NovelDiscoveryState.Failed;
                PublishBrowseProperties();
            }
        }
        finally
        {
            if (ReferenceEquals(homeRequest, request))
                homeRequest = null;
            discoveryOperations.Remove(completion.Task);
            completion.TrySetResult();
        }
    }

    private Task StartNovelSectionLoadAsync(
        NovelHomeSection section,
        CancellationToken token)
    {
        if (token.IsCancellationRequested || stopping || disposed || ExploreSource is not { } source || !CanExplore(source))
            return Task.CompletedTask;
        if (sectionRequests.ContainsKey(section))
            return Task.CompletedTask;

        var request = CancellationTokenSource.CreateLinkedTokenSource(discoveryLifetime.Token, token);
        sectionRequests.Add(section, request);
        section.Begin();
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Task operation = completion.Task;
        discoveryOperations.Add(operation);
        _ = RunAsync();
        return operation;

        async Task RunAsync()
        {
            try
            {
                await Task.Yield();
                request.Token.ThrowIfCancellationRequested();
                if (!CanPublishSection(section, source, request)) return;
                var page = await Sources.InvokeAsync(source, "explore",
                    new { url = section.DefaultOption.Url, page = 1 }, request.Token);
                request.Token.ThrowIfCancellationRequested();
                var books = NovelBook.ReadList(page.GetProperty("books"), source, "INVALID_DISCOVERY_BOOKS");
                request.Token.ThrowIfCancellationRequested();
                if (CanPublishSection(section, source, request))
                    section.Complete(Sources, books);
            }
            catch (OperationCanceledException)
            {
                if (CanPublishSection(section, source, request))
                    section.Cancel();
            }
            catch (Exception error)
            {
                if (CanPublishSection(section, source, request))
                {
                    string text = DiscoveryErrorText(error, "栏目加载失败");
                    section.Fail(text);
                }
            }
            finally
            {
                if (sectionRequests.TryGetValue(section, out var current) && ReferenceEquals(current, request))
                    sectionRequests.Remove(section);
                discoveryOperations.Remove(operation);
                request.Dispose();
                completion.TrySetResult();
            }
        }
    }

    private bool CanPublishSection(
        NovelHomeSection section,
        NovelSource source,
        CancellationTokenSource request) =>
        !stopping && !disposed &&
        ExploreSource?.InstallationId == source.InstallationId && ExploreSource?.Revision == source.Revision &&
        sectionRequests.TryGetValue(section, out var current) && ReferenceEquals(current, request);

    internal async Task EnsureDataLoadedAsync(CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (stopping || disposed) return;
        var sourceLifetime = discoveryLifetime.Token;

        if (NeedsHomeKindsLoad)
        {
            await LoadHomeKindsAsync(token);
        }
        if (token.IsCancellationRequested || sourceLifetime.IsCancellationRequested || stopping || disposed ||
            ExploreSource is not { } active || !CanExplore(active) || !HasLoadedKindsFor(active)) return;
        if (pendingRestoreSectionKey is { Length: > 0 } restoreKey)
        {
            pendingRestoreSectionKey = null;
            var restored = DataSections.FirstOrDefault(d => string.Equals(d.Key, restoreKey, StringComparison.Ordinal));
            if (restored is not null && !ReferenceEquals(ActiveNovelData, restored))
            {
                RetireDataRequest();
                ActiveNovelData = restored;
                PublishBrowseProperties();
            }
        }
        if (!DataSections.Contains(ActiveNovelData))
        {
            if (DataSections.Count == 0) return;
            ActiveNovelData = DataSections[0];
            PublishBrowseProperties();
        }

        if (ActiveNovelData.CanSeedFromHome)
        {
            var home = Sections.FirstOrDefault(s => s.Key == ActiveNovelData.Key);
            if (home is { State: CatalogSectionState.Ready })
            {
                ActiveNovelData.SeedFromHome(home.Items, home.HasItems);
                return;
            }
        }

        if (ActiveNovelData.State is CatalogSectionState.Pending or CatalogSectionState.Cancelled && dataRequest is null)
        {
            await StartNovelDataLoadAsync(
                ActiveNovelData,
                token,
                replace: ActiveNovelData.Items.Count == 0 || ActiveNovelData.ReloadPending);
            token.ThrowIfCancellationRequested();
        }
    }

    private Task StartNovelDataLoadAsync(
        NovelDataSection section,
        CancellationToken token,
        bool replace)
    {
        if (token.IsCancellationRequested || stopping || disposed) return Task.CompletedTask;
        if (!IsData || ExploreSource is not { } source || !CanExplore(source))
        {
            if (IsData) section.Fail(ExploreSource is null ? "无可用发现书源" : "书源不可用");
            return Task.CompletedTask;
        }

        int nextPage = replace || section.Page == 0 ? 1 : section.Page + 1;
        string url = section.SelectedOption.Url;
        var request = CancellationTokenSource.CreateLinkedTokenSource(discoveryLifetime.Token, token);
        dataRequest = request;
        dataRequestSection = section;
        section.Begin(replace);
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Task operation = completion.Task;
        discoveryOperations.Add(operation);
        _ = RunAsync();
        return operation;

        async Task RunAsync()
        {
            try
            {
                await Task.Yield();
                request.Token.ThrowIfCancellationRequested();
                await Sources.EnsureExecutionReadyAsync(request.Token);
                request.Token.ThrowIfCancellationRequested();
                if (!CanPublishData(section, source, request)) return;
                var page = await Sources.InvokeAsync(source, "explore", new { url, page = nextPage }, request.Token);
                request.Token.ThrowIfCancellationRequested();
                var books = NovelBook.ReadList(page.GetProperty("books"), source, "INVALID_DISCOVERY_BOOKS");
                request.Token.ThrowIfCancellationRequested();
                if (CanPublishData(section, source, request))
                    section.CompletePage(Sources, books, nextPage, replace);
            }
            catch (OperationCanceledException)
            {
                if (CanPublishData(section, source, request))
                    section.Cancel();
            }
            catch (Exception error)
            {
                if (CanPublishData(section, source, request))
                {
                    string text = DiscoveryErrorText(error, "书籍加载失败");
                    section.Fail(text);
                }
            }
            finally
            {
                if (ReferenceEquals(dataRequest, request))
                {
                    dataRequest = null;
                    dataRequestSection = null;
                }
                discoveryOperations.Remove(operation);
                request.Dispose();
                completion.TrySetResult();
            }
        }
    }

    private bool CanPublishData(
        NovelDataSection section,
        NovelSource source,
        CancellationTokenSource request) =>
        !stopping && !disposed && ReferenceEquals(ActiveNovelData, section) &&
        ExploreSource?.InstallationId == source.InstallationId && ExploreSource?.Revision == source.Revision &&
        ReferenceEquals(dataRequest, request) && ReferenceEquals(dataRequestSection, section);

    internal async Task SwitchToDataSectionAsync(NovelDataSection selected, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(selected);
        if (!ReferenceEquals(ActiveNovelData, selected))
        {
            RetireDataRequest();
            ActiveNovelData = selected;
            view.ClearDataScrollMemory();
            PublishBrowseProperties();
        }
        await owner.NavigateAsync(DataRoute, cancellationToken);
    }

    internal Task OpenNovelDataAsync(NovelHomeSection? section = null)
    {
        if (stopping || disposed || !IsHome || Sections.Count == 0) return Task.CompletedTask;
        section ??= Sections[0];
        var selected = DataSections.FirstOrDefault(d => d.Key == section.Key);
        if (selected is null) return Task.CompletedTask;
        if (!ReferenceEquals(ActiveNovelData, selected))
        {
            RetireDataRequest();
            ActiveNovelData = selected;
            view.ClearDataScrollMemory();
            PublishBrowseProperties();
        }
        owner.Request(DataRoute);
        return Task.CompletedTask;
    }

    internal Task RefreshNovelSectionAsync(NovelHomeSection section) =>
        !stopping && !disposed && IsHome && Sections.Contains(section) && !sectionRequests.ContainsKey(section)
            ? StartNovelSectionLoadAsync(section, owner.PresentationToken)
            : Task.CompletedTask;

    internal async Task RetryNovelSectionAsync(NovelHomeSection section)
    {
        ArgumentNullException.ThrowIfNull(section);
        if (stopping || disposed || !IsHome || !Sections.Contains(section) ||
            sectionRequests.ContainsKey(section) || !section.CanRetry)
            return;
        await StartNovelSectionLoadAsync(section, owner.PresentationToken);
    }

    internal Task RefreshNovelHomeAsync(CancellationToken token) =>
        EnsureHomeLoadedAsync(token, forceReloadKinds: true);

    internal Task RefreshNovelDataAsync() =>
        !stopping && !disposed && IsData && dataRequest is null && DataSections.Contains(ActiveNovelData)
            ? StartNovelDataLoadAsync(ActiveNovelData, owner.PresentationToken, replace: true)
            : Task.CompletedTask;

    internal async Task RetryNovelDataAsync()
    {
        var section = ActiveNovelData;
        if (stopping || disposed || !IsData || dataRequest is not null || !section.CanRetry || !DataSections.Contains(section))
            return;
        await StartNovelDataLoadAsync(section, owner.PresentationToken, replace: section.Items.Count == 0 || section.ReloadPending);
    }

    internal async Task LoadMoreNovelDataAsync()
    {
        var section = ActiveNovelData;
        if (stopping || disposed || !IsData || dataRequest is not null || !section.CanPage || !DataSections.Contains(section))
            return;
        await StartNovelDataLoadAsync(section, owner.PresentationToken, replace: section.ReloadPending);
    }

    internal async Task SelectNovelDataFilterAsync(CatalogFilterOption option)
    {
        ArgumentNullException.ThrowIfNull(option);
        var section = ActiveNovelData;
        if (stopping || disposed || !IsData || !DataSections.Contains(section)) return;
        if (!section.Contains(option))
            throw new ArgumentException("Unknown novel filter option.", nameof(option));
        if (option.IsSelected) return;

        RetireDataRequest();
        if (!section.SelectFilter(option)) return;
        await StartNovelDataLoadAsync(section, owner.PresentationToken, replace: true);
    }


    Task ICatalogBrowseController.OpenSectionAsync(CatalogHomeSection section) =>
        OpenNovelDataAsync(section as NovelHomeSection);

    Task ICatalogBrowseController.RefreshSectionAsync(CatalogHomeSection section) =>
        section is NovelHomeSection s ? RefreshNovelSectionAsync(s) : Task.CompletedTask;

    Task ICatalogBrowseController.RetrySectionAsync(CatalogHomeSection section) =>
        section is NovelHomeSection s ? RetryNovelSectionAsync(s) : Task.CompletedTask;

    Task ICatalogBrowseController.RetryHomeAsync() =>
        !stopping && !disposed && IsHome ? EnsureHomeLoadedAsync(owner.PresentationToken, forceReloadKinds: true) : Task.CompletedTask;

    Task ICatalogBrowseController.ActivateCardAsync(ICatalogCardDisplay card) =>
        card is NovelCardItem item ? owner.OpenBookAsync(item.Book, owner.PresentationToken) : Task.CompletedTask;

    Task ICatalogBrowseController.RefreshDataAsync() => RefreshNovelDataAsync();
    Task ICatalogBrowseController.RetryDataAsync() => RetryNovelDataAsync();
    Task ICatalogBrowseController.LoadMoreDataAsync() => LoadMoreNovelDataAsync();
    Task ICatalogBrowseController.SelectDataFilterAsync(CatalogFilterOption option) => SelectNovelDataFilterAsync(option);
    void ICatalogBrowseController.ReportBrowseError(string message) => owner.Notify(message);

    internal void ResumeDiscoveryIfVisible()
    {
        if (stopping || disposed || !DesktopVisual.IsVisible(view)) return;
        if (IsHome)
        {
            bool needsHome = NeedsHomeKindsLoad ||
                Sections.Any(s => s.State is CatalogSectionState.Pending or CatalogSectionState.Cancelled);
            if (needsHome) BeginHomeLoad();
        }
        else if (IsData && DataSections.Contains(ActiveNovelData) &&
                 ActiveNovelData.State is CatalogSectionState.Pending or CatalogSectionState.Cancelled &&
                 dataRequest is null)
        {
            BeginDataLoad();
        }
    }

    private void ClearDiscoverySections()
    {
        loadedKindsSource = null;
        Sections.Clear();
        DataSections = [];
    }

    private void RotateDiscoveryLifetime()
    {
        discoveryLifetime.Cancel();
        discoveryLifetime.Dispose();
        discoveryLifetime = new();
        RetireDiscoveryRequests();
    }

    private void RetireDiscoveryRequests()
    {
        var previous = homeRequest;
        homeRequest = null;
        previous?.Cancel();
        if (HomeState == NovelDiscoveryState.Loading) HomeState = NovelDiscoveryState.Cancelled;
        RetireSectionRequests();
        RetireDataRequest();
    }
    internal void RetireSectionRequests()
    {
        foreach (var (section, request) in sectionRequests)
        {
            request.Cancel();
            section.Cancel();
        }
        sectionRequests.Clear();
    }
    internal void RetireDataRequest()
    {
        var previous = dataRequest;
        dataRequest = null;
        previous?.Cancel();
        dataRequestSection?.Cancel();
        dataRequestSection = null;
    }
    internal void PrepareShutdown()
    {
        discoveryLifetime.Cancel();
        RetireDiscoveryRequests();
    }

    internal async Task DrainDiscoveryAsync()
    {
        await Task.WhenAll(discoveryOperations.ToArray());
        if (stopping) discoveryLifetime.Dispose();
    }

    internal void PublishBrowseProperties()
    {
        PropertyChanged?.Invoke(this, new(null));
        owner.RaisePropertyChanged(nameof(NovelCapability.Discovery));
    }

    private static string DiscoveryErrorText(Exception error, string fallback) =>
        error is BridgeException { Code: "WEB_INTERACTION_REQUIRED" } ? "书源需要网页验证" : fallback;

    private static NovelKind[] ReadDiscoveryKinds(JsonElement values)
    {
        if (values.ValueKind != JsonValueKind.Array) throw new JsonException("INVALID_DISCOVERY_KINDS");
        var result = new List<NovelKind>();
        foreach (var value in values.EnumerateArray())
        {
            if (value.ValueKind != JsonValueKind.Object) continue;
            string title = NovelJson.Text(value, "title").Trim();
            string url = NovelJson.Text(value, "url").Trim();
            if (title.Length == 0 && url.Length == 0) continue;
            result.Add(new(title.Length == 0 ? "未命名" : title, url));
        }
        if (values.GetArrayLength() > 0 && result.Count == 0) throw new JsonException("INVALID_DISCOVERY_KINDS");
        return result.ToArray();
    }

    internal static IReadOnlyList<NovelSectionDefinition> BuildSectionDefinitions(IReadOnlyList<NovelKind> kinds)
    {
        var sections = new List<(string Key, string Title, List<NovelKindOption> Options)>();
        (string Key, string Title)? heading = null;
        for (int index = 0; index < kinds.Count; index++)
        {
            var kind = kinds[index];
            string title = kind.Title.Trim();
            string url = kind.Url.Trim();
            if (url.Length == 0)
            {
                if (title.Length > 0)
                    heading = ($"group-{index}", title);
                continue;
            }
            var option = new NovelKindOption($"item-{index}", title.Length == 0 ? "未命名" : title, url);
            if (heading is { } group)
            {
                if (sections.Count == 0 || sections[^1].Key != group.Key)
                    sections.Add((group.Key, group.Title, []));
                sections[^1].Options.Add(option);
            }
            else
            {
                sections.Add((option.Id, option.Title, [option]));
            }
        }
        return sections.Select(s => new NovelSectionDefinition(s.Key, s.Title, s.Options)).ToArray();
    }
}
