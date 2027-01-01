using System.IO;
using System.Threading.Channels;
using System.Text.Json;
using System.Security.Cryptography;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Capabilities;

internal sealed class NovelSourceCallException(Exception cause) : Exception(cause.Message, cause) { }

public sealed record NovelStreamChapter(
    int Index,
    NovelChapter? Chapter,
    string Title,
    IReadOnlyList<NovelBlock> Blocks,
    string ImageStyle,
    string InstallationId,
    long Revision,
    string RawTitle = "",
    NovelBlock[]? RawBlocks = null,
    long? RulesRevision = null,
    string? Conversion = null,
    bool Processed = true,
    string BookUrl = "");

/// <summary>One retained native book identity. Source switching commits only after matching and content succeed.</summary>
public sealed partial class NovelBookSession(NovelSourceService sources, NovelLibrary library, NovelRuleProgram rules, NovelEntry entry)
{
    internal Func<NovelBook, CancellationToken, IAsyncEnumerable<IReadOnlyList<NovelBook>>>? StreamCandidatesAsync { get; set; }
    private sealed record PaidContext(NovelBook Book, NovelChapter Chapter, string OriginalChapterUrl, string InstallationId, long Revision)
    {
        internal bool MatchesChapterUrl(string chapterUrl) =>
            chapterUrl == Chapter.ChapterUrl || chapterUrl == OriginalChapterUrl;
    }
    private sealed record RawContentState(string Title, NovelBlock[] Blocks, string ImageStyle, long? RulesRevision, string? Conversion);
    private sealed record PendingAutoSwitchedNext(int LogicalIndex, AutoSwitchPreparation Preparation);
    private sealed record ContentResult(string Title, NovelBlock[] Blocks, string ImageStyle, NovelBook Book, NovelChapter Chapter,
        string RequestedChapterUrl, string RawTitle, NovelBlock[] RawBlocks, long? RulesRevision, string? Conversion, bool Processed);

    private readonly NovelOperationLifetime work = new();
    private readonly SemaphoreSlim progressSerial = new(1, 1);
    private readonly object prefetchGate = new();
    private CancellationTokenSource? request;
    private CancellationTokenSource? prefetchCts;
    private readonly Dictionary<int, ContentResult> cachedChapters = [];
    private readonly Dictionary<int, Task<ContentResult>> prefetchTasks = [];
    private readonly Dictionary<int, Exception> prefetchFailures = [];
    private readonly HashSet<int> bottomFallbackIndices = [];
    private readonly HashSet<int> reportedBottomFailureIndices = [];
    private string streamSourceId = entry.Book.InstallationId;
    private long streamSourceRevision = entry.Book.Revision;
    private bool prefetchStopped;
    private Task currentWork = Task.CompletedTask;
    private NovelAnchor? pendingProgressAnchor;
    private PaidContext? paidContext;
    private RawContentState? rawContent;
    private IReadOnlyList<NovelBlock>? signedBlocks;
    private string cachedContentSignature = "";
    private PendingAutoSwitchedNext? pendingAutoSwitchedNext;
    private readonly HashSet<int> switchingNextIndices = [];

    private static bool HasVariable(JsonElement? variable) =>
        variable is { ValueKind: not (JsonValueKind.Null or JsonValueKind.Undefined) };

    public NovelEntry Entry { get; private set; } = entry;
    internal NovelOpenRequest OpenRequest { get; private set; } = new(entry.Book, [], entry.Book.Name);
    public NovelBook Book => Entry.Book;
    public IReadOnlyList<NovelChapter> Chapters { get; private set; } = [];
    public IReadOnlyList<NovelStreamChapter> StreamChapters { get; private set; } =
        entry.Anchor is null && entry.ReadAt is null ? [MakeIntroStreamChapter(entry.Book)] : [];
    public bool HasStreamIntro => StreamChapters.Count > 0 && StreamChapters[0].Index == -1;
    public NovelChapter? Chapter { get; private set; }
    public IReadOnlyList<NovelBlock> Blocks { get; private set; } = [];
    public string ContentTitle { get; private set; } = "";
    public string ImageStyle { get; private set; } = "";
    public bool IntroStage { get; private set; } = entry.Anchor is null && entry.ReadAt is null;
    public bool HasContent { get; private set; }
    public bool IntroNoAvailableSource { get; private set; }
    public int? NextChapterNoSourceIndex { get; private set; }
    public bool IsAutoSwitchingNextChapter { get; private set; }
    internal string? BottomInlineNotice => NextChapterNoSourceIndex is not null ? "暂无可用书源" : null;
    internal bool HasPendingAutoSwitchedNext => pendingAutoSwitchedNext is not null;
    internal bool HasCrossSourceStreamChapters => StreamChapters.Any(item => item.InstallationId != Book.InstallationId || item.Revision != Book.Revision);
    public bool Loading { get; private set; }
    public string? LoadError { get; private set; }
    internal Task CurrentWork => currentWork;
    public bool RestoreByRatio { get; private set; }
    internal bool ConsumeRatioRestore() { bool value = RestoreByRatio; RestoreByRatio = false; return value; }
    public event EventHandler? Changed;
    public Func<IReadOnlyList<NovelChapter>, CancellationToken, Task<int?>>? SelectChapterAsync { get; set; }
    public Func<NovelBook, NovelBook, CancellationToken, Task<bool>>? ConfirmUnknownSourceAsync { get; set; }
    public Action<string>? ReportError { get; set; }

    private static NovelStreamChapter MakeIntroStreamChapter(NovelBook book) =>
        new(-1, null, book.Name, [], "", book.InstallationId, book.Revision, BookUrl: book.BookUrl);

    private static NovelStreamChapter ToStreamChapter(ContentResult content) => new(
        content.Chapter.Index,
        content.Chapter,
        content.Title,
        content.Blocks,
        content.ImageStyle,
        content.Book.InstallationId,
        content.Book.Revision,
        content.RawTitle,
        content.RawBlocks,
        content.RulesRevision,
        content.Conversion,
        content.Processed, content.Book.BookUrl);

    private bool IsCachedChapterValid(ContentResult cached) =>
        cached.Book.InstallationId == Book.InstallationId &&
        cached.Book.Revision == Book.Revision &&
        (!cached.Processed ||
         (cached.RulesRevision is { } rev && cached.Conversion is { } conv && SettingsCurrent(rev, conv)));

    public bool IsPreloadingChapter(int index)
    {
        lock (prefetchGate) return prefetchTasks.ContainsKey(index);
    }

    public bool HasPrefetchFailed(int index)
    {
        lock (prefetchGate) return prefetchFailures.ContainsKey(index);
    }

    public bool HasPreloadedChapter(int index)
    {
        if (pendingAutoSwitchedNext?.LogicalIndex == index) return true;
        lock (prefetchGate) return cachedChapters.TryGetValue(index, out var cached) && IsCachedChapterValid(cached);
    }

    public bool HasMountedChapter(int index)
    {
        if (pendingAutoSwitchedNext?.LogicalIndex == index) return true;
        var stream = StreamChapters;
        for (int i = 0; i < stream.Count; i++)
            if (stream[i].Index == index) return true;
        return false;
    }

    private bool TryMountCachedChapter(int index)
    {
        ContentResult? cached;
        lock (prefetchGate)
        {
            if (!cachedChapters.TryGetValue(index, out cached) || !IsCachedChapterValid(cached))
                return false;
        }
        return MountChapterInStream(cached);
    }

    public bool TryGetCachedChapter(int index, out NovelStreamChapter chapter)
    {
        if (pendingAutoSwitchedNext is { } pending && pending.LogicalIndex == index)
        {
            chapter = ToStreamChapter(pending.Preparation.Content) with { Index = index };
            return true;
        }
        lock (prefetchGate)
        {
            if (cachedChapters.TryGetValue(index, out var cached) && IsCachedChapterValid(cached))
            {
                chapter = ToStreamChapter(cached);
                return true;
            }
        }
        chapter = default!;
        return false;
    }

    private void ResetPrefetchAndStream(bool allowFutureAdmission = true)
    {
        CancellationTokenSource? oldCts;
        lock (prefetchGate)
        {
            prefetchStopped = !allowFutureAdmission;
            oldCts = prefetchCts;
            prefetchCts = allowFutureAdmission ? new CancellationTokenSource() : null;
            cachedChapters.Clear();
            prefetchTasks.Clear();
            prefetchFailures.Clear();
            bottomFallbackIndices.Clear();
            reportedBottomFailureIndices.Clear();
        }
        oldCts?.Cancel();
        oldCts?.Dispose();
        StreamChapters = [];
    }

    private void CancelInFlightPrefetches()
    {
        CancellationTokenSource? oldCts;
        lock (prefetchGate)
        {
            oldCts = prefetchCts;
            prefetchCts = prefetchStopped ? null : new CancellationTokenSource();
            prefetchTasks.Clear();
            bottomFallbackIndices.Clear();
            reportedBottomFailureIndices.Clear();
        }
        oldCts?.Cancel();
        oldCts?.Dispose();
    }

    private bool MountChapterInStream(ContentResult content)
    {
        bool isPending = pendingAutoSwitchedNext is { } pending && pending.Preparation.Content.Book.InstallationId == content.Book.InstallationId &&
            pending.Preparation.Content.Book.Revision == content.Book.Revision;
        if (!isPending && (content.Book.InstallationId != Book.InstallationId || content.Book.Revision != Book.Revision)) return false;
        int index = isPending ? pendingAutoSwitchedNext!.LogicalIndex : content.Chapter.Index;
        var current = StreamChapters;
        var items = new Dictionary<int, NovelStreamChapter>(current.Count + 2);
        foreach (var item in current)
        {
            if ((item.InstallationId == Book.InstallationId && item.Revision == Book.Revision) ||
                (pendingAutoSwitchedNext?.LogicalIndex == item.Index && item.InstallationId == pendingAutoSwitchedNext.Preparation.Book.InstallationId))
                items[item.Index] = item;
        }
        bool contiguous = items.Count == 0 ||
            items.ContainsKey(index) ||
            items.ContainsKey(index - 1) ||
            items.ContainsKey(index + 1) ||
            (index == 0 && IntroStage);
        if (!contiguous) return false;
        if (index == 0 || IntroStage)
            items[-1] = MakeIntroStreamChapter(Book);
        items[index] = ToStreamChapter(content) with { Index = index };
        var next = items.Values.OrderBy(item => item.Index).ToArray();
        if (StreamEquals(current, next)) return false;
        StreamChapters = next;
        return true;
    }

