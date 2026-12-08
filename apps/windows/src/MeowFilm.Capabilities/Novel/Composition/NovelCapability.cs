using System.Text.Json;
using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using System.Collections.ObjectModel;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using MeowFilm.Desktop;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

public sealed partial class NovelCapability : IDesktopModule, IDesktopNavigationSource, IDesktopNavigationRetention, IDesktopImmersiveSource, IDesktopSidebarSource, IDebugModuleAdapterSource, ICatalogBrowseController
{
    public const string HomeRoute = "novel-home", DataRoute = "novel-data", BookRoute = "novel-book", ReaderRoute = "novel-reader";
    private readonly NovelDiscoveryController discovery;
    private readonly NovelSettingsController settingsController;
    internal bool IsStopping => stopping || disposed;
    private readonly NovelOperationLifetime work = new();
    private CancellationTokenSource presentation = new();
    private readonly Dictionary<string, NovelBookSession> sessions = [];
    private readonly HashSet<Task> retiringSessions = [];
    private readonly NovelView view;
    private readonly NovelSettingsView settings;
    private readonly NovelDebugAdapter debugAdapter;
    internal NovelView DebugView => view;
    internal NovelSettingsView DebugSettings => settings;
    public IDebugModuleAdapter DebugAdapter => debugAdapter;
    internal FrameworkElement? SearchWebOwner { get; set; }
    internal CancellationToken PresentationToken => presentation.Token;
    private bool stopping, disposed, publishedImmersive;
    private Task? preparation, disposal;
    private string route = HomeRoute, publishedRoute = HomeRoute;
    public NovelCapability(IRuntimeClient runtime, IStorageDatabase store, string? tempRoot = null)
    {
        Sources = new NovelSourceService(runtime, store);
        Library = new NovelLibrary(store);
        Rules = new NovelRuleProgram(runtime);
        Search = new(Sources, Rules);
        Navigation = [new(HomeRoute, "小说", "\uE8F1", ShowInSidebar: false)
            { IconData = "M12,5 C9,3 6,3 3,4 L3,19 C6,18 9,18 12,20 C15,18 18,18 21,19 L21,4 C18,3 15,3 12,5 L12,20" },
            new(DataRoute, "栏目详情", "\uE8F1", ShowInSidebar: false),
            new(BookRoute, "书籍详情", "\uE8F1", ShowInSidebar: false), new(ReaderRoute, "阅读", "\uE8F1", ShowInSidebar: false)];
        discovery = new(this); settingsController = new(this);
        view = new(this); settings = new(this); debugAdapter = new(this);
        Library.Changed += LibraryChanged; Sources.Changed += SourcesChanged; Sources.ApplyFailed += SourceApplyFailed;
        Sources.InteractAsync = (request, token) =>
        {
            view.PauseReading();
            FrameworkElement owner = DesktopVisual.IsVisible(settings) ? settings : DesktopVisual.IsVisible(view) ? view :
                SearchWebOwner is { } searchOwner && DesktopVisual.IsVisible(searchOwner) ? searchOwner : throw new OperationCanceledException(token);
            return NovelWebInteraction.ShowAsync(owner, Rules, request, token, tempRoot);
        };
    }
    public NovelSource? ExploreSource => discovery.ExploreSource;
    public ObservableCollection<NovelHomeSection> Sections => discovery.Sections;
    public IReadOnlyList<NovelDataSection> DataSections => discovery.DataSections;
    public NovelDataSection ActiveNovelData => discovery.ActiveNovelData;
    public NovelDiscoveryState HomeState => discovery.HomeState;
    public string DiscoveryError => discovery.DiscoveryError;
    public bool IsHome => discovery.IsHome;
    public bool IsData => discovery.IsData;
    public bool HasSections => discovery.HasSections;
    public bool ShowHomeLoading => discovery.ShowHomeLoading;
    public bool ShowHomeStatus => discovery.ShowHomeStatus;
    public string HomeStatusText => discovery.HomeStatusText;
    public bool CanRetryHome => discovery.CanRetryHome;
    public bool CanImportHome => discovery.CanImportHome;
    internal bool IsDiscoveryBusy => discovery.IsDiscoveryBusy;
    internal static bool CanExplore(NovelSource source) => NovelDiscoveryController.CanExplore(source);
    internal static IReadOnlyList<NovelSectionDefinition> BuildSectionDefinitions(IReadOnlyList<NovelKind> kinds) => NovelDiscoveryController.BuildSectionDefinitions(kinds);
    internal void SelectExploreSource(NovelSource source, bool resetScroll = true) => discovery.SelectExploreSource(source, resetScroll);
    internal Task SwitchExploreSourceAsync(NovelSource source, CancellationToken token) => discovery.SwitchExploreSourceAsync(source, token);
    internal Task EnsureHomeLoadedAsync(CancellationToken token, bool forceReloadKinds = false) => discovery.EnsureHomeLoadedAsync(token, forceReloadKinds);
    internal Task EnsureDataLoadedAsync(CancellationToken token) => discovery.EnsureDataLoadedAsync(token);
    internal Task SwitchToDataSectionAsync(NovelDataSection selected, CancellationToken token) => discovery.SwitchToDataSectionAsync(selected, token);
    internal Task OpenNovelDataAsync(NovelHomeSection? section = null) => discovery.OpenNovelDataAsync(section);
    internal Task RefreshNovelSectionAsync(NovelHomeSection section) => discovery.RefreshNovelSectionAsync(section);
    internal Task RetryNovelSectionAsync(NovelHomeSection section) => discovery.RetryNovelSectionAsync(section);
    internal Task RefreshNovelHomeAsync(CancellationToken token) => discovery.RefreshNovelHomeAsync(token);
    internal Task RefreshNovelDataAsync() => discovery.RefreshNovelDataAsync();
    internal Task RetryNovelDataAsync() => discovery.RetryNovelDataAsync();
    internal Task LoadMoreNovelDataAsync() => discovery.LoadMoreNovelDataAsync();
    internal Task SelectNovelDataFilterAsync(CatalogFilterOption option) => discovery.SelectNovelDataFilterAsync(option);
    internal void ResumeDiscoveryIfVisible() => discovery.ResumeDiscoveryIfVisible();
    private ICatalogBrowseController Browse => discovery;
    System.Collections.IEnumerable ICatalogBrowseController.BrowseSections => Browse.BrowseSections;
    CatalogDataSection ICatalogBrowseController.BrowseActiveData => Browse.BrowseActiveData;
    string ICatalogBrowseController.DataRefreshAutomationName => Browse.DataRefreshAutomationName;
    string ICatalogBrowseController.DataListAutomationName => Browse.DataListAutomationName;
    string ICatalogBrowseController.DataRetryAutomationName => Browse.DataRetryAutomationName;
    string ICatalogBrowseController.DataMoreAutomationName => Browse.DataMoreAutomationName;
    Task ICatalogBrowseController.OpenSectionAsync(CatalogHomeSection section) => Browse.OpenSectionAsync(section);
    Task ICatalogBrowseController.RefreshSectionAsync(CatalogHomeSection section) => Browse.RefreshSectionAsync(section);
    Task ICatalogBrowseController.RetrySectionAsync(CatalogHomeSection section) => Browse.RetrySectionAsync(section);
    Task ICatalogBrowseController.RetryHomeAsync() => Browse.RetryHomeAsync();
    Task ICatalogBrowseController.ImportHomeAsync(FrameworkElement owner) => Browse.ImportHomeAsync(owner);
    Task ICatalogBrowseController.ActivateCardAsync(ICatalogCardDisplay card) => Browse.ActivateCardAsync(card);
    Task ICatalogBrowseController.RefreshDataAsync() => Browse.RefreshDataAsync();
    Task ICatalogBrowseController.RetryDataAsync() => Browse.RetryDataAsync();
    Task ICatalogBrowseController.LoadMoreDataAsync() => Browse.LoadMoreDataAsync();
    Task ICatalogBrowseController.SelectDataFilterAsync(CatalogFilterOption option) => Browse.SelectDataFilterAsync(option);
    void ICatalogBrowseController.ReportBrowseError(string message) => Browse.ReportBrowseError(message);
    public string Id => "novel";
    public string Title => "小说";
    public string Version => "0.1.0";
    public ObservableCollection<NavigationItem> Navigation { get; }
    public FrameworkElement View => view;
    public FrameworkElement SidebarView => view.SidebarView;
    public FrameworkElement SettingsView => settings;
    public FrameworkElement? PlayerView => null;
    public bool IsImmersive => route == ReaderRoute;
    public string Route => route;
    public string Notice { get; private set; } = "";
    public NovelSourceService Sources { get; }
    public NovelLibrary Library { get; }
    public NovelRuleProgram Rules { get; }
    public NovelSearch Search { get; }
    public NovelBookSession? Session { get; private set; }
    public event PropertyChangedEventHandler? PropertyChanged;
    public event EventHandler<DesktopNavigationRequestEventArgs>? NavigationRequested;
    public event EventHandler? SettingsRequested;
    internal void RequestSettings() => SettingsRequested?.Invoke(this, EventArgs.Empty);
    internal void RaisePropertyChanged(string propertyName) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
    private void LibraryChanged(object? sender, EventArgs e)
    {
        if (e is not NovelLibraryChangeEventArgs change || change.Rules)
            settingsController.RefreshRules();
        Publish();
        RefreshReaderSettings();
    }
    internal void RefreshReaderSettings() => settingsController.RefreshReaderSettings();
    private void SourceApplyFailed(object? sender, string text)
    {
        if (stopping || disposed) return;
        if (view.DispatcherQueue.HasThreadAccess) Notify(text);
        else _ = view.DispatcherQueue.TryEnqueue(() => { if (!stopping && !disposed) Notify(text); });
    }
    private void SourcesChanged(object? sender, EventArgs e)
    {
        if (stopping || disposed) return;
        if (view.DispatcherQueue.HasThreadAccess) ApplySourcesChanged(e);
        else _ = view.DispatcherQueue.TryEnqueue(() => { if (!stopping && !disposed) ApplySourcesChanged(e); });
    }
    private void ApplySourcesChanged(EventArgs e)
    {
        Search.SourcesChanged();
        if (e is NovelSourceProjectionChange change)
        {
            foreach (var session in sessions.Values) session.InvalidateSources(change.Retired);
            if (Session is { } book && change.Retired.Contains(book.Book.InstallationId))
            { book.Cancel(); view.PauseReading(); }
        }
        discovery.InvalidateDiscoverySource();
        settingsController.RefreshSources(); Publish();
    }
    public async Task InitializeAsync(CancellationToken token)
    {
        await Library.InitializeAsync(token);
        await Sources.EnsureReadyAsync(token);
    }
    public async Task StartSourcesAsync(CancellationToken token = default)
    {
        if (stopping || disposed) return;
        try { await Sources.StartAsync(token); }
        catch (OperationCanceledException) { }
        catch (Exception error) { DebugLog.Warn(DebugCategories.Novel, "sources", "start.error", error: error); }
    }
    public Task NavigateAsync(string next, CancellationToken token) => NavigateAsync(next, Session, token);
    private async Task NavigateAsync(string next, NovelBookSession? session, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (stopping) return;
        if (!Navigation.Any(n => n.Route == next)) throw new ArgumentException("Unknown novel route.", nameof(next));
        bool changed = route != next || !ReferenceEquals(Session, session);
        if (route == ReaderRoute && (changed || session?.NeedsReprocessing == true)) await view.SaveAndPauseAsync();
        if (next == ReaderRoute && session is not null)
        {
            try { await session.ReprocessAsync(token); }
            catch (OperationCanceledException) { throw; }
            catch (Exception error) when (ReferenceEquals(session, Session) && route == ReaderRoute)
            {
                DebugLog.Warn(DebugCategories.Novel, "reader", "navigate.reprocess_error", error: error);
                Notify("小说设置已保存，当前正文暂未生效");
            }
        }
        token.ThrowIfCancellationRequested();
        if (changed) CancelPresentation();
        if (!ReferenceEquals(Session, session)) { Session?.Cancel(); Session = session; }
        route = next;
        discovery.PublishBrowseProperties();
        Publish();
        if (route == HomeRoute)
            await EnsureHomeLoadedAsync(token);
        else if (route == DataRoute)
            await EnsureDataLoadedAsync(token);
        else if (route == BookRoute && Session is { Chapters.Count: 0 })
            await Session.LoadMetadataAsync(token);
    }
    public Task SearchAsync(string query, CancellationToken token) => Search.StartAsync(query, token);
    public async Task ReceiveBookAsync(NovelBook book, CancellationToken token)
    {
        await Library.InitializeAsync(token);
        string key = await Rules.IdentityAsync(book, token);
        token.ThrowIfCancellationRequested();
        var entry = Library.Find(book, key) ?? new(Guid.NewGuid().ToString("N"), key, book);
        ReceiveEntry(entry);
    }
    public void ReceiveLibraryEntry(NovelEntry entry) => ReceiveEntry(entry);
    private void ReceiveEntry(NovelEntry entry)
    {
        if (!sessions.TryGetValue(entry.BookId, out var session))
        {
            session = new(Sources, Library, Rules, entry); sessions.Add(entry.BookId, session);
            session.Changed += SessionChanged; session.SelectChapterAsync = view.SelectChapterAsync;
            session.ReportError = Notify;
        }
        if (!ReferenceEquals(Session, session)) { Session?.Cancel(); Session = session; }
    }
    internal Task<NovelChapter[]> FormatChaptersForDisplayAsync(IReadOnlyList<NovelChapter> chapters, CancellationToken token = default) =>
        Session is { } session
            ? session.FormatChaptersForDisplayAsync(chapters, token)
            : Rules.ConvertChapterNamesAsync(chapters, Library.Appearance.ReadingConversion, token);
    internal Task OpenEntryDirectAsync(NovelEntry entry, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        ReceiveEntry(entry);
        return NavigateAsync(BookRoute, Session, token);
    }
    internal async Task StartReadingDirectAsync(CancellationToken token)
    {
        if (Session is not { } session) return;
        await session.ContinueAsync(token);
        token.ThrowIfCancellationRequested();
        if (ReferenceEquals(Session, session) && session.HasContent)
            await NavigateAsync(ReaderRoute, session, token);
    }
    internal Task OpenReaderDirectAsync(CancellationToken token) => NavigateAsync(ReaderRoute, Session, token);
    public async Task OpenBookAsync(NovelBook book, CancellationToken token = default)
    {
        await ReceiveBookAsync(book, token);
        Request(BookRoute);
    }
    public async Task StartReadingAsync(CancellationToken token = default)
    {
        if (Session is not { } session) return;
        await session.ContinueAsync(token);
        token.ThrowIfCancellationRequested();
        if (ReferenceEquals(Session, session) && session.HasContent) Request(ReaderRoute);
    }
    internal async Task ReprocessCurrentAsync(CancellationToken token)
    {
        if (Session is not { NeedsReprocessing: true } session) return;
        await view.SaveAndPauseAsync();
        token.ThrowIfCancellationRequested();
        if (ReferenceEquals(Session, session)) await session.ReprocessAsync(token);
    }
    private void SessionChanged(object? sender, EventArgs e) { if (ReferenceEquals(sender, Session)) Publish(); }
    internal void Request(string next)
    {
        if (NavigationRequested is { } handler) handler(this, new(next));
        else _ = NavigateStandaloneAsync(next);
    }
    private async Task NavigateStandaloneAsync(string next)
    {
        if (stopping || disposed) return;
        try { await work.Run(async ct => { await NavigateAsync(next, ct); return true; }); }
        catch (OperationCanceledException) { }
        catch (Exception error) { Notify(error is StorageException ? "小说数据保存失败，原记录已保留" : "小说操作失败，请重试"); }
    }
    public string CaptureNavigationLocation()
    {
        if (route is BookRoute or ReaderRoute && Session is not null)
            return route + ":" + Session.Entry.BookId;
        if (route == DataRoute && ExploreSource is { } source && DataSections.Contains(ActiveNovelData))
            return $"{DataRoute}:{source.InstallationId}:{ActiveNovelData.Key}";
        return route;
    }
    public async Task RestoreNavigationAsync(string location, CancellationToken token)
    {
        if (location.StartsWith(DataRoute + ":", StringComparison.Ordinal))
        {
            string rest = location[(DataRoute.Length + 1)..];
            int split = rest.IndexOf(':');
            string key = rest;
            if (split > 0)
            {
                string sourceId = rest[..split];
                key = rest[(split + 1)..];
                await Sources.EnsureReadyAsync(token);
                var restoredSource = Sources.Sources.FirstOrDefault(s => string.Equals(s.InstallationId, sourceId, StringComparison.Ordinal))
                    ?? throw new ArgumentException("Retired novel source location.");
                SelectExploreSource(restoredSource, resetScroll: false);
            }
            if (!discovery.HasLoadedKindsFor(ExploreSource))
                await discovery.LoadHomeKindsAsync(token);
            var target = DataSections.FirstOrDefault(d => string.Equals(d.Key, key, StringComparison.Ordinal));
            if (target is not null && !ReferenceEquals(ActiveNovelData, target))
            {
                discovery.RetireDataRequest();
                discovery.ActiveNovelData = target;
                discovery.PublishBrowseProperties();
            }
            await NavigateAsync(DataRoute, token);
            return;
        }
        int separator = location.IndexOf(':');
        if (separator >= 0)
        {
            if (!sessions.TryGetValue(location[(separator + 1)..], out var session)) throw new ArgumentException("Retired book location.");
            await NavigateAsync(location[..separator], session, token);
        }
        else await NavigateAsync(location, token);
    }
    public void RetainNavigationLocations(IReadOnlySet<string> locations)
    {
        foreach (var pair in sessions.Where(p => !ReferenceEquals(p.Value, Session) &&
            !locations.Contains(BookRoute + ":" + p.Key) && !locations.Contains(ReaderRoute + ":" + p.Key)).ToArray())
        {
            pair.Value.Changed -= SessionChanged;
            sessions.Remove(pair.Key);
            var retiring = pair.Value.RetireAsync();
            retiringSessions.Add(retiring);
            _ = ObserveRetire(retiring);
        }
        async Task ObserveRetire(Task task)
        {
            try { await task; }
            catch (OperationCanceledException) { }
            catch (Exception error) { DebugLog.Warn(DebugCategories.Novel, "session", "retire.error", error: error); }
            finally { retiringSessions.Remove(task); }
        }
    }
    internal void CancelPresentation()
    {
        if (disposed) return;
        var old = presentation; presentation = new(); old.Cancel(); old.Dispose();
        view.PauseReading();
    }
    internal Task ImportSourcesAsync(FrameworkElement owner, CancellationToken token) => settingsController.ImportAsync(owner, token);
    public void RunUi(Func<Task> action) => RunUi(_ => action());
    public void RunUi(Func<CancellationToken, Task> action) => _ = RunVisibleAsync(action);
    private async Task RunVisibleAsync(Func<CancellationToken, Task> action)
    {
        if (stopping || disposed) return;
        try { await work.Run(async ct => { await action(ct); return true; }, presentation.Token); }
        catch (OperationCanceledException) { }
        catch (Exception error) { Notify(error is StorageException ? "小说数据保存失败，原记录已保留" : "小说操作失败，请重试"); }
    }
    public void Notify(string text)
    {
        Notice = text;
        if (DesktopVisual.IsVisible(settings)) settings.PostNotice(text); else view.PostNotice(text);
        RaisePropertyChanged(nameof(Notice));
    }
    private void Publish()
    {
        bool routeChanged = publishedRoute != route;
        bool immersiveChanged = publishedImmersive != IsImmersive;
        publishedRoute = route;
        publishedImmersive = IsImmersive;
        if (routeChanged) RaisePropertyChanged(nameof(Route));
        if (immersiveChanged) RaisePropertyChanged(nameof(IsImmersive));
        view.Present();
    }
    public string OperationErrorText(Exception error) => "小说内容暂时无法加载";
    public async Task LeaveNavigationAsync()
    {
        CancelPresentation(); Search.Cancel(); Session?.Cancel();
        await view.SaveAndPauseAsync();
    }
    public Task PrepareShutdownAsync() => preparation ??= PrepareCoreAsync();
    private async Task PrepareCoreAsync()
    {
        stopping = true; CancelPresentation(); discovery.PrepareShutdown(); settings.Cancel();
        Exception? failure = null;
        try { await view.SaveAndPauseAsync(); }
        catch (Exception error) { failure ??= error; }
        foreach (var session in sessions.Values) session.Cancel();
        try
        {
            await Task.WhenAll(work.PauseAsync(), discovery.DrainDiscoveryAsync(), Search.PrepareShutdownAsync(), Rules.PrepareShutdownAsync(),
                Task.WhenAll(sessions.Values.Select(s => s.PrepareShutdownAsync()).Concat(retiringSessions.ToArray())),
                settings.DrainAsync(), view.DrainSavesAsync(), view.DrainImagesAsync(), Sources.PrepareShutdownAsync());
        }
        catch (Exception error) { failure ??= error; }
        finally { await Library.PrepareShutdownAsync(); }
        if (failure is not null) throw failure;
    }

