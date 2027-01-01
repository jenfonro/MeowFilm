using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Channels;
using MeowFilm.Core;
using System.Collections.ObjectModel;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using MeowFilm.Desktop;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

public sealed partial class NovelCapability : IDesktopModule, IDesktopStartupParticipant, IDesktopNavigationSource, IDesktopNavigationRetention, IDesktopImmersiveSource, IDesktopSidebarSource, IDebugModuleAdapterSource
{
    public const string HomeRoute = "novel-home", DataRoute = "novel-data", ReaderRoute = "novel-reader";
    private readonly NovelDiscoveryController discovery;
    private readonly IStorageDatabase searchDatabase;
    private readonly IStorageDatabase personalDataDatabase;
    private bool applyingReaderSettings;
    internal NovelDiscoveryController Discovery => discovery;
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
    public Action<DesktopWindow>? RegisterTrustedWindow { get; set; }
    internal CancellationToken PresentationToken => presentation.Token;
    private bool stopping, disposed, publishedImmersive, publishedImmersiveDark;
    private Task? preparation, disposal;
    private string route = HomeRoute, publishedRoute = HomeRoute;
    public NovelCapability(IRuntimeClient runtime, IStorageDatabase store, IStorageDatabase cacheStorage, string? tempRoot = null)
    {
        personalDataDatabase = store;
        Sources = new NovelSourceService(runtime, store);
        (runtime as IRuntimeRecovery)?.RegisterRecoveryScope(Sources);
        Library = new NovelLibrary(store, cacheStorage);
        searchDatabase = cacheStorage;
        Rules = new NovelRuleProgram(runtime);
        Navigation = [new(HomeRoute, "小说", "\uE8F1", ShowInSidebar: false)
            { IconData = "M12,5 C9,3 6,3 3,4 L3,19 C6,18 9,18 12,20 C15,18 18,18 21,19 L21,4 C18,3 15,3 12,5 L12,20" },
            new(DataRoute, "栏目详情", "\uE8F1", ShowInSidebar: false),
            new(ReaderRoute, "阅读", "\uE8F1", ShowInSidebar: false)];
        discovery = new(this);
        view = new(this); settings = new(this); debugAdapter = new(this);
        Library.Changed += LibraryChanged; Sources.Changed += SourcesChanged; Sources.ApplyFailed += SourceApplyFailed;
        Sources.InteractAsync = (request, token) =>
        {
            Task<object?> ShowAsync()
            {
                token.ThrowIfCancellationRequested();
                if (route == ReaderRoute || view.IsReaderPoppedOut) view.PauseReading();
                FrameworkElement owner = DesktopVisual.IsVisible(settings) ? settings :
                    view.ActiveInteractionOwner is { } readerOwner ? readerOwner :
                    SearchWebOwner is { } searchOwner && DesktopVisual.IsVisible(searchOwner) ? searchOwner : throw new OperationCanceledException(token);
                return NovelWebInteraction.ShowAsync(owner, Rules, request, token, tempRoot);
            }

            if (view.DispatcherQueue.HasThreadAccess) return ShowAsync();
            var completion = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
            if (!view.DispatcherQueue.TryEnqueue(async () =>
            {
                try { completion.SetResult(await ShowAsync()); }
                catch (Exception error) { completion.SetException(error); }
            })) throw new InvalidOperationException("OWNER_QUEUE_CLOSED");
            return completion.Task;
        };
    }
    public string Id => "novel";
    public string Title => "小说";
    public string Version => "0.1.0";
    public ObservableCollection<NavigationItem> Navigation { get; }
    public FrameworkElement View => view;
    public FrameworkElement SidebarView => view.SidebarView;
    public FrameworkElement SettingsView => settings;
    public FrameworkElement? PlayerView => null;
    public bool IsImmersive => false;
    public bool IsImmersiveDark => IsImmersive && NovelTextStyle.IsDark(Library.ReadingAppearance);
    public IReadOnlyList<FrameworkElement> ImmersiveCaptionRegions => view.CaptionInteractiveRegions;
    public string Route => route;
    public string Notice { get; private set; } = "";
    public NovelSourceService Sources { get; }
    public NovelLibrary Library { get; }
    public NovelRuleProgram Rules { get; }
    private readonly Dictionary<string, NovelSearch> searchSessions = new(StringComparer.Ordinal);
    private readonly HashSet<NovelSearch> retiredSearchSessions = [];
    public NovelBookSession? Session { get; private set; }
    public event PropertyChangedEventHandler? PropertyChanged;
    public event EventHandler<DesktopNavigationRequestEventArgs>? NavigationRequested;
    public event EventHandler? SettingsRequested;
    internal void RequestSettings() => SettingsRequested?.Invoke(this, EventArgs.Empty);
    internal void RaisePropertyChanged(string propertyName) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
    private void LibraryChanged(object? sender, EventArgs e)
    {
        void Apply()
        {
            if (e is not NovelLibraryChangeEventArgs change || change.Rules || change.Appearance)
                settings.RefreshRulesIfVisible();
            Publish();
            RefreshReaderSettings();
        }
        if (view.DispatcherQueue.HasThreadAccess) Apply();
        else _ = view.DispatcherQueue.TryEnqueue(Apply);
    }
    internal void RefreshReaderSettings()
    {
        if (!IsStopping && !applyingReaderSettings &&
            ((DesktopVisual.IsVisible(view) && Route == NovelCapability.ReaderRoute) || view.IsReaderPoppedOut) &&
            Session is { NeedsReprocessing: true, Loading: false })
            RunUi(ApplyReaderSettingsAsync);
    }