    private static bool StreamEquals(IReadOnlyList<NovelStreamChapter> left, IReadOnlyList<NovelStreamChapter> right)
    {
        if (left.Count != right.Count) return false;
        for (int i = 0; i < left.Count; i++)
        {
            if (left[i].Index != right[i].Index ||
                left[i].InstallationId != right[i].InstallationId ||
                left[i].Revision != right[i].Revision ||
                left[i].BookUrl != right[i].BookUrl ||
                left[i].Title != right[i].Title ||
                !ReferenceEquals(left[i].Blocks, right[i].Blocks))
                return false;
        }
        return true;
    }

    public async Task<NovelStreamChapter?> PreloadChapterAsync(int index, CancellationToken token = default)
    {
        var chapters = Chapters;
        var book = Book;
        if (index < 0 || index >= chapters.Count) return null;
        Task<ContentResult> pending;
        NovelStreamChapter? cachedResult = null;
        bool mountedCached = false;
        lock (prefetchGate)
        {
            if (prefetchStopped) return null;
            if (cachedChapters.TryGetValue(index, out var existing) && IsCachedChapterValid(existing))
            {
                mountedCached = MountChapterInStream(existing);
                cachedResult = ToStreamChapter(existing);
                pending = null!;
            }
            else if (!prefetchTasks.TryGetValue(index, out pending!))
            {
                prefetchFailures.Remove(index);
                if (prefetchCts is null || prefetchCts.IsCancellationRequested)
                    prefetchCts = new CancellationTokenSource();
                var ownerCts = prefetchCts;
                var ct = ownerCts.Token;
                var targetChapter = chapters[index];
                var snapshotChapters = chapters;
                string expectedSourceId = book.InstallationId;
                long expectedRevision = book.Revision;
                try
                {
                    pending = work.Run(runCt => ContentAsync(book, snapshotChapters, targetChapter, runCt,
                        requiresProcessedContent: false, backgroundPreload: true), ct);
                }
                catch (Exception error) when (error is OperationCanceledException or InvalidOperationException { Message: "SHUTTING_DOWN" })
                {
                    return null;
                }
                prefetchTasks[index] = pending;
                _ = ObservePrefetchAsync(index, expectedSourceId, expectedRevision, ownerCts, pending);
            }
        }
        if (cachedResult is not null)
        {
            if (mountedCached) Changed?.Invoke(this, EventArgs.Empty);
            return cachedResult;
        }
        try
        {
            var result = token.CanBeCanceled ? await pending.WaitAsync(token) : await pending;
            return IsCachedChapterValid(result) ? ToStreamChapter(result) : null;
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
        catch { return null; }
    }

    private async Task ObservePrefetchAsync(int index, string expectedSourceId, long expectedRevision, CancellationTokenSource ownerCts, Task<ContentResult> task)
    {
        bool notify = false;
        Exception? failedError = null;
        try
        {
            var result = await task;
            lock (prefetchGate)
            {
                if (prefetchTasks.TryGetValue(index, out var currentTask) && ReferenceEquals(currentTask, task))
                    prefetchTasks.Remove(index);
                if (!prefetchStopped && ReferenceEquals(prefetchCts, ownerCts) &&
                    Book.InstallationId == expectedSourceId && Book.Revision == expectedRevision &&
                    index >= 0 && index < Chapters.Count)
                {
                    cachedChapters[index] = result;
                    prefetchFailures.Remove(index);
                    bottomFallbackIndices.Remove(index);
                    reportedBottomFailureIndices.Remove(index);
                    notify = MountChapterInStream(result) || true;
                }
            }
        }
        catch (OperationCanceledException)
        {
            lock (prefetchGate)
            {
                if (prefetchTasks.TryGetValue(index, out var currentTask) && ReferenceEquals(currentTask, task))
                    prefetchTasks.Remove(index);
            }
        }
        catch (Exception error)
        {
            failedError = error;
            DebugLog.Warn(DebugCategories.Novel, "reader", "preload.failed", new
            {
                book = Book.Name,
                chapterIndex = index,
                code = error is BridgeException b ? b.Code : error is NovelSourceCallException { InnerException: BridgeException nb } ? nb.Code : error.GetType().Name
            }, error: error);
            lock (prefetchGate)
            {
                if (prefetchTasks.TryGetValue(index, out var currentTask) && ReferenceEquals(currentTask, task))
                    prefetchTasks.Remove(index);
                if (!prefetchStopped && ReferenceEquals(prefetchCts, ownerCts))
                {
                    prefetchFailures[index] = error;
                    notify = true;
                }
            }
        }
        if (notify)
        {
            Changed?.Invoke(this, EventArgs.Empty);
            if (failedError is not null && ReferenceEquals(prefetchCts, ownerCts))
                HandleBottomPrefetchFailure(index, failedError, ownerCts);
        }
    }

    public bool ActivateStreamChapter(int index)
    {
        if (index == -1)
        {
            if (IntroStage) return false;
            IntroStage = true;
            if (!HasStreamIntro)
            {
                var next = new List<NovelStreamChapter>(StreamChapters.Count + 1) { MakeIntroStreamChapter(Book) };
                next.AddRange(StreamChapters);
                StreamChapters = next.ToArray();
            }
            Changed?.Invoke(this, EventArgs.Empty);
            return true;
        }

        if (pendingAutoSwitchedNext is { } pending && pending.LogicalIndex == index)
        {
            CommitPendingAutoSwitchedNext(pending);
            return true;
        }

        ContentResult? content;
        lock (prefetchGate)
        {
            if (!cachedChapters.TryGetValue(index, out content) || !IsCachedChapterValid(content))
                return false;
        }

        if (!IntroStage && Chapter is { } current && current.Index == index && current.ChapterUrl == content.Chapter.ChapterUrl)
            return false;

        var resolvedChapter = content.Chapter;
        var nextAnchor = new NovelAnchor(resolvedChapter.ChapterUrl, resolvedChapter.Name, resolvedChapter.Index, 0, 0, 0, 0, InTitleZone: true);
        Entry = Entry with
        {
            Book = content.Book,
            ChapterCount = Chapters.Count,
            ContentSignature = ReferenceEquals(signedBlocks, content.Blocks) ? cachedContentSignature : "",
            Anchor = nextAnchor
        };
        if (index >= 0 && index < Chapters.Count && !Chapters[index].ContentEquals(resolvedChapter))
            Chapters = Chapters.Select(c => c.Index == index ? resolvedChapter : c).ToArray();
        Chapter = resolvedChapter;
        Blocks = content.Blocks;
        ContentTitle = content.Title;
        ImageStyle = content.ImageStyle;
        HasContent = true;
        IntroStage = false;
        RestoreByRatio = false;
        rawContent = new RawContentState(content.RawTitle, content.RawBlocks, content.ImageStyle, content.RulesRevision, content.Conversion);
        PruneStreamWindow(index);
        if (index + 1 < Chapters.Count)
        {
            TryMountCachedChapter(index + 1);
            if (!HasMountedChapter(index + 1) && !IsPreloadingChapter(index + 1))
                _ = PreloadChapterAsync(index + 1);
        }
        Changed?.Invoke(this, EventArgs.Empty);
        return true;
    }

    public void PruneStreamWindow(int activeIndex)
    {
        int minStream = activeIndex <= 0 ? -1 : activeIndex - 1;
        int maxStream = activeIndex + 2;
        int minCache = Math.Max(0, activeIndex - 2);
        int maxCache = activeIndex + 3;

        lock (prefetchGate)
        {
            foreach (int key in cachedChapters.Keys.ToArray())
            {
                if (key < minCache || key > maxCache)
                    cachedChapters.Remove(key);
            }
        }

        var current = StreamChapters;
        var kept = new List<NovelStreamChapter>(current.Count + 1);
        bool hasIntro = false;
        foreach (var item in current)
        {
            if (item.Index == -1)
            {
                if (activeIndex <= 0) { kept.Add(item); hasIntro = true; }
            }
            else if (item.Index >= minStream && item.Index <= maxStream &&
                ((item.InstallationId == Book.InstallationId && item.Revision == Book.Revision) ||
                 pendingAutoSwitchedNext?.LogicalIndex == item.Index || item.Index == activeIndex - 1))
            {
                kept.Add(item);
            }
        }
        if (activeIndex <= 0 && !hasIntro)
            kept.Insert(0, MakeIntroStreamChapter(Book));
        kept.Sort((a, b) => a.Index.CompareTo(b.Index));
        if (!StreamEquals(current, kept))
            StreamChapters = kept.ToArray();
    }

    internal void InvalidateSources(IReadOnlySet<string> retired)
    {
        if (paidContext is { } paid && retired.Contains(paid.InstallationId))
            paidContext = null;
        if (retired.Contains(Book.InstallationId) || (streamSourceId.Length > 0 && retired.Contains(streamSourceId)))
        {
            ClearNoSourceState();
            ResetPrefetchAndStream(allowFutureAdmission: true);
            if (IntroStage) StreamChapters = [MakeIntroStreamChapter(Book)];
            Changed?.Invoke(this, EventArgs.Empty);
        }
    }

    internal Task<NovelChapter[]> FormatChaptersForDisplayAsync(IReadOnlyList<NovelChapter> chapters, CancellationToken token = default) =>
        rules.ConvertChapterNamesAsync(chapters, library.Appearance.ReadingConversion, token);

    private PaidContext? AcceptedPurchase(NovelBook book, NovelSource source) =>
        paidContext is { } paid &&
        paid.InstallationId == source.InstallationId &&
        paid.Revision == source.Revision &&
        paid.Book.BookUrl == book.BookUrl
            ? paid
            : null;

    private async Task<(NovelBook Book, NovelChapter[] Chapters, string IdentityKey)> MetadataAsync(NovelBook book, CancellationToken token, bool allowInteractive = true)
    {
        NovelSource source = await sources.RequireAsync(book, token);
        var detail = book;
        if (source.Actions.Contains("bookInfo", StringComparer.Ordinal))
        {
            try
            {
                var info = await sources.InvokeAsync(source, "bookInfo", detail.Payload(), token, allowInteractive);
                detail = NovelBook.From(info.GetProperty("book"), source);
                if (HasVariable(book.Variable) && !HasVariable(detail.Variable)) detail = detail.WithVariable(book.Variable);
            }
            catch (Exception error) when (IsSwitchableSourceFailure(error))
            {
                if (string.IsNullOrWhiteSpace(book.TocUrl) && string.IsNullOrWhiteSpace(book.BookUrl))
                    throw new NovelSourceCallException(error);
                DebugLog.Warn(DebugCategories.Novel, "reader", "bookInfo.fallback_toc", new
                {
                    sourceId = source.InstallationId,
                    bookUrl = book.BookUrl,
                    code = error is BridgeException b ? b.Code : error.GetType().Name
                }, error: error);
                detail = detail.WithoutTransientTocHtml();
            }
        }
        else detail = detail.WithoutTransientTocHtml();
        NovelChapter[] chapters;
        try
        {
            var toc = await sources.InvokeAsync(source, "toc", detail.Payload(), token, allowInteractive);
            if (toc.TryGetProperty("book", out var updated) && updated.ValueKind == JsonValueKind.Object)
            {
                var next = NovelBook.From(updated, source).WithoutTransientTocHtml();
                detail = HasVariable(detail.Variable) && !HasVariable(next.Variable) ? next.WithVariable(detail.Variable) : next;
            }
            detail = detail.WithoutTransientTocHtml() with { Revision = source.Revision };
            chapters = NovelJson.Decode<NovelChapter[]>(toc.GetProperty("chapters"));
        }
        catch (Exception error) when (IsSwitchableSourceFailure(error)) { throw new NovelSourceCallException(error); }
        if (string.IsNullOrWhiteSpace(detail.LatestChapterTitle) && chapters.Length > 0)
        {
            var lastChapter = chapters.LastOrDefault(c => !c.IsVolume) ?? chapters[^1];
            if (!string.IsNullOrWhiteSpace(lastChapter.Name)) detail = detail with { LatestChapterTitle = lastChapter.Name };
        }
        string key = await rules.IdentityAsync(detail, token);
        return (detail, chapters, key);
    }

    private async Task<(NovelBook Book, NovelChapter[] Chapters, string IdentityKey, int ChapterIndex)> RefreshPurchaseCatalogAsync(
        PaidContext paid,
        NovelSource source,
        CancellationToken token)
    {
        var book = paid.Book.WithoutTransientTocHtml();
        var toc = await sources.InvokeAsync(source, "toc", book.Payload(), token);
        var updatedBook = toc.TryGetProperty("book", out var updated) && updated.ValueKind == JsonValueKind.Object
            ? NovelBook.From(updated, source).WithoutTransientTocHtml()
            : book;
        var chapters = NovelJson.Decode<NovelChapter[]>(toc.GetProperty("chapters"));
        int index = Array.FindIndex(chapters, c => c.ChapterUrl == paid.Chapter.ChapterUrl);
        if (index < 0 && paid.OriginalChapterUrl != paid.Chapter.ChapterUrl)
            index = Array.FindIndex(chapters, c => c.ChapterUrl == paid.OriginalChapterUrl);
        if (index < 0)
        {
            int? matched = await MatchAsync(chapters, new(paid.Chapter.ChapterUrl, paid.Chapter.Name, paid.Chapter.Index), "purchase_refresh", token);
            if (matched is null) throw new OperationCanceledException(token);
            index = matched.Value;
        }
        var refreshed = chapters[index];
        if (paid.MatchesChapterUrl(refreshed.ChapterUrl))
        {
            // Fresh catalog flags win, but rule context and variables written by content/pay
            // must not disappear just because the catalog does not return those fields.
            refreshed = paid.Chapter.Update(NovelJson.Value(refreshed)) with
            {
                Variable = HasVariable(paid.Chapter.Variable) ? paid.Chapter.Variable : refreshed.Variable
            };
            chapters[index] = refreshed;
        }
        if (HasVariable(paid.Chapter.Variable))
            updatedBook = updatedBook.WithVariable(paid.Chapter.Variable);
        else if (!HasVariable(updatedBook.Variable) && HasVariable(book.Variable))
            updatedBook = updatedBook.WithVariable(book.Variable);
        paidContext = new PaidContext(updatedBook, refreshed, paid.OriginalChapterUrl, source.InstallationId, source.Revision);
        string key = await rules.IdentityAsync(updatedBook, token);
        return (updatedBook, chapters, key, index);
    }

    private bool IsCurrentOwner(CancellationTokenSource owner) => ReferenceEquals(owner, request) || ReferenceEquals(owner, prefetchCts);

    private void ClearNoSourceState()
    {
        bool changed = IntroNoAvailableSource || NextChapterNoSourceIndex is not null || IsAutoSwitchingNextChapter || pendingAutoSwitchedNext is not null;
        IntroNoAvailableSource = false;
        NextChapterNoSourceIndex = null;
        IsAutoSwitchingNextChapter = false;
        pendingAutoSwitchedNext = null;
        lock (prefetchGate)
        {
            bottomFallbackIndices.Clear();
            reportedBottomFailureIndices.Clear();
        }
        if (changed)
        {
            CancelInFlightPrefetches();
            Changed?.Invoke(this, EventArgs.Empty);
        }
    }

    internal void SetOpenTarget(NovelEntry target, NovelOpenRequest request)
    {
        CancelRequest();
        ResetPrefetchAndStream(allowFutureAdmission: true);
        Entry = target; OpenRequest = request; Chapters = []; Chapter = null; Blocks = []; HasContent = false;
        IntroNoAvailableSource = false; NextChapterNoSourceIndex = null; IsAutoSwitchingNextChapter = false; pendingAutoSwitchedNext = null; switchingNextIndices.Clear();
        LoadError = null; IntroStage = target.Anchor is null && target.ReadAt is null; rawContent = null;
        streamSourceId = target.Book.InstallationId;
        streamSourceRevision = target.Book.Revision;
        StreamChapters = IntroStage ? [MakeIntroStreamChapter(target.Book)] : [];
    }

    public Task LoadNextChapterFromBottomAsync(int nextIndex)
    {
        if (nextIndex < 0 || nextIndex >= Chapters.Count || HasPreloadedChapter(nextIndex) ||
            pendingAutoSwitchedNext?.LogicalIndex == nextIndex || NextChapterNoSourceIndex == nextIndex || IsAutoSwitchingNextChapter)
            return Task.CompletedTask;

        Exception? priorFailure;
        CancellationTokenSource? owner;
        lock (prefetchGate)
        {
            if (reportedBottomFailureIndices.Contains(nextIndex)) return Task.CompletedTask;
            bottomFallbackIndices.Add(nextIndex);
            prefetchFailures.TryGetValue(nextIndex, out priorFailure);
            owner = prefetchCts;
            if (prefetchTasks.ContainsKey(nextIndex)) return Task.CompletedTask;
        }

        if (priorFailure is not null && owner is not null)
            HandleBottomPrefetchFailure(nextIndex, priorFailure, owner);
        else
            _ = PreloadChapterAsync(nextIndex);
        return Task.CompletedTask;
    }

    private void HandleBottomPrefetchFailure(int index, Exception error, CancellationTokenSource owner)
    {
        Exception sourceError = UnwrapSourceError(error);
        bool shouldReport = false;
        bool shouldSwitch = false;
        lock (prefetchGate)
        {
            if (!bottomFallbackIndices.Contains(index) || reportedBottomFailureIndices.Contains(index)) return;
            bottomFallbackIndices.Remove(index);
            if (library.Appearance.AutoSwitchSource && IsSwitchableSourceFailure(sourceError))
            {
                reportedBottomFailureIndices.Add(index);
                shouldSwitch = true;
            }
            else
            {
                reportedBottomFailureIndices.Add(index);
                shouldReport = true;
            }
        }
        if (shouldSwitch) _ = AutoSwitchNextChapterAsync(index, error, owner);
        else if (shouldReport) ReportError?.Invoke(NovelCapability.FormatReaderError(sourceError));
    }

    private async Task AutoSwitchNextChapterAsync(int nextIndex, Exception sourceError, CancellationTokenSource owner)
    {
        if (!library.Appearance.AutoSwitchSource)
        {
            ReportError?.Invoke(NovelCapability.FormatReaderError(sourceError));
            return;
        }
        lock (switchingNextIndices)
        {
            if (!switchingNextIndices.Add(nextIndex)) return;
            IsAutoSwitchingNextChapter = true;
            NextChapterNoSourceIndex = null;
        }
        Changed?.Invoke(this, EventArgs.Empty);
        try
        {
            if (nextIndex < 0 || nextIndex >= Chapters.Count || !IsCurrentOwner(owner)) return;
            var target = Chapters[nextIndex];
            var anchor = new NovelAnchor(target.ChapterUrl, target.Name, target.Index);
            var switched = await AutoSwitchRunAsync(Book, anchor, owner, owner.Token, library.Appearance.AutoSwitchConcurrency,
                book => StreamCandidatesAsync?.Invoke(book, owner.Token) ?? EmptyCandidates());
            if (!IsCurrentOwner(owner)) return;
            if (switched is null)
            {
                NextChapterNoSourceIndex = nextIndex;
                return;
            }
            pendingAutoSwitchedNext = new PendingAutoSwitchedNext(nextIndex, switched);
            var stream = StreamChapters.Where(item => item.Index != nextIndex).ToList();
            stream.Add(ToStreamChapter(switched.Content) with { Index = nextIndex });
            StreamChapters = stream.OrderBy(item => item.Index).ToArray();
        }
        catch (OperationCanceledException) when (owner.IsCancellationRequested) { }
        catch (Exception error)
        {
            ReportError?.Invoke(NovelCapability.FormatReaderError(error));
        }
        finally
        {
            lock (switchingNextIndices)
            {
                switchingNextIndices.Remove(nextIndex);
                IsAutoSwitchingNextChapter = switchingNextIndices.Count > 0;
            }
            Changed?.Invoke(this, EventArgs.Empty);
        }

        static async IAsyncEnumerable<IReadOnlyList<NovelBook>> EmptyCandidates()
        {
            await Task.CompletedTask;
            yield break;
        }
    }

    private void CommitPendingAutoSwitchedNext(PendingAutoSwitchedNext pending)
    {
        if (!ReferenceEquals(pendingAutoSwitchedNext, pending)) return;
        var preparation = pending.Preparation;
        var chapterStart = new NovelAnchor(preparation.Content.Chapter.ChapterUrl, preparation.Content.Chapter.Name,
            preparation.Index, -1, 0, 0, 0, InTitleZone: true);
        var nextEntry = ContentEntry(preparation.Book, preparation.IdentityKey, preparation.Chapters, preparation.Content, chapterStart);
        CommitContent(nextEntry, preparation.Chapters, preparation.Content, restoring: true, crossSource: true);
        pendingAutoSwitchedNext = null;
        NextChapterNoSourceIndex = null;
        IsAutoSwitchingNextChapter = false;
        StreamChapters = preparation.Index == 0
            ? [MakeIntroStreamChapter(preparation.Book), ToStreamChapter(preparation.Content)]
            : [ToStreamChapter(preparation.Content)];
        lock (prefetchGate) cachedChapters[preparation.Index] = preparation.Content;
        Changed?.Invoke(this, EventArgs.Empty);
    }

    public Task InitialOpenAsync(NovelOpenRequest request, bool allowAutoSwitch, int autoSwitchConcurrency,
        Func<CancellationToken, IAsyncEnumerable<IReadOnlyList<NovelBook>>> streamCandidates, CancellationToken token = default) => Start(async (owner, ct) =>
    {
        if (Entry.Anchor is not null || Entry.ReadAt is not null)
        {
            IntroStage = false;
            try
            {
                await LoadMetadataCoreAsync(owner, ct);
                int? index = await MatchAsync(Chapters, Entry.Anchor, "initial_open", ct);
                if (index is null) throw new OperationCanceledException(ct);
                await ReadCoreAsync(index.Value, Entry.Anchor, owner, ct, restoringHistory: true);
            }
            catch (OperationCanceledException) { throw; }
            catch (Exception error) when (allowAutoSwitch && IsSwitchableSourceFailure(error))
            {
                var switched = await AutoSwitchRunAsync(Book, Entry.Anchor, owner, ct, autoSwitchConcurrency,
                    book => StreamCandidatesAsync?.Invoke(book, ct) ?? streamCandidates(ct));
                if (switched is null) { ReportError?.Invoke("暂无可用书源"); return; }
                var nextEntry = ContentEntry(switched.Book, switched.IdentityKey, switched.Chapters, switched.Content, Entry.Anchor);
                CommitContent(nextEntry, switched.Chapters, switched.Content, restoring: true, crossSource: true);
                if (Entry.Anchor is { } savedAnchor) await SaveProgressAsync(Entry.Anchor!, ct);
            }
            return;
        }
        try
        {
            var prepared = await PrepareInitialAsync(Book, owner, ct, allowInteractive: false);
            if (CommitInitial(prepared, owner)) await SaveInitialShelfMetadataAsync(owner, ct);
        }
        catch (OperationCanceledException) { throw; }
        catch (Exception initialError) when (allowAutoSwitch && IsSwitchableSourceFailure(initialError) && IntroStage && Entry.Anchor is null && Entry.ReadAt is null)
        {
            var switched = await AutoSwitchRunAsync(request.PrimaryBook, null, owner, ct, autoSwitchConcurrency,
                book => streamCandidates(ct));
            if (switched is not null && AcceptsCandidate(switched.Book))
            {
                if (CommitInitial(switched, owner)) await SaveInitialShelfMetadataAsync(owner, ct);
                return;
            }
            Chapters = [];
            StreamChapters = [MakeIntroStreamChapter(Book)];
            IntroStage = true;
            IntroNoAvailableSource = true;
            LoadError = null;
            Changed?.Invoke(this, EventArgs.Empty);
        }
    }, token);

    private sealed record AutoSwitchPreparation(NovelBook Book, NovelChapter[] Chapters, string IdentityKey, int Index, ContentResult Content);

    private async Task<AutoSwitchPreparation> PrepareInitialAsync(NovelBook book, CancellationTokenSource owner, CancellationToken ct, bool allowInteractive = true)
    {
        var prepared = await MetadataAsync(book, ct, allowInteractive);
        if (prepared.Chapters.Length == 0) throw new NovelSourceCallException(new InvalidDataException("EMPTY_TOC"));
        ct.ThrowIfCancellationRequested();
        if (!ReferenceEquals(owner, request)) throw new OperationCanceledException(ct);
        var first = await ContentAsync(prepared.Book, prepared.Chapters, prepared.Chapters[0], ct, requiresProcessedContent: true, allowInteractive: allowInteractive);
        if (!NovelContent.HasValidContent(first.Blocks)) throw new NovelSourceCallException(new InvalidDataException("EMPTY_CONTENT"));
        return new(prepared.Book, prepared.Chapters, prepared.IdentityKey, 0, first);
    }

    private async Task<AutoSwitchPreparation?> AutoSwitchRunAsync(NovelBook target, NovelAnchor? anchor,
        CancellationTokenSource owner, CancellationToken token, int concurrency,
        Func<NovelBook, IAsyncEnumerable<IReadOnlyList<NovelBook>>> streamCandidates)
    {
        var stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        var stopToken = stop.Token;
        int workerCount = Math.Max(1, concurrency);
        var channel = Channel.CreateBounded<NovelBook>(new BoundedChannelOptions(workerCount * 2) { FullMode = BoundedChannelFullMode.Wait });
        var winner = new TaskCompletionSource<AutoSwitchPreparation>(TaskCreationOptions.RunContinuationsAsynchronously);
        var seen = new HashSet<string>(StringComparer.Ordinal) { target.SourceIdentity };
        async Task ProduceAsync()
        {
            try
            {
                var cached = await library.ReadCandidateCacheAsync(Entry.IdentityKey, sources.Sources, stopToken, Book.InstallationId);
                foreach (var candidate in OpenRequest.FrozenCandidatesSnapshot.Concat(cached))
                    if (seen.Add(candidate.SourceIdentity)) await channel.Writer.WriteAsync(candidate, stopToken);
                await foreach (var batch in streamCandidates(target).WithCancellation(stopToken))
                    foreach (var candidate in batch)
                        if (seen.Add(candidate.SourceIdentity)) await channel.Writer.WriteAsync(candidate, stopToken);
            }
            catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
            finally { channel.Writer.TryComplete(); }
        }
        async Task ProbeAsync()
        {
            await foreach (var candidate in channel.Reader.ReadAllAsync(stopToken))
            {
                var source = sources.Sources.FirstOrDefault(item => item.InstallationId == candidate.InstallationId && item.Revision == candidate.Revision);
                if (source is null || !source.CanSearch || !sources.IsCurrent(source)) continue;
                try
                {
                    var identity = await rules.SourceCandidatesAsync([candidate], target, stopToken);
                    if (!identity.Candidates.Any(item => item.SameBook && !item.NeedsConfirmation)) continue;
                    var metadata = await MetadataAsync(candidate, stopToken, allowInteractive: false);
                    int? index;
                    if (anchor is null) index = 0;
                    else
                    {
                        var match = await rules.InvokeAsync(new { operation = "matchChapter", chapters = metadata.Chapters, anchor }, stopToken);
                        if (match.GetProperty("requiresSelection").GetBoolean()) continue;
                        index = match.GetProperty("index").GetInt32();
                    }
                    if (index is null || index < 0 || index >= metadata.Chapters.Length || metadata.Chapters.Length == 0) continue;
                    var content = await ContentAsync(metadata.Book, metadata.Chapters, metadata.Chapters[index.Value], stopToken, requiresProcessedContent: true, allowInteractive: false);
                    if (!NovelContent.HasValidContent(content.Blocks) || !sources.IsCurrent(source) || !IsCurrentOwner(owner)) continue;
                    var prepared = new AutoSwitchPreparation(metadata.Book, metadata.Chapters, metadata.IdentityKey, index.Value, content);
                    if (winner.TrySetResult(prepared)) stop.Cancel();
                    return;
                }
                catch (OperationCanceledException) when (stop.IsCancellationRequested) { return; }
                catch (Exception error) when (IsSwitchableSourceFailure(error)) { }
            }
        }
        var producer = ProduceAsync();
        var workers = Enumerable.Range(0, workerCount).Select(_ => ProbeAsync()).ToArray();
        var all = Task.WhenAll(workers.Append(producer));
        var completed = await Task.WhenAny(winner.Task, all);
        if (completed == winner.Task)
        {
            var result = await winner.Task;
            _ = all.ContinueWith(task =>
            {
                _ = task.Exception;
                stop.Dispose();
            }, CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
            return result;
        }
        try { await all; }
        finally { stop.Dispose(); }
        token.ThrowIfCancellationRequested();
        return winner.Task.IsCompletedSuccessfully ? winner.Task.Result : null;
    }

    private bool CommitInitial(AutoSwitchPreparation prepared, CancellationTokenSource owner)
    {
        if (!ReferenceEquals(owner, request)) return false;
        ResetPrefetchAndStream(allowFutureAdmission: true);
        Entry = Entry with { Book = prepared.Book, IdentityKey = prepared.IdentityKey, ChapterCount = prepared.Chapters.Length };
        OpenRequest = OpenRequest with { PrimaryBook = prepared.Book };
        Chapters = prepared.Chapters;
        bool keepIntro = IntroStage;
        Chapter = keepIntro ? null : prepared.Content.Chapter;
        Blocks = keepIntro ? [] : prepared.Content.Blocks;
        ContentTitle = keepIntro ? string.Empty : prepared.Content.Title;
        ImageStyle = keepIntro ? string.Empty : prepared.Content.ImageStyle;
        HasContent = !keepIntro;
        streamSourceId = prepared.Book.InstallationId;
        streamSourceRevision = prepared.Book.Revision;
        cachedChapters[prepared.Index] = prepared.Content;
        StreamChapters = prepared.Index == 0
            ? [MakeIntroStreamChapter(prepared.Book), ToStreamChapter(prepared.Content)]
            : [ToStreamChapter(prepared.Content)];
        IntroNoAvailableSource = false;
        Changed?.Invoke(this, EventArgs.Empty);
        return true;
    }

    private async Task SaveInitialShelfMetadataAsync(CancellationTokenSource owner, CancellationToken token)
    {
        if (ReferenceEquals(owner, request) && Entry.OnShelf && library.Entries.Any(entry => entry.BookId == Entry.BookId))
            await library.SaveMetadataAsync(Entry, token);
    }

    internal void ShowIntro()
    {
        IntroStage = true;
        var items = new List<NovelStreamChapter> { MakeIntroStreamChapter(Book) };
        if (TryGetCachedChapter(0, out var first)) items.Add(first);
        StreamChapters = items.ToArray();
        Changed?.Invoke(this, EventArgs.Empty);
    }

    public Task LoadMetadataAsync(CancellationToken token = default) => Start(LoadMetadataCoreAsync, token);
    private async Task LoadMetadataCoreAsync(CancellationTokenSource owner, CancellationToken ct)
    {
        ClearNoSourceState();
        var source = await sources.RequireAsync(Book, ct);
        NovelBook nextBook;
        NovelChapter[] nextChapters;
        string nextKey;
        var paid = AcceptedPurchase(Book, source);
        if (paid is not null)
        {
            var refreshed = await RefreshPurchaseCatalogAsync(paid, source, ct);
            nextBook = refreshed.Book;
            nextChapters = refreshed.Chapters;
            nextKey = refreshed.IdentityKey;
        }
        else
        {
            var result = await MetadataAsync(Book, ct);
            nextBook = result.Book;
            nextChapters = result.Chapters;
            nextKey = result.IdentityKey;
        }
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
        var next = Entry with { Book = nextBook, IdentityKey = nextKey, ChapterCount = nextChapters.Length };
        ContentResult? content = null; var anchor = Entry.Anchor;
        if (HasContent)
        {
            int? index = await MatchAsync(nextChapters, anchor, "refresh_catalog", ct);
            if (index is null) throw new OperationCanceledException(ct);
            int matchedIndex = index.Value;
            if (paid is null && paidContext is null && nextBook.Revision == Book.Revision &&
                Chapter is { } current && nextChapters[matchedIndex].ChapterUrl == current.ChapterUrl)
            {
                int oldIdx = current.Index;
                var currentChapter = nextChapters[matchedIndex];
                var updatedAnchor = anchor is null ? null : anchor with { ChapterIndex = matchedIndex, ChapterTitle = currentChapter.Name };
                next = next with { Anchor = updatedAnchor };
                if (library.Entries.Any(e => e.BookId == Entry.BookId))
                    await library.SaveMetadataAsync(next with { Book = nextBook }, ct);
                ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
                CancelInFlightPrefetches();
                ContentResult? currentCached = null;
                lock (prefetchGate)
                {
                    if (cachedChapters.TryGetValue(oldIdx, out var existing))
                        currentCached = existing with { Book = nextBook, Chapter = currentChapter };
                    cachedChapters.Clear();
                    prefetchFailures.Clear();
                    if (currentCached is not null)
                        cachedChapters[matchedIndex] = currentCached;
                }
                var remappedStream = currentCached is not null
                    ? ToStreamChapter(currentCached)
                    : StreamChapters.FirstOrDefault(item => item.Index == oldIdx) is { } existingStream
                        ? existingStream with { Index = matchedIndex, Chapter = currentChapter }
                        : new NovelStreamChapter(matchedIndex, currentChapter, ContentTitle, Blocks, ImageStyle, nextBook.InstallationId, nextBook.Revision, BookUrl: nextBook.BookUrl);
                Entry = next;
                Chapters = nextChapters;
                Chapter = currentChapter;
                streamSourceId = nextBook.InstallationId;
                streamSourceRevision = nextBook.Revision;
                StreamChapters = matchedIndex == 0
                    ? [MakeIntroStreamChapter(nextBook), remappedStream]
                    : [remappedStream];
                if (matchedIndex + 1 < Chapters.Count)
                    _ = PreloadChapterAsync(matchedIndex + 1);
                Changed?.Invoke(this, EventArgs.Empty);
                return;
            }
            content = await ContentAsync(nextBook, nextChapters, nextChapters[matchedIndex], ct, requiresProcessedContent: true);
            ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
            next = ContentEntry(content.Book, nextKey, nextChapters, content, anchor);
        }
        if (library.Entries.Any(e => e.BookId == Entry.BookId))
            await library.SaveMetadataAsync(next with { Book = nextBook }, ct);
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
        if (content is not null) CommitContent(next, nextChapters, content, restoring: anchor is not null);
        else
        {
            ResetPrefetchAndStream(allowFutureAdmission: true);
            Chapters = nextChapters; Entry = next;
            streamSourceId = nextBook.InstallationId;
            streamSourceRevision = nextBook.Revision;
            if (IntroStage)
            {
                StreamChapters = [MakeIntroStreamChapter(nextBook)];
                if (nextChapters.Length > 0) _ = PreloadChapterAsync(0);
            }
        }
        if (IntroStage) Changed?.Invoke(this, EventArgs.Empty);
    }

    public Task ReadAsync(int index, NovelAnchor? anchor = null, CancellationToken token = default) =>
        Start((owner, ct) => ReadCoreAsync(index, anchor, owner, ct), token);
    internal Task ReadChapterEndAsync(int index, CancellationToken token = default) =>
        Start((owner, ct) => ReadCoreAsync(index, null, owner, ct, landAtChapterEnd: true), token);
    private async Task ReadCoreAsync(int index, NovelAnchor? anchor, CancellationTokenSource owner, CancellationToken ct,
        bool restoringHistory = false, bool landAtChapterEnd = false)
    {
        ClearNoSourceState();
        bool enteringFromIntro = IntroStage;
        var previousChapter = Chapter;
        async Task SaveCommittedProgressAsync()
        {
            if (!HasContent || Entry.Anchor is not { } committedAnchor) return;
            bool explicitlyChangedChapter = !restoringHistory && !enteringFromIntro && anchor is null &&
                previousChapter?.ChapterUrl != Chapter?.ChapterUrl;
            if (enteringFromIntro || explicitlyChangedChapter || landAtChapterEnd)
                await SaveProgressAsync(committedAnchor, ct);
        }

        await sources.EnsureReadyAsync(ct);
        var book = Book; var chapters = Chapters; string key = Entry.IdentityKey;
        var source = sources.Require(book);
        if (AcceptedPurchase(book, source) is { } paid)
        {
            if (chapters.Count > 0 && paid.MatchesChapterUrl(chapters[Math.Clamp(index, 0, chapters.Count - 1)].ChapterUrl))
            {
                await RefreshPurchasedChapterCoreAsync(paid, source, anchor, owner, ct, landAtChapterEnd);
                ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
                await SaveCommittedProgressAsync();
                return;
            }
            if (HasVariable(paid.Book.Variable)) book = book.WithVariable(paid.Book.Variable);
        }
        bool refresh = chapters.Count == 0 || source.Revision != book.Revision;
        if (!refresh && index >= 0 && index < chapters.Count)
        {
            ContentResult? reusable = null;
            Task<ContentResult>? inFlight = null;
            lock (prefetchGate)
            {
                if (cachedChapters.TryGetValue(index, out var cached) && IsCachedChapterValid(cached))
                    reusable = cached;
                else if (prefetchTasks.TryGetValue(index, out var warming))
                    inFlight = warming;
            }
            if (reusable is null && inFlight is not null)
            {
                try
                {
                    var prefetched = await inFlight.WaitAsync(ct);
                    if (IsCachedChapterValid(prefetched)) reusable = prefetched;
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
                catch (Exception error)
                {
                    DebugLog.Warn(DebugCategories.Novel, "reader", "preload.retry_interactive", new { index }, error: error);
                }
            }
            if (reusable is not null)
            {
                ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
                var cachedEntry = ContentEntry(reusable.Book, key, chapters, reusable, anchor);
                (NovelAnchor Anchor, NovelAnchorStrategy Strategy)? cachedPreResolved = landAtChapterEnd
                    ? (NovelAnchorResolver.RatioAnchor(1, reusable.Blocks, reusable.Chapter), NovelAnchorStrategy.Ratio)
                    : null;
                CommitContent(cachedEntry, chapters, reusable, restoring: anchor is not null || landAtChapterEnd, preResolved: cachedPreResolved);
                await SaveCommittedProgressAsync();
                return;
            }
        }
        if (refresh)
        {
            ResetPrefetchAndStream(allowFutureAdmission: true);
            NovelAnchor? target = anchor;
            if (target is null && chapters.Count > 0)
            {
                var selected = chapters[Math.Clamp(index, 0, chapters.Count - 1)];
                target = new(selected.ChapterUrl, selected.Name, selected.Index);
            }
            var next = await MetadataAsync(book, ct);
            book = next.Book; chapters = next.Chapters; key = next.IdentityKey;
            if (target is not null)
            {
                int? matched = await MatchAsync(chapters, target, "read_refresh", ct);
                if (matched is null) throw new OperationCanceledException(ct);
                index = matched.Value;
            }
        }
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
        if (chapters.Count == 0) throw new InvalidDataException("EMPTY_TOC");
        index = Math.Clamp(index, 0, chapters.Count - 1);
        var result = await ContentAsync(book, chapters, chapters[index], ct, requiresProcessedContent: false, backgroundPreload: false);
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
        var entry = ContentEntry(result.Book, key, chapters, result, anchor);
        (NovelAnchor Anchor, NovelAnchorStrategy Strategy)? preResolved = landAtChapterEnd
            ? (NovelAnchorResolver.RatioAnchor(1, result.Blocks, result.Chapter), NovelAnchorStrategy.Ratio)
            : null;
        CommitContent(entry, chapters, result, restoring: anchor is not null || landAtChapterEnd, preResolved: preResolved);
        await SaveCommittedProgressAsync();
    }

    public Task ContinueAsync(CancellationToken token = default) => IntroNoAvailableSource ? Task.CompletedTask : Start(async (owner, ct) =>
    {
        if (IntroStage && Chapters.Count > 0) { await ReadCoreAsync(0, null, owner, ct); return; }
        await sources.EnsureReadyAsync(ct);
        if (Chapters.Count == 0 || sources.Require(Book).Revision != Book.Revision)
        {
            await LoadMetadataCoreAsync(owner, ct);
            ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request) || HasContent) return;
        }
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
        if (HasContent && Chapter is not null && Chapters.Any(chapter => ReferenceEquals(chapter, Chapter)))
        {
            await ReprocessCoreAsync(owner, ct); return;
        }
        int? index = await MatchAsync(Chapters, Entry.Anchor, "continue", ct);
        if (index is null) throw new OperationCanceledException(ct);
        await ReadCoreAsync(index.Value, Entry.Anchor, owner, ct, restoringHistory: Entry.ReadAt is not null || Entry.Anchor is not null);
    }, token);

    private async Task<int?> MatchAsync(IReadOnlyList<NovelChapter> chapters, NovelAnchor? anchor, string context, CancellationToken token)
    {
        if (chapters.Count == 0) throw new InvalidDataException("EMPTY_TOC");
        if (anchor is null) return 0;
        var match = await rules.InvokeAsync(new { operation = "matchChapter", chapters, anchor }, token);
        bool requiresSelection = match.GetProperty("requiresSelection").GetBoolean();
        int? matchedIndex = requiresSelection ? null : match.GetProperty("index").GetInt32();
        DebugLog.Debug(DebugCategories.Novel, "reader", "chapter.match", new
        {
            context,
            book = Book.Name,
            anchorChapterUrl = anchor.ChapterUrl,
            matchedIndex,
            requiresSelection
        });
        return requiresSelection
            ? SelectChapterAsync is null ? null : await SelectChapterAsync(chapters, token)
            : matchedIndex;
    }

    private async Task<ContentResult> ContentAsync(NovelBook book,
        IReadOnlyList<NovelChapter> chapters, NovelChapter chapter, CancellationToken token,
        bool requiresProcessedContent, bool backgroundPreload = false, bool allowInteractive = true)
    {
        NovelSource source = await sources.RequireAsync(book, token);
        JsonElement value;
        NovelBlock[] blocks;
        string title;
        NovelChapter resolvedChapter;
        try
        {
            value = await sources.InvokeAsync(source, "content", book.Payload(chapter, chapters), token, allowInteractive: allowInteractive && !backgroundPreload);
            blocks = NovelJson.Decode<NovelBlock[]>(value.GetProperty("blocks"));
            if (!NovelContent.HasValidContent(blocks)) throw new InvalidDataException("EMPTY_CONTENT");
            title = NovelJson.Text(value, "title");
            if (title.Length == 0) title = chapter.Name;
            resolvedChapter = value.TryGetProperty("chapter", out var resolved) && resolved.ValueKind == JsonValueKind.Object
                ? chapter.Update(resolved) : chapter;
        }
        catch (Exception error) when (IsSwitchableSourceFailure(error)) { throw new NovelSourceCallException(error); }
        var updatedBook = HasVariable(resolvedChapter.Variable) ? book.WithVariable(resolvedChapter.Variable) : book;
        if (AcceptedPurchase(updatedBook, source) is { } paid)
        {
            var nextPaidChapter = paid.MatchesChapterUrl(chapter.ChapterUrl)
                ? resolvedChapter
                : paid.Chapter with
                {
                    Variable = HasVariable(resolvedChapter.Variable) ? resolvedChapter.Variable : paid.Chapter.Variable
                };
            paidContext = new PaidContext(updatedBook, nextPaidChapter, paid.OriginalChapterUrl, source.InstallationId, source.Revision);
        }
        try
        {
            var clean = await ProcessAsync(title, blocks, updatedBook, source, token);
            return new(clean.Title, clean.Blocks, NovelJson.Text(value, "imageStyle"), updatedBook, resolvedChapter,
                chapter.ChapterUrl, title, blocks, clean.RulesRevision, clean.Conversion, Processed: true);
        }
        catch (OperationCanceledException) { throw; }
        catch (Exception error)
        {
            if (requiresProcessedContent) throw;
            DebugLog.Warn(DebugCategories.Novel, "reader", "transform.fallback_raw", new
            {
                book = updatedBook.Name,
                chapterUrl = resolvedChapter.ChapterUrl,
                backgroundPreload,
                code = error is BridgeException bridge ? bridge.Code : error.GetType().Name
            }, error: error);
            if (!backgroundPreload)
                ReportError?.Invoke(FormatRuleError(error));
            return new(title, blocks, NovelJson.Text(value, "imageStyle"), updatedBook, resolvedChapter,
                chapter.ChapterUrl, title, blocks, RulesRevision: null, Conversion: null, Processed: false);
        }
    }

    private static bool IsSwitchableSourceFailure(Exception error) => error switch
    {
        OperationCanceledException or MeowFilm.Platform.Storage.StorageException or ObjectDisposedException => false,
        InvalidOperationException { Message: "SHUTTING_DOWN" } => false,
        BridgeException { Code: "CANCELLED" or "CLOSED" or "STORAGE_ERROR" or "CORRUPT_STORAGE" or "STALE_SOURCE" } => false,
        BridgeException { Code: "SOURCE_DISABLED" or "SOURCE_NOT_FOUND" or "WEB_INTERACTION_REQUIRED" or "HTTP_ERROR" or "TIMEOUT" or "NETWORK_ERROR" or "INVALID_RESPONSE" or "SOURCE_FAILURE" or "UNSUPPORTED_RULE" or "UNSUPPORTED_ACTION" or "UNSUPPORTED_PROTOCOL" or "LIMIT" or "EMPTY_TOC" or "EMPTY_CONTENT" or "SCRIPT_ERROR" or "RULE_ERROR" or "NOT_FOUND" or "UNAUTHORIZED" } => true,
        BridgeException bridge when bridge.Code.StartsWith("UNSUPPORTED_", StringComparison.Ordinal) => true,
        InvalidDataException { Message: "EMPTY_TOC" or "EMPTY_CONTENT" } => true,
        NovelSourceCallException wrapped => IsSwitchableSourceFailure(UnwrapSourceError(wrapped)),
        _ => false
    };

    private static Exception UnwrapSourceError(Exception error) => error is NovelSourceCallException { InnerException: { } inner } ? UnwrapSourceError(inner) : error;

    private static string FormatRuleError(Exception error) => error switch
    {
        BridgeException { Code: "TIMEOUT" } => "小说规则执行超时，已显示原文",
        BridgeException bridge => $"小说规则执行失败（{bridge.Code}），已显示原文",
        _ => "小说规则执行失败，已显示原文"
    };

    private bool SettingsCurrent(long rulesRevision, string conversion) =>
        conversion == library.Appearance.ReadingConversion && rulesRevision == library.RulesRevision;

    private async Task<(string Title, NovelBlock[] Blocks, long RulesRevision, string Conversion)> ProcessAsync(
        string title, NovelBlock[] blocks, NovelBook book, NovelSource source, CancellationToken token)
    {
        while (true)
        {
            long rulesRevision = library.RulesRevision; var selected = library.Rules; string conversion = library.Appearance.ReadingConversion;
            if (conversion == "none" && !selected.Any(rule => rule.Enabled))
            {
                token.ThrowIfCancellationRequested();
                if (!sources.IsCurrent(source)) throw new OperationCanceledException(token);
                return (title, blocks, rulesRevision, conversion);
            }
            try
            {
                var clean = await rules.TransformAsync(title, blocks, book, source, selected, conversion, token);
                token.ThrowIfCancellationRequested();
                if (!sources.IsCurrent(source)) throw new OperationCanceledException(token);
                if (SettingsCurrent(rulesRevision, conversion))
                    return (NovelJson.Text(clean, "title"), NovelJson.Decode<NovelBlock[]>(clean.GetProperty("blocks")), rulesRevision, conversion);
            }
            catch (OperationCanceledException) { throw; }
            catch
            {
                token.ThrowIfCancellationRequested();
                if (!sources.IsCurrent(source)) throw new OperationCanceledException(token);
                if (SettingsCurrent(rulesRevision, conversion)) throw;
            }
        }
    }

    private static bool MatchesChapter(NovelAnchor? anchor, ContentResult content) =>
        anchor is not null && (anchor.ChapterUrl == content.RequestedChapterUrl || anchor.ChapterUrl == content.Chapter.ChapterUrl);

    private NovelEntry ContentEntry(NovelBook book, string key, IReadOnlyList<NovelChapter> chapters, ContentResult content, NovelAnchor? anchor) =>
        Entry with
        {
            Book = book,
            IdentityKey = key,
            ChapterCount = chapters.Count,
            ContentSignature = Signature(content.Blocks),
            Anchor = (MatchesChapter(anchor, content) ? anchor! : (anchor ?? new()) with { BlockIndex = -1, Utf16Offset = 0 }) with
            {
                ChapterUrl = content.Chapter.ChapterUrl,
                ChapterTitle = content.Chapter.Name,
                ChapterIndex = content.Chapter.Index
            }
        };

    private void CommitContent(
        NovelEntry next,
        IReadOnlyList<NovelChapter> chapters,
        ContentResult content,
        bool restoring,
        bool crossSource = false,
        (NovelAnchor Anchor, NovelAnchorStrategy Strategy)? preResolved = null)
    {
        bool sameChapter = !crossSource &&
            Entry.Book.InstallationId == next.Book.InstallationId &&
            MatchesChapter(Entry.Anchor, content);
        NovelAnchor resolvedAnchor;
        NovelAnchorStrategy strategy;
        if (preResolved is { } resolved)
        {
            (resolvedAnchor, strategy) = resolved;
            RestoreByRatio = crossSource || strategy == NovelAnchorStrategy.Ratio;
        }
        else if (crossSource)
        {
            var resetAnchor = (next.Anchor ?? new()) with { BlockIndex = -1, Utf16Offset = 0 };
            (resolvedAnchor, strategy) = NovelAnchorResolver.Resolve(resetAnchor, previous: null, content.Blocks, content.Chapter);
            RestoreByRatio = true;
        }
        else if (restoring)
        {
            IReadOnlyList<NovelBlock>? previousBlocks = sameChapter && HasContent
                ? Blocks
                : sameChapter && (Entry.ContentSignature.Length == 0 || Entry.ContentSignature == next.ContentSignature)
                    ? content.Blocks
                    : null;
            (resolvedAnchor, strategy) = NovelAnchorResolver.Resolve(next.Anchor, previousBlocks, content.Blocks, content.Chapter);
            RestoreByRatio = strategy == NovelAnchorStrategy.Ratio;
        }
        else
        {
            resolvedAnchor = new NovelAnchor(content.Chapter.ChapterUrl, content.Chapter.Name, content.Chapter.Index, 0, 0, 0, 0, InTitleZone: true);
            strategy = NovelAnchorStrategy.Exact;
            RestoreByRatio = false;
        }

        DebugLog.Debug(DebugCategories.Novel, "reader", "anchor.resolve", new
        {
            context = crossSource ? "switch_source" : restoring ? "restore" : "load",
            strategy = strategy.ToString().ToLowerInvariant(),
            chapterIndex = content.Chapter.Index,
            blockIndex = resolvedAnchor.BlockIndex,
            utf16Offset = resolvedAnchor.Utf16Offset,
            ratio = resolvedAnchor.Ratio
        });

        if (paidContext is { } paid &&
            paid.InstallationId == next.Book.InstallationId &&
            paid.Revision == next.Book.Revision &&
            paid.Book.BookUrl == next.Book.BookUrl &&
            paid.MatchesChapterUrl(content.Chapter.ChapterUrl) &&
            content.Processed)
        {
            paidContext = null;
            DebugLog.Info(DebugCategories.Novel, "reader", "purchase.state", new
            {
                phase = "refresh_done",
                sourceId = next.Book.InstallationId,
                chapterUrl = content.Chapter.ChapterUrl
            });
        }

        bool sourceChanged = crossSource ||
            streamSourceId != next.Book.InstallationId ||
            streamSourceRevision != next.Book.Revision;
        if (sourceChanged)
            ResetPrefetchAndStream(allowFutureAdmission: true);

        Entry = next with { Anchor = resolvedAnchor };
        signedBlocks = content.Blocks;
        cachedContentSignature = next.ContentSignature;
        Chapters = chapters.Select(c => c.Index == content.Chapter.Index ? content.Chapter : c).ToArray();
        Chapter = content.Chapter;
        Blocks = content.Blocks;
        ContentTitle = content.Title;
        ImageStyle = content.ImageStyle;
        HasContent = true; IntroStage = false;
        rawContent = new RawContentState(content.RawTitle, content.RawBlocks, content.ImageStyle, content.RulesRevision, content.Conversion);
        streamSourceId = next.Book.InstallationId;
        streamSourceRevision = next.Book.Revision;

        int activeIndex = content.Chapter.Index;
        lock (prefetchGate)
        {
            cachedChapters[activeIndex] = content;
            prefetchFailures.Remove(activeIndex);
        }
        bool contiguous = !sourceChanged && StreamChapters.Any(item =>
            item.Index == activeIndex || item.Index == activeIndex - 1 || item.Index == activeIndex + 1);
        if (contiguous)
        {
            MountChapterInStream(content);
            PruneStreamWindow(activeIndex);
        }
        else
        {
            var fresh = new List<NovelStreamChapter>(4);
            if (activeIndex == 0) fresh.Add(MakeIntroStreamChapter(next.Book));
            else if (TryGetCachedChapter(activeIndex - 1, out var prevCached)) fresh.Add(prevCached);
            fresh.Add(ToStreamChapter(content));
            if (TryGetCachedChapter(activeIndex + 1, out var nextCached)) fresh.Add(nextCached);
            StreamChapters = fresh.ToArray();
            PruneStreamWindow(activeIndex);
        }
        if (activeIndex + 1 < Chapters.Count)
        {
            TryMountCachedChapter(activeIndex + 1);
            if (!HasMountedChapter(activeIndex + 1) && !IsPreloadingChapter(activeIndex + 1))
                _ = PreloadChapterAsync(activeIndex + 1);
        }
    }

    private static string Signature(IReadOnlyList<NovelBlock> blocks) =>
        Convert.ToHexString(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(blocks, NovelJson.Options)));