    public Task AbortAsync() => DisposeAsync().AsTask();
    public ValueTask DisposeAsync()
    {
        if (disposal is null || disposal.IsFaulted || disposal.IsCanceled) disposal = DisposeCoreAsync();
        return new(disposal);
    }
    private async Task DisposeCoreAsync()
    {
        try { await PrepareShutdownAsync(); }
        catch (Exception error) { DebugLog.Warn(DebugCategories.Novel, "lifecycle", "shutdown.error", error: error); }
        // A save error is not a release error. Conversely, a failed image lease
        // release must not authorize deleting a still-owned data root.
        await Task.WhenAll(view.DrainImagesAsync(), Rules.DisposeAsync().AsTask());
        disposed = true; presentation.Cancel(); presentation.Dispose(); view.Dispose(); settings.Dispose();
        foreach (var session in sessions.Values) session.Changed -= SessionChanged;
        sessions.Clear();
        Sources.Changed -= SourcesChanged; Sources.ApplyFailed -= SourceApplyFailed; Library.Changed -= LibraryChanged;
    }
    public async Task<JsonObject> ExportTransferJsonAsync(CancellationToken ct = default)
    {
        await Library.InitializeAsync(ct);
        return new JsonObject { ["reading"] = Library.ExportReadingTransferJson(), ["rules"] = Library.ExportRulesTransferJson(), ["sources"] = await Sources.ExportSourcesTransferJsonAsync(ct), ["cookies"] = await Sources.ExportCookiesTransferJsonAsync(ct) };
    }
    public async Task ImportTransferJsonAsync(JsonElement block, CancellationToken ct = default)
    {
        if (TryGetObject(block, "reading", out var reading)) await Library.ImportReadingTransferJsonAsync(reading, ct);
        if (TryGetArray(block, "rules", out var rules)) await Library.ImportRulesTransferJsonAsync(rules, ct);
        if (TryGetArray(block, "sources", out var sources)) await Sources.ImportSourcesTransferJsonAsync(sources, ct);
        if (TryGetArray(block, "cookies", out var cookies)) await Sources.ImportCookiesTransferJsonAsync(cookies, ct);
    }

}