    private async Task ApplyReaderSettingsAsync(CancellationToken token)
    {
        if (applyingReaderSettings) return;
        applyingReaderSettings = true;
        try
        {
            while (((DesktopVisual.IsVisible(view) && Route == NovelCapability.ReaderRoute) || view.IsReaderPoppedOut) &&
                   Session is { NeedsReprocessing: true, Loading: false })
            {
                token.ThrowIfCancellationRequested();
                await ReprocessCurrentAsync(token);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.Novel, "reader", "settings.reprocess_error", error: error);
            if (!IsStopping) Notify("小说设置已保存，当前正文暂未生效");
        }
        finally { applyingReaderSettings = false; }
    }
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
        RebindSearchSessions();
        if (e is NovelSourceProjectionChange change)
        {
            foreach (var session in sessions.Values) session.InvalidateSources(change.Retired);
            if (Session is { } book && change.Retired.Contains(book.Book.InstallationId) &&
                !Sources.Sources.Any(source => source.InstallationId == book.Book.InstallationId && source.Enabled))
            { book.Cancel(); view.PauseReading(); }
        }
        discovery.InvalidateDiscoverySource();
        settings.RefreshSourcesIfVisible(); Publish();
    }
    public Task PrepareStartupAsync(CancellationToken token = default) => InitializeAsync(token);

    Task IDesktopModule.SearchAsync(string query, CancellationToken cancellationToken) =>
        throw new NotSupportedException("Novel search requires IDesktopSearchPage via AcquireSearchAsync.");

    public async Task InitializeAsync(CancellationToken token)
    {
        await NativeSearchCache.Novel.OpenAsync(searchDatabase, token);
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
        if (route == ReaderRoute && (changed || session?.NeedsReprocessing == true))
        {
            if (view.IsReaderPoppedOut && next != ReaderRoute) await view.SavePositionOnlyAsync();
            else await view.SaveAndPauseAsync();
        }
        token.ThrowIfCancellationRequested();
        if (changed && !(view.IsReaderPoppedOut && next != ReaderRoute)) CancelPresentation();
        if (!ReferenceEquals(Session, session)) { Session?.Cancel(); Session = session; }
        route = next;
        discovery.PublishBrowseProperties();
        Publish();
        if (route == HomeRoute)
            discovery.BeginHomeLoad();
        else if (route == DataRoute)
            discovery.BeginDataLoad();
        else if (route == ReaderRoute && Session is { } activeSession)
        {
            if (activeSession.Chapters.Count == 0 && !activeSession.Loading)
                BeginInitialOpen(activeSession);
            else if (activeSession.NeedsReprocessing && !activeSession.Loading)
                RefreshReaderSettings();
        }
    }

    internal void BeginInitialOpen(NovelBookSession initial)
    {
        var request = initial.OpenRequest;
        var task = initial.InitialOpenAsync(
            request,
            Library.Appearance.AutoSwitchSource,
            Library.Appearance.AutoSwitchConcurrency,
            ct => StreamFallbackCandidatesAsync(request, ct),
            presentation.Token);
        _ = ObserveInitialOpenAsync(initial, task, presentation.Token);
    }

    private async Task ObserveInitialOpenAsync(NovelBookSession initial, Task task, CancellationToken token)
    {
        try
        {
            await task;
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested || stopping || disposed) { }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (!stopping && !disposed && ReferenceEquals(Session, initial) && route == ReaderRoute)
                Notify(FormatReaderError(error));
        }
    }

    internal static string FormatReaderError(Exception error)
    {
        Exception cause = error is NovelSourceCallException { InnerException: { } inner } ? inner : error;
        string? code = cause switch { BridgeException bridge => bridge.Code, InvalidDataException data => data.Message, _ => null };
        string text = code switch
        {
            "TIMEOUT" => "书源请求超时",
            "NETWORK_ERROR" => "网络连接失败",
            "HTTP_ERROR" => "书源 HTTP 请求失败",
            "WEB_INTERACTION_REQUIRED" => "书源需要网页交互",
            "INVALID_RESPONSE" => "书源返回内容无效",
            "UNSUPPORTED_RULE" => "书源规则不受支持",
            "UNSUPPORTED_ACTION" => "书源操作不受支持",
            "UNSUPPORTED_PROTOCOL" => "书源协议不受支持",
            "SOURCE_DISABLED" => "书源已停用",
            "SOURCE_NOT_FOUND" => "书源或书籍不存在",
            "STALE_SOURCE" => "书源已变更，请重新尝试",
            "LIMIT" => "书源请求达到限制",
            "SOURCE_FAILURE" => "书源请求失败",
            "EMPTY_TOC" => "未找到目录",
            "EMPTY_CONTENT" => "章节正文为空",
            null => "小说内容暂时无法加载",
            _ => "书源请求失败"
        };
        return code is null ? text : $"{text}（{code}）";
    }

    private async IAsyncEnumerable<IReadOnlyList<NovelBook>> StreamFallbackCandidatesAsync(
        NovelOpenRequest request,
        [EnumeratorCancellation] CancellationToken ct)
    {
        HashSet<string> evaluated = new([request.PrimaryBook.SourceIdentity], StringComparer.Ordinal);
        HashSet<string> yielded = new([request.PrimaryBook.SourceIdentity], StringComparer.Ordinal);
        using var searchCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var channel = Channel.CreateUnbounded<int>();
        using var consumer = await AcquireSearchAsync(request.CleanTitle, ct);
        void OnChanged(object? sender, EventArgs args) => channel.Writer.TryWrite(1);
        consumer.Changed += OnChanged;
        channel.Writer.TryWrite(1);
        consumer.SetActive(true);
        Task searchTask = RunSearchAsync();
        async Task RunSearchAsync()
        {
            try
            {
                await consumer.StartAsync(searchCts.Token);
            }
            catch (OperationCanceledException) { }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.Novel, "reader", "fallback_search.error", error: error);
            }
            finally
            {
                channel.Writer.TryComplete();
            }
        }
        try
        {
            await foreach (var _ in channel.Reader.ReadAllAsync(ct))
            {
                var newlyArrived = consumer.Snapshot.Candidates.Where(b => evaluated.Add(b.SourceIdentity)).ToArray();
                if (newlyArrived.Length == 0) continue;
                var accepted = await CacheCandidateEvidenceAsync(request.PrimaryBook, newlyArrived, ct);
                var fresh = accepted.Where(b => yielded.Add(b.SourceIdentity)).ToArray();
                if (fresh.Length > 0)
                    yield return fresh;
            }
        }
        finally
        {
            consumer.Changed -= OnChanged;
            searchCts.Cancel();
            consumer.SetActive(false);
            consumer.Dispose();
            try { await searchTask; }
            catch (Exception) { }
        }
    }
    public async Task<NovelSearchConsumer> AcquireSearchAsync(string title, CancellationToken token = default)
    {
        await Library.InitializeAsync(token);
        string trimmed = title.Trim();
        string cleaned = Library.SearchCleanRules.Any(rule => rule.Enabled)
            ? (await Rules.CleanSearchAsync(trimmed, Library.SearchCleanRules, token)).Trim()
            : trimmed;
        string query = cleaned.Length > 0 ? cleaned : trimmed;
        var sourceSnapshot = Sources.Sources.Where(source => source.CanSearch)
            .OrderBy(source => source.Order).ToArray();
        if (!searchSessions.TryGetValue(query, out var search))
        {
            search = new NovelSearch(Sources, Rules, query, sourceSnapshot, RefreshSearchAsync, Library.Appearance.SearchConcurrency,
                searchDatabase, Library.SearchCleanRules);
            RegisterSearch(query, search);
            searchSessions.Add(query, search);
        }
        else if (!search.HasSameSources(sourceSnapshot, Library.SearchCleanRules))
        {
            var replacement = new NovelSearch(Sources, Rules, query, sourceSnapshot, RefreshSearchAsync, Library.Appearance.SearchConcurrency,
                searchDatabase, Library.SearchCleanRules);
            RegisterSearch(query, replacement);
            searchSessions[query] = replacement;
            foreach (var holder in search.Holders) holder.Rebind(replacement);
            RetireSearch(search);
            search = replacement;
        }
        return new NovelSearchConsumer(search);
    }

    private async Task RefreshSearchAsync(NovelSearchConsumer consumer, CancellationToken token)
    {
        var current = consumer.Session;
        if (current.HasPendingBatch)
        {
            await current.WaitForBatchAsync(token);
            return;
        }
        var replacement = new NovelSearch(Sources, Rules, current.Query, current.Sources, RefreshSearchAsync, Library.Appearance.SearchConcurrency,
            searchDatabase, Library.SearchCleanRules, refresh: true);
        RegisterSearch(current.Query, replacement);
        if (searchSessions.TryGetValue(current.Query, out var owner) && ReferenceEquals(owner, current))
            searchSessions[current.Query] = replacement;
        foreach (var holder in current.Holders) holder.Rebind(replacement);
        RetireSearch(current);
        await consumer.StartAsync(token);
    }

    private void RegisterSearch(string query, NovelSearch search) => search.Drained += (_, _) =>
    {
        if (search.HolderCount == 0 && searchSessions.TryGetValue(query, out var current) && ReferenceEquals(current, search))
            searchSessions.Remove(query);
    };

    private void RetireSearch(NovelSearch search)
    {
        retiredSearchSessions.Add(search);
        search.Drained += (_, _) => retiredSearchSessions.Remove(search);
        search.Retire();
    }

    private void RebindSearchSessions()
    {
        var sourceSnapshot = Sources.Sources.Where(source => source.CanSearch)
            .OrderBy(source => source.Order).ToArray();
        foreach (var (query, current) in searchSessions.ToArray())
        {
            if (current.HasSameSources(sourceSnapshot, Library.SearchCleanRules)) continue;
            var replacement = new NovelSearch(Sources, Rules, query, sourceSnapshot, RefreshSearchAsync, Library.Appearance.SearchConcurrency,
                searchDatabase, Library.SearchCleanRules);
            RegisterSearch(query, replacement);
            searchSessions[query] = replacement;
            foreach (var holder in current.Holders) holder.Rebind(replacement);
            RetireSearch(current);
            if (replacement.HolderCount == 0) searchSessions.Remove(query);
        }
    }

    public Task ReceiveBookAsync(NovelBook book, CancellationToken token) =>
        ReceiveBookAsync(new NovelOpenRequest(book, [], book.Name), token);
    public async Task ReceiveBookAsync(NovelOpenRequest request, CancellationToken token)
    {
        await Library.InitializeAsync(token);
        var book = request.PrimaryBook;
        string key = await Rules.IdentityAsync(book, token);
        token.ThrowIfCancellationRequested();
        var entry = Library.Find(book, key);
        bool hasHistory = entry is { ReadAt: not null } || entry?.Anchor is not null;
        if (entry is null) entry = new NovelEntry(Guid.NewGuid().ToString("N"), key, book);
        else if (!hasHistory) entry = entry with { Book = book, IdentityKey = key };
        var cached = await Library.ReadCandidateCacheAsync(entry.IdentityKey, Sources.Sources, token, entry.Book.InstallationId);
        IReadOnlyList<NovelBook> frozen = cached;
        if (request.FrozenCandidatesSnapshot.Count > 0)
        {
            var cachedIds = cached.Select(c => c.SourceIdentity).ToHashSet(StringComparer.Ordinal);
            bool hasNewCandidates = request.FrozenCandidatesSnapshot.Any(c =>
                c.SourceIdentity != entry.Book.SourceIdentity && !cachedIds.Contains(c.SourceIdentity))
                || (book.SourceIdentity != entry.Book.SourceIdentity && !cachedIds.Contains(book.SourceIdentity));
            if (hasNewCandidates)
                frozen = await CacheCandidateEvidenceAsync(entry.Book, cached.Concat(request.FrozenCandidatesSnapshot).Append(book), token);
        }
        ReceiveEntry(entry, request with { PrimaryBook = entry.Book, FrozenCandidatesSnapshot = frozen });
    }
    private async Task<IReadOnlyList<NovelBook>> CacheCandidateEvidenceAsync(NovelBook target, IEnumerable<NovelBook> candidates, CancellationToken token)
    {
        var available = Sources.Sources.Where(source => source.CanSearch).ToDictionary(source => source.InstallationId, StringComparer.Ordinal);
        var unique = candidates.Where(book => available.TryGetValue(book.InstallationId, out var source) && source.Revision == book.Revision)
            .Concat(Sources.Sources.Where(source => source.InstallationId == target.InstallationId && source.Enabled &&
                source.Revision == target.Revision).Select(_ => target)).DistinctBy(book => book.SourceIdentity).ToArray();
        if (!unique.Any(book => book.SourceIdentity != target.SourceIdentity))
            return unique;
        var matches = await Rules.SourceCandidatesAsync(unique, target, token);
        var acceptedKeys = matches.Candidates.Where(candidate => candidate.SameBook && !candidate.NeedsConfirmation)
            .Select(candidate => candidate.InstallationId + "\n" + candidate.BookUrl).ToHashSet(StringComparer.Ordinal);
        var sourceOrder = available.ToDictionary(pair => pair.Key, pair => pair.Value.Order, StringComparer.Ordinal);
        if (Sources.Sources.FirstOrDefault(source => source.InstallationId == target.InstallationId && source.Enabled) is { } primary)
            sourceOrder.TryAdd(primary.InstallationId, primary.Order);
        var accepted = unique.Where(book => acceptedKeys.Contains(book.SourceIdentity) && sourceOrder.ContainsKey(book.InstallationId))
            .OrderBy(book => sourceOrder[book.InstallationId]).ToArray();
        return await Library.SaveCandidateCacheAsync(matches.TargetKey, accepted, Sources.Sources, token, target.InstallationId);
    }

    public async Task ReceiveLibraryEntryAsync(NovelEntry entry, CancellationToken token = default)
    {
        await Library.InitializeAsync(token);
        var canonical = await Library.ReadEntryAsync(entry, token);
        var cached = await Library.ReadCandidateCacheAsync(canonical.IdentityKey, Sources.Sources, token, canonical.Book.InstallationId);
        ReceiveEntry(canonical, new(canonical.Book, cached, canonical.Book.Name));
    }
    private void ReceiveEntry(NovelEntry entry, NovelOpenRequest request)
    {
        if (!sessions.TryGetValue(entry.BookId, out var session))
        {
            session = new(Sources, Library, Rules, entry); sessions.Add(entry.BookId, session);
            session.Changed += SessionChanged; session.SelectChapterAsync = view.SelectChapterAsync;
            session.ReportError = Notify;
            session.StreamCandidatesAsync = (targetBook, ct) => StreamFallbackCandidatesAsync(
                new NovelOpenRequest(targetBook, session.OpenRequest.FrozenCandidatesSnapshot, targetBook.Name), ct);
        }
        session.SetOpenTarget(entry, request);
        if (!ReferenceEquals(Session, session)) { Session?.Cancel(); Session = session; }
    }
    internal Task<NovelChapter[]> FormatChaptersForDisplayAsync(IReadOnlyList<NovelChapter> chapters, CancellationToken token = default) =>
        Session is { } session
            ? session.FormatChaptersForDisplayAsync(chapters, token)
            : Rules.ConvertChapterNamesAsync(chapters, Library.Appearance.ReadingConversion, token);
    internal async Task OpenEntryDirectAsync(NovelEntry entry, CancellationToken token)
    {
        await ReceiveLibraryEntryAsync(entry, token);
        await NavigateAsync(ReaderRoute, Session, token);
        if (Session is { Loading: true } session)
        {
            try { await session.CurrentWork.WaitAsync(token); }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
            catch (Exception) { /* Non-cancel failure is already captured on session.LoadError and reported by ObserveInitialOpenAsync; allow debug destination commit to inspect reader failure state. */ }
        }
    }
    internal async Task StartReadingDirectAsync(CancellationToken token)
    {
        if (Session is not { } session) return;
        await session.ContinueAsync(token);
        token.ThrowIfCancellationRequested();
        if (ReferenceEquals(Session, session) && session.HasContent)
            await NavigateAsync(ReaderRoute, session, token);
    }
    internal async Task OpenReaderDirectAsync(CancellationToken token)
    {
        await NavigateAsync(ReaderRoute, Session, token);
        if (Session is { Loading: true } session)
        {
            try { await session.CurrentWork.WaitAsync(token); }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
            catch (Exception) { /* Non-cancel failure is already captured on session.LoadError and reported by ObserveInitialOpenAsync; allow debug destination commit to inspect reader failure state. */ }
        }
    }
    public async Task OpenBookAsync(NovelBook book, CancellationToken token = default)
    {
        await ReceiveBookAsync(book, token);
        Request(ReaderRoute);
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
    internal void RequestShowReaderInMainWindow()
    {
        if (Session is not null)
        {
            if (NavigationRequested is { } handler) handler(this, new(ReaderRoute, activateModule: true));
            else _ = NavigateStandaloneAsync(ReaderRoute);
        }
    }
    internal void RequestBack()
    {
        if (NavigationRequested is not null) NavigationRequested.Invoke(this, DesktopNavigationRequestEventArgs.Back(HomeRoute));
        else _ = NavigateStandaloneAsync(HomeRoute);
    }
    internal void Request(string next)
    {
        if (NavigationRequested is { } handler) handler(this, new(next));
        else _ = NavigateStandaloneAsync(next);
    }
    internal async Task NavigateStandaloneAsync(string next)
    {
        if (stopping || disposed) return;
        try { await work.Run(async ct => { await NavigateAsync(next, ct); return true; }); }
        catch (OperationCanceledException) { }
        catch (Exception error) { Notify(error is StorageException ? "小说数据保存失败，原记录已保留" : FormatReaderError(error)); }
    }
    public string CaptureNavigationLocation()
    {
        if (route == ReaderRoute && Session is not null)
            return route + ":" + Session.Entry.BookId;
        if (route == DataRoute && discovery.ExploreSource is { } source && discovery.DataSections.Contains(discovery.ActiveNovelData))
            return $"{DataRoute}:{source.InstallationId}:{discovery.ActiveNovelData.Key}";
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
                discovery.SelectExploreSource(restoredSource, resetScroll: false);
            }
            if (discovery.HasLoadedKindsFor(discovery.ExploreSource))
            {
                var target = discovery.DataSections.FirstOrDefault(d => string.Equals(d.Key, key, StringComparison.Ordinal));
                if (target is not null && !ReferenceEquals(discovery.ActiveNovelData, target))
                {
                    discovery.RetireDataRequest();
                    discovery.ActiveNovelData = target;
                    discovery.PublishBrowseProperties();
                }
            }
            else
            {
                discovery.SetPendingRestoreSectionKey(key);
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
            !locations.Contains(ReaderRoute + ":" + p.Key)).ToArray())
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
    internal Task ImportSourcesAsync(FrameworkElement owner, CancellationToken token) => settings.ImportFromAsync(owner, token);
    public void RunUi(Func<Task> action) => RunUi(_ => action());
    public void RunUi(Func<CancellationToken, Task> action) => _ = RunVisibleAsync(action);
    private async Task RunVisibleAsync(Func<CancellationToken, Task> action)
    {
        if (stopping || disposed) return;
        try { await work.Run(async ct => { await action(ct); return true; }, presentation.Token); }
        catch (OperationCanceledException) { }
        catch (Exception error) { Notify(error is StorageException ? "小说数据保存失败，原记录已保留" : FormatReaderError(error)); }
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
        bool immersiveDarkChanged = publishedImmersiveDark != IsImmersiveDark;
        publishedRoute = route;
        publishedImmersive = IsImmersive;
        publishedImmersiveDark = IsImmersiveDark;
        if (routeChanged) RaisePropertyChanged(nameof(Route));
        if (immersiveChanged) RaisePropertyChanged(nameof(IsImmersive));
        if (immersiveDarkChanged) RaisePropertyChanged(nameof(IsImmersiveDark));
        view.Present();
    }
    public string OperationErrorText(Exception error) => error is StorageException ? "小说数据保存失败，原记录已保留" : FormatReaderError(error);
    public async Task LeaveNavigationAsync()
    {
        if (view.IsReaderPoppedOut)
        {
            await view.SavePositionOnlyAsync();
            return;
        }
        CancelPresentation(); Session?.Cancel();
        await view.SaveAndPauseAsync();
    }
    public Task PrepareShutdownAsync() => preparation ??= PrepareCoreAsync();
    private async Task PrepareCoreAsync()
    {
        foreach (var s in searchSessions.Values) s.Retire();
        stopping = true; CancelPresentation(); discovery.PrepareShutdown(); settings.Cancel();
        Exception? failure = null;
        try { await view.SaveAndPauseAsync(); }
        catch (Exception error) { failure ??= error; }
        foreach (var session in sessions.Values) session.Cancel();
        try
        {
            await Task.WhenAll(work.PauseAsync(), discovery.DrainDiscoveryAsync(), Task.WhenAll(searchSessions.Values.Concat(retiredSearchSessions).Distinct().Select(s => s.PrepareShutdownAsync())), Rules.PrepareShutdownAsync(),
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
    public Task<JsonObject> ExportPersonalDataTransferJsonAsync(CancellationToken ct = default) =>
        new NovelPersonalDataTransfer(personalDataDatabase).ExportAsync(ct);

    public Task<SettingsTransferReceipt> ImportPersonalDataTransferJsonAsync(JsonElement block, CancellationToken ct = default) =>
        new NovelPersonalDataTransfer(personalDataDatabase).ImportAsync(block, ct);

    public Task RefreshPersonalDataAfterImportAsync(CancellationToken ct = default) => Library.ReloadAfterSyncAsync(ct);

    public async Task<SettingsTransferReceipt> ImportTransferJsonAsync(JsonElement block, CancellationToken ct = default)
    {
        var receipt = new SettingsTransferReceipt();
        await ImportAsync("reading", JsonValueKind.Object, Library.ImportReadingTransferJsonAsync);
        await ImportAsync("rules", JsonValueKind.Array, Library.ImportRulesTransferJsonAsync);
        await ImportAsync("sources", JsonValueKind.Array, Sources.ImportSourcesTransferJsonAsync);
        await ImportAsync("cookies", JsonValueKind.Array, Sources.ImportCookiesTransferJsonAsync);
        return receipt;

        async Task ImportAsync(string group, JsonValueKind kind,
            Func<JsonElement, CancellationToken, Task<SettingsTransferGroupResult>> import)
        {
            if (!block.TryGetProperty(group, out var value)) return;
            receipt.Add(value.ValueKind == kind
                ? await import(value, ct)
                : new SettingsTransferGroupResult("novel", group).AddUnadopted("INVALID_GROUP"));
        }
    }

}