    private string CurrentContentSignature(IReadOnlyList<NovelBlock> blocks)
    {
        if (ReferenceEquals(signedBlocks, blocks) && cachedContentSignature.Length > 0)
            return cachedContentSignature;
        string signature = Signature(blocks);
        signedBlocks = blocks;
        cachedContentSignature = signature;
        return signature;
    }

    internal bool NeedsReprocessing => rawContent is { } raw &&
        (raw.RulesRevision is null || raw.Conversion is null || !SettingsCurrent(raw.RulesRevision.Value, raw.Conversion));

    public Task ReprocessAsync(CancellationToken token = default) =>
        NeedsReprocessing ? Start(ReprocessCoreAsync, token) : Task.CompletedTask;

    private async Task ReprocessCoreAsync(CancellationTokenSource owner, CancellationToken ct)
    {
        if (rawContent is not { } raw || Chapter is null ||
            (raw.RulesRevision is { } rev && raw.Conversion is { } conv && SettingsCurrent(rev, conv)))
            return;
        var clean = await ProcessAsync(raw.Title, raw.Blocks, Book, sources.Require(Book), ct);
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
        string signature = Signature(clean.Blocks);
        var (resolvedAnchor, strategy) = NovelAnchorResolver.Resolve(Entry.Anchor, Blocks, clean.Blocks, Chapter);
        RestoreByRatio = strategy == NovelAnchorStrategy.Ratio;
        DebugLog.Debug(DebugCategories.Novel, "reader", "anchor.resolve", new
        {
            context = "reprocess",
            strategy = strategy.ToString().ToLowerInvariant(),
            chapterIndex = Chapter.Index,
            blockIndex = resolvedAnchor.BlockIndex,
            utf16Offset = resolvedAnchor.Utf16Offset,
            ratio = resolvedAnchor.Ratio
        });
        Entry = Entry with { ContentSignature = signature, Anchor = resolvedAnchor };
        signedBlocks = clean.Blocks;
        cachedContentSignature = signature;
        ContentTitle = clean.Title; Blocks = clean.Blocks;
        rawContent = new RawContentState(raw.Title, raw.Blocks, raw.ImageStyle, clean.RulesRevision, clean.Conversion);
        var updatedContent = new ContentResult(clean.Title, clean.Blocks, raw.ImageStyle, Book, Chapter,
            Chapter.ChapterUrl, raw.Title, raw.Blocks, clean.RulesRevision, clean.Conversion, Processed: true);
        int activeIdx = Chapter.Index;
        CancelInFlightPrefetches();
        lock (prefetchGate)
        {
            cachedChapters.Clear();
            cachedChapters[activeIdx] = updatedContent;
            prefetchFailures.Clear();
        }
        StreamChapters = activeIdx == 0
            ? [MakeIntroStreamChapter(Book), ToStreamChapter(updatedContent)]
            : [ToStreamChapter(updatedContent)];
        if (activeIdx + 1 < Chapters.Count)
            _ = PreloadChapterAsync(activeIdx + 1);
    }

    private bool AcceptsCandidate(NovelBook candidate) => sources.Sources.Any(source =>
        source.InstallationId == candidate.InstallationId && source.Revision == candidate.Revision && source.CanSearch);

    public Task SwitchSourceAsync(NovelBook candidate, CancellationToken token = default, bool confirmedUnknown = false, Func<NovelBook, NovelBook, CancellationToken, Task<bool>>? confirmUnknown = null) => Start(async (owner, ct) =>
    {
        ClearNoSourceState();
        if (!AcceptsCandidate(candidate)) throw new BridgeException("STALE_SOURCE");
        var next = await MetadataAsync(candidate, ct);
        if (next.Chapters.Length == 0) throw new InvalidDataException("EMPTY_TOC");
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;

        var identityCheck = await rules.SourceCandidatesAsync([next.Book], Book, ct);
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
        var match = identityCheck.Candidates.FirstOrDefault(c => c.SameBook);
        DebugLog.Info(DebugCategories.Novel, "reader", "switch_source.identity", new
        {
            book = Book.Name,
            candidateSourceId = next.Book.InstallationId,
            sameBook = match is not null,
            sameSource = match?.SameSource ?? false,
            needsConfirmation = match?.NeedsConfirmation ?? false,
            confirmedUnknown
        });
        if (match is null) throw new InvalidDataException("所选书源与当前书籍不匹配");
        if (!confirmedUnknown && match.NeedsConfirmation)
        {
            var confirm = confirmUnknown ?? ConfirmUnknownSourceAsync;
            if (confirm is null) throw new InvalidDataException("所选书源作者未知，请确认后切换");
            if (!await confirm(Book, next.Book, ct)) throw new OperationCanceledException(ct);
            ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
        }

        if (IntroStage && Entry.Anchor is null && Entry.ReadAt is null)
        {
            if (!AcceptsCandidate(candidate)) throw new BridgeException("STALE_SOURCE");
            var first = await ContentAsync(next.Book, next.Chapters, next.Chapters[0], ct, requiresProcessedContent: true);
            if (!NovelContent.HasValidContent(first.Blocks)) throw new NovelSourceCallException(new InvalidDataException("EMPTY_CONTENT"));
            var prepared = new AutoSwitchPreparation(next.Book, next.Chapters, next.IdentityKey, 0, first);
            if (CommitInitial(prepared, owner)) await SaveInitialShelfMetadataAsync(owner, ct);
            return;
        }
        var anchor = Entry.Anchor ?? new();
        int? index = await MatchAsync(next.Chapters, anchor, "switch_source", ct);
        if (index is null) throw new OperationCanceledException(ct);
        var chapter = next.Chapters[index.Value];
        var result = await ContentAsync(next.Book, next.Chapters, chapter, ct, requiresProcessedContent: true);
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;

        if (!AcceptsCandidate(candidate)) throw new BridgeException("STALE_SOURCE");
        var nextEntry = ContentEntry(result.Book, next.IdentityKey, next.Chapters, result, anchor);
        var resetAnchor = (nextEntry.Anchor ?? new()) with { BlockIndex = -1, Utf16Offset = 0 };
        var preResolved = NovelAnchorResolver.Resolve(resetAnchor, previous: null, result.Blocks, result.Chapter);
        CommitContent(nextEntry, next.Chapters, result, restoring: true, crossSource: true, preResolved: preResolved);
        try
        {
            await progressSerial.WaitAsync(ct);
            try
            {
                pendingProgressAnchor = null;
                var saved = library.Entries.FirstOrDefault(e => e.BookId == Entry.BookId);
                if (saved is not null)
                {
                    if (saved.ReadAt is not null)
                    {
                        await library.RecordReadingAsync(nextEntry with
                        {
                            OnShelf = saved.OnShelf,
                            AddedAt = saved.AddedAt,
                            PinnedAt = saved.PinnedAt,
                            ReadAt = saved.ReadAt,
                            Anchor = preResolved.Anchor
                        }, ct);
                    }
                    else
                    {
                        await library.SaveMetadataAsync(nextEntry with { Anchor = null, ReadAt = null }, ct);
                    }
                }
                if (!match.NeedsConfirmation)
                    await library.SaveCandidateCacheAsync(next.IdentityKey, [next.Book], sources.Sources, ct, next.Book.InstallationId);
            }
            finally { progressSerial.Release(); }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.Novel, "reader", "switch_source.persist.failed",
                new { book = next.Book.Name }, error: error);
        }
    }, token);

    public Task SaveProgressAsync(NovelAnchor anchor, CancellationToken token = default)
    {
        if (!HasContent || Chapter is null || anchor.ChapterUrl != Chapter.ChapterUrl ||
            !Blocks.Any(block => block.Type == "image" || !string.IsNullOrEmpty(block.Text)) ||
            string.IsNullOrEmpty(anchor.ChapterUrl) || anchor.ChapterIndex < 0 || anchor.BlockIndex < 0 ||
            anchor.Utf16Offset < 0 || !double.IsFinite(anchor.Ratio) || anchor.Ratio is < 0 or > 1) return Task.CompletedTask;
        var chapter = Chapter;
        string identity = Book.SourceIdentity;
        Entry = CurrentEntry() with { Anchor = anchor, ReadAt = DateTimeOffset.UtcNow, ChapterCount = Chapters.Count };
        pendingProgressAnchor = anchor;
        return work.Run(async ct =>
        {
            await progressSerial.WaitAsync(ct);
            try
            {
                ct.ThrowIfCancellationRequested();
                if (!ReferenceEquals(chapter, Chapter) || Book.SourceIdentity != identity || !ReferenceEquals(pendingProgressAnchor, anchor)) return false;
                var blocks = Blocks;
                string contentSignature = CurrentContentSignature(blocks);
                Entry = Entry with { ContentSignature = contentSignature };
                var next = CurrentEntry() with { Anchor = anchor, ReadAt = DateTimeOffset.UtcNow, ChapterCount = Chapters.Count, ContentSignature = contentSignature };
                await library.RecordReadingAsync(next, ct);
                if (ReferenceEquals(pendingProgressAnchor, anchor)) pendingProgressAnchor = null;
                return true;
            }
            finally { progressSerial.Release(); }
        }, token);
    }

    private NovelEntry CurrentEntry()
    {
        var saved = library.Entries.FirstOrDefault(e => e.BookId == Entry.BookId);
        return saved is null ? Entry : Entry with
        {
            OnShelf = saved.OnShelf,
            AddedAt = saved.AddedAt,
            PinnedAt = saved.PinnedAt,
            ReadAt = saved.ReadAt,
            Anchor = Entry.Anchor ?? saved.Anchor
        };
    }

    public async Task ShelfAsync(CancellationToken token = default)
    {
        await library.ToggleShelfAsync(Entry, token);
        var saved = library.Entries.FirstOrDefault(e => e.BookId == Entry.BookId);
        Entry = Entry with { OnShelf = saved?.OnShelf == true, AddedAt = saved?.AddedAt, PinnedAt = saved?.PinnedAt };
        Changed?.Invoke(this, EventArgs.Empty);
    }

    public Task PurchaseAsync(CancellationToken token = default) => Start(async (owner, ct) =>
    {
        if (Chapter is null || !Chapter.IsVip || Chapter.IsPay) return;
        var chapter = Chapter; var source = await sources.RequireAsync(Book, ct); var anchor = Entry.Anchor;
        if (!source.Actions.Contains("payAction")) throw new InvalidDataException("UNSUPPORTED_ACTION");
        if (AcceptedPurchase(Book, source) is { } existing && existing.MatchesChapterUrl(chapter.ChapterUrl))
        {
            DebugLog.Info(DebugCategories.Novel, "reader", "purchase.state", new
            {
                phase = "reused_receipt",
                sourceId = source.InstallationId,
                chapterUrl = chapter.ChapterUrl
            });
            await RefreshPurchasedChapterCoreAsync(existing, source, anchor, owner, ct);
            return;
        }
        DebugLog.Info(DebugCategories.Novel, "reader", "purchase.state", new
        {
            phase = "pay_start",
            sourceId = source.InstallationId,
            chapterUrl = chapter.ChapterUrl
        });
        var paid = await sources.InvokeAsync(source, "payAction", Book.Payload(chapter, Chapters), ct);
        // Persist the accepted payment context immediately BEFORE presentation retirement
        // checks so retrying after any downstream failure NEVER replays payAction.
        var paidChapter = chapter;
        var paidBook = Book;
        if (sources.IsCurrent(source))
            paidContext = new PaidContext(paidBook, paidChapter, chapter.ChapterUrl, source.InstallationId, source.Revision);
        if (paid.TryGetProperty("chapter", out var response) && response.ValueKind == JsonValueKind.Object)
        {
            paidChapter = chapter.Update(response);
            if (HasVariable(paidChapter.Variable)) paidBook = paidBook.WithVariable(paidChapter.Variable);
        }
        var accepted = new PaidContext(paidBook, paidChapter, chapter.ChapterUrl, source.InstallationId, source.Revision);
        if (sources.IsCurrent(source)) paidContext = accepted;
        DebugLog.Info(DebugCategories.Novel, "reader", "purchase.state", new
        {
            phase = "pay_accepted",
            sourceId = source.InstallationId,
            chapterUrl = paidChapter.ChapterUrl
        });
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
        await RefreshPurchasedChapterCoreAsync(accepted, source, anchor, owner, ct);
    }, token);

    private async Task RefreshPurchasedChapterCoreAsync(PaidContext paid, NovelSource source, NovelAnchor? anchor,
        CancellationTokenSource owner, CancellationToken ct, bool landAtChapterEnd = false)
    {
        var refreshed = await RefreshPurchaseCatalogAsync(paid, source, ct);
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
        var content = await ContentAsync(refreshed.Book, refreshed.Chapters, refreshed.Chapters[refreshed.ChapterIndex], ct, requiresProcessedContent: true);
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
        (NovelAnchor Anchor, NovelAnchorStrategy Strategy)? preResolved = landAtChapterEnd
            ? (NovelAnchorResolver.RatioAnchor(1, content.Blocks, content.Chapter), NovelAnchorStrategy.Ratio)
            : null;
        CommitContent(ContentEntry(content.Book, refreshed.IdentityKey, refreshed.Chapters, content, anchor),
            refreshed.Chapters, content, restoring: anchor is not null || landAtChapterEnd, preResolved: preResolved);
    }

    private Task Start(Func<CancellationTokenSource, CancellationToken, Task> action, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        CancelRequest(); request?.Dispose(); request = CancellationTokenSource.CreateLinkedTokenSource(token);
        var owner = request!;
        try
        {
            Loading = true;
            LoadError = null;
            Changed?.Invoke(this, EventArgs.Empty);
            var task = work.Run(async ct =>
            {
                try
                {
                    ct.ThrowIfCancellationRequested();
                    if (!ReferenceEquals(owner, request)) return false;
                    var saved = library.Entries.FirstOrDefault(e => e.BookId == Entry.BookId);
                    if (saved is not null)
                    {
                        Entry = Entry with
                        {
                            IdentityKey = Entry.IdentityKey.Length > 0 ? Entry.IdentityKey : saved.IdentityKey,
                            OnShelf = saved.OnShelf,
                            AddedAt = saved.AddedAt,
                            PinnedAt = saved.PinnedAt,
                            Anchor = HasContent ? Entry.Anchor : saved.Anchor,
                            ReadAt = HasContent ? Entry.ReadAt : saved.ReadAt,
                            ContentSignature = HasContent ? Entry.ContentSignature : saved.ContentSignature,
                            ChapterCount = HasContent ? Entry.ChapterCount : saved.ChapterCount
                        };
                    }
                    await action(owner, ct);
                    return true;
                }
                catch (OperationCanceledException) { throw; }
                catch (Exception error)
                {
                    if (ReferenceEquals(owner, request))
                    {
                        LoadError = error switch
                        {
                            BridgeException b => b.Code,
                            NovelSourceCallException { InnerException: BridgeException b } => b.Code,
                            _ => error.Message
                        };
                    }
                    throw;
                }
                finally { if (ReferenceEquals(owner, request)) { Loading = false; Changed?.Invoke(this, EventArgs.Empty); } }
            }, request.Token);
            currentWork = task;
            return task;
        }
        catch
        {
            if (ReferenceEquals(owner, request)) { Loading = false; Changed?.Invoke(this, EventArgs.Empty); }
            throw;
        }
    }
    private void CancelRequest() { request?.Cancel(); Loading = false; }
    public void Cancel() { CancelRequest(); CancelInFlightPrefetches(); ClearNoSourceState(); }
    internal Task RetireAsync() { SelectChapterAsync = null; ConfirmUnknownSourceAsync = null; return PrepareShutdownAsync(); }
    public async Task PrepareShutdownAsync()
    {
        SelectChapterAsync = null; ConfirmUnknownSourceAsync = null; paidContext = null;
        CancelRequest();
        ResetPrefetchAndStream(allowFutureAdmission: false);
        await work.PauseAsync();
        Interlocked.Exchange(ref request, null)?.Dispose();
    }
}
