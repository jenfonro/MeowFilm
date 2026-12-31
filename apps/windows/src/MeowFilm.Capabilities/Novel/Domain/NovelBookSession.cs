using System.IO;
using System.Threading.Channels;
using System.Text.Json;
using System.Security.Cryptography;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;

namespace MeowFilm.Capabilities;

internal sealed class NovelSourceCallException(Exception cause) : Exception(cause.Message, cause) { }

/// <summary>One retained native book identity. Source switching commits only after matching and content succeed.</summary>
public sealed partial class NovelBookSession(NovelSourceService sources, NovelLibrary library, NovelRuleProgram rules, NovelEntry entry)
{
    private sealed record PaidContext(NovelBook Book, NovelChapter Chapter, string OriginalChapterUrl, string InstallationId, long Revision)
    {
        internal bool MatchesChapterUrl(string chapterUrl) =>
            chapterUrl == Chapter.ChapterUrl || chapterUrl == OriginalChapterUrl;
    }
    private sealed record RawContentState(string Title, NovelBlock[] Blocks, string ImageStyle, long? RulesRevision, string? Conversion);
    private sealed record ContentResult(string Title, NovelBlock[] Blocks, string ImageStyle, NovelBook Book, NovelChapter Chapter,
        string RequestedChapterUrl, string RawTitle, NovelBlock[] RawBlocks, long? RulesRevision, string? Conversion, bool Processed);

    private readonly NovelOperationLifetime work = new();
    private readonly SemaphoreSlim progressSerial = new(1, 1);
    private CancellationTokenSource? request;
    private Task currentWork = Task.CompletedTask;
    private NovelAnchor? pendingProgressAnchor;
    private PaidContext? paidContext;
    private RawContentState? rawContent;

    private static bool HasVariable(JsonElement? variable) =>
        variable is { ValueKind: not (JsonValueKind.Null or JsonValueKind.Undefined) };

    public NovelEntry Entry { get; private set; } = entry;
    internal NovelOpenRequest OpenRequest { get; private set; } = new(entry.Book, [], entry.Book.Name);
    public NovelBook Book => Entry.Book;
    public IReadOnlyList<NovelChapter> Chapters { get; private set; } = [];
    public NovelChapter? Chapter { get; private set; }
    public IReadOnlyList<NovelBlock> Blocks { get; private set; } = [];
    public string ContentTitle { get; private set; } = "";
    public string ImageStyle { get; private set; } = "";
    public bool IntroStage { get; private set; } = entry.Anchor is null && entry.ReadAt is null;
    private Task<ContentResult>? introPrefetch;
    public bool HasContent { get; private set; }
    public bool Loading { get; private set; }
    public string? LoadError { get; private set; }
    internal Task CurrentWork => currentWork;
    public bool RestoreByRatio { get; private set; }
    internal bool ConsumeRatioRestore() { bool value = RestoreByRatio; RestoreByRatio = false; return value; }
    public event EventHandler? Changed;
    public Func<IReadOnlyList<NovelChapter>, CancellationToken, Task<int?>>? SelectChapterAsync { get; set; }
    public Func<NovelBook, NovelBook, CancellationToken, Task<bool>>? ConfirmUnknownSourceAsync { get; set; }
    public Action<string>? ReportError { get; set; }

    internal void InvalidateSources(IReadOnlySet<string> retired)
    {
        if (paidContext is { } paid && retired.Contains(paid.InstallationId))
            paidContext = null;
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

    private async Task<(NovelBook Book, NovelChapter[] Chapters, string IdentityKey)> MetadataAsync(NovelBook book, CancellationToken token)
    {
        NovelSource source = await sources.RequireAsync(book, token);
        var detail = book;
        if (source.Actions.Contains("bookInfo", StringComparer.Ordinal))
        {
            try
            {
                var info = await sources.InvokeAsync(source, "bookInfo", detail.Payload(), token);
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
            var toc = await sources.InvokeAsync(source, "toc", detail.Payload(), token);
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

    internal void SetOpenTarget(NovelEntry target, NovelOpenRequest request)
    {
        Cancel(); Entry = target; OpenRequest = request; Chapters = []; Chapter = null; Blocks = []; HasContent = false;
        LoadError = null; IntroStage = target.Anchor is null && target.ReadAt is null; rawContent = null; introPrefetch = null;
    }

    public Task InitialOpenAsync(NovelOpenRequest request, bool allowAutoSwitch,
        Func<CancellationToken, IAsyncEnumerable<IReadOnlyList<NovelBook>>> streamCandidates, CancellationToken token = default) => Start(async (owner, ct) =>
    {
        if (Entry.Anchor is not null || Entry.ReadAt is not null)
        {
            IntroStage = false;
            await LoadMetadataCoreAsync(owner, ct);
            int? index = await MatchAsync(Chapters, Entry.Anchor, "initial_open", ct);
            if (index is null) throw new OperationCanceledException(ct);
            await ReadCoreAsync(index.Value, Entry.Anchor, owner, ct, restoringHistory: true);
            return;
        }
        try
        {
            var prepared = await PrepareInitialAsync(Book, owner, ct);
            if (CommitInitial(prepared, owner)) await SaveInitialShelfMetadataAsync(owner, ct);
        }
        catch (OperationCanceledException) { throw; }
        catch (NovelSourceCallException) when (allowAutoSwitch && IntroStage && Entry.Anchor is null && Entry.ReadAt is null)
        {
            using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
            budget.CancelAfter(TimeSpan.FromSeconds(20));
            var tried = new HashSet<string>(StringComparer.Ordinal) { request.PrimaryBook.SourceIdentity };
            var candidates = Channel.CreateBounded<NovelBook>(3);
            InitialPreparation? winner = null;
            async Task QueueCandidatesAsync()
            {
                async Task EnqueueAsync(IReadOnlyList<NovelBook> batch)
                {
                    foreach (var book in batch)
                    {
                        budget.Token.ThrowIfCancellationRequested();
                        await candidates.Writer.WriteAsync(book, budget.Token);
                    }
                }
                try
                {
                    await EnqueueAsync(request.FrozenCandidatesSnapshot);
                    await foreach (var batch in streamCandidates(budget.Token).WithCancellation(budget.Token))
                        await EnqueueAsync(batch);
                }
                finally { candidates.Writer.TryComplete(); }
            }
            async Task ProbeAsync()
            {
                await foreach (var book in candidates.Reader.ReadAllAsync(budget.Token))
                {
                    budget.Token.ThrowIfCancellationRequested();
                    var source = sources.Sources.FirstOrDefault(value => value.InstallationId == book.InstallationId);
                    if (source is null || source.Revision != book.Revision || !sources.IsCurrent(source)) continue;
                    lock (tried) if (!tried.Add(book.SourceIdentity)) continue;
                    InitialPreparation prepared;
                    try { prepared = await PrepareInitialAsync(book, owner, budget.Token); }
                    catch (NovelSourceCallException) { continue; }
                    catch (OperationCanceledException) { throw; }
                    catch { budget.Cancel(); throw; }
                    budget.Token.ThrowIfCancellationRequested();
                    if (Interlocked.CompareExchange(ref winner, prepared, null) is null) budget.Cancel();
                    return;
                }
            }
            try { await Task.WhenAll(ProbeAsync(), ProbeAsync(), ProbeAsync(), QueueCandidatesAsync()); }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested && budget.IsCancellationRequested) { }
            ct.ThrowIfCancellationRequested();
            if (winner is not null)
            {
                if (CommitInitial(winner, owner)) await SaveInitialShelfMetadataAsync(owner, ct);
                return;
            }
            throw;
        }
    }, token);

    private sealed record InitialPreparation(NovelBook Book, NovelChapter[] Chapters, string IdentityKey);

    private async Task<InitialPreparation> PrepareInitialAsync(NovelBook book, CancellationTokenSource owner, CancellationToken ct)
    {
        var prepared = await MetadataAsync(book, ct);
        if (prepared.Chapters.Length == 0) throw new NovelSourceCallException(new InvalidDataException("EMPTY_TOC"));
        ct.ThrowIfCancellationRequested();
        if (!ReferenceEquals(owner, request)) throw new OperationCanceledException(ct);
        return new(prepared.Book, prepared.Chapters, prepared.IdentityKey);
    }

    private bool CommitInitial(InitialPreparation prepared, CancellationTokenSource owner)
    {
        if (!ReferenceEquals(owner, request)) return false;
        Entry = Entry with { Book = prepared.Book, IdentityKey = prepared.IdentityKey, ChapterCount = prepared.Chapters.Length };
        OpenRequest = OpenRequest with { PrimaryBook = prepared.Book };
        Chapters = prepared.Chapters;
        introPrefetch = work.Run(ct => ContentAsync(prepared.Book, prepared.Chapters, prepared.Chapters[0], ct,
            requiresProcessedContent: false));
        Changed?.Invoke(this, EventArgs.Empty);
        return true;
    }

    private async Task SaveInitialShelfMetadataAsync(CancellationTokenSource owner, CancellationToken token)
    {
        if (ReferenceEquals(owner, request) && Entry.OnShelf && library.Entries.Any(entry => entry.BookId == Entry.BookId))
            await library.SaveMetadataAsync(Entry, token);
    }

    internal void ShowIntro() { IntroStage = true; Changed?.Invoke(this, EventArgs.Empty); }

    public Task LoadMetadataAsync(CancellationToken token = default) => Start(LoadMetadataCoreAsync, token);
    private async Task LoadMetadataCoreAsync(CancellationTokenSource owner, CancellationToken ct)
    {
        var source = await sources.RequireAsync(Book, ct);
        NovelBook nextBook;
        NovelChapter[] nextChapters;
        string nextKey;
        if (AcceptedPurchase(Book, source) is { } paid)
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
            content = await ContentAsync(nextBook, nextChapters, nextChapters[index.Value], ct, requiresProcessedContent: true);
            ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
            next = ContentEntry(content.Book, nextKey, nextChapters, content, anchor);
        }
        if (library.Entries.Any(e => e.BookId == Entry.BookId))
            await library.SaveMetadataAsync(next with { Book = nextBook }, ct);
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
        if (content is not null) CommitContent(next, nextChapters, content, restoring: anchor is not null);
        else { Chapters = nextChapters; Entry = next; }
        if (IntroStage) Changed?.Invoke(this, EventArgs.Empty);
    }

    public Task ReadAsync(int index, NovelAnchor? anchor = null, CancellationToken token = default) =>
        Start((owner, ct) => ReadCoreAsync(index, anchor, owner, ct), token);
    internal Task ReadChapterEndAsync(int index, CancellationToken token = default) =>
        Start((owner, ct) => ReadCoreAsync(index, null, owner, ct, landAtChapterEnd: true), token);
    private async Task ReadCoreAsync(int index, NovelAnchor? anchor, CancellationTokenSource owner, CancellationToken ct,
        bool restoringHistory = false, bool landAtChapterEnd = false)
    {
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

        if (index == 0 && anchor is null && enteringFromIntro && introPrefetch is { IsFaulted: false, IsCanceled: false } warming)
        {
            var prefetched = await warming.WaitAsync(ct);
            ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
            CommitContent(ContentEntry(prefetched.Book, Entry.IdentityKey, Chapters, prefetched, null), Chapters, prefetched, false);
            introPrefetch = null;
            await SaveCommittedProgressAsync();
            return;
        }
        await sources.EnsureReadyAsync(ct);
        introPrefetch = null;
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
        if (refresh)
        {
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
        var result = await ContentAsync(book, chapters, chapters[index], ct, requiresProcessedContent: false);
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;
        var entry = ContentEntry(result.Book, key, chapters, result, anchor);
        (NovelAnchor Anchor, NovelAnchorStrategy Strategy)? preResolved = landAtChapterEnd
            ? (NovelAnchorResolver.RatioAnchor(1, result.Blocks, result.Chapter), NovelAnchorStrategy.Ratio)
            : null;
        CommitContent(entry, chapters, result, restoring: anchor is not null || landAtChapterEnd, preResolved: preResolved);
        await SaveCommittedProgressAsync();
    }

    public Task ContinueAsync(CancellationToken token = default) => Start(async (owner, ct) =>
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
        bool requiresProcessedContent)
    {
        NovelSource source = await sources.RequireAsync(book, token);
        JsonElement value;
        NovelBlock[] blocks;
        string title;
        NovelChapter resolvedChapter;
        try
        {
            value = await sources.InvokeAsync(source, "content", book.Payload(chapter, chapters), token);
            blocks = NovelJson.Decode<NovelBlock[]>(value.GetProperty("blocks"));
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
                code = error is BridgeException bridge ? bridge.Code : error.GetType().Name
            }, error: error);
            ReportError?.Invoke(FormatRuleError(error));
            return new(title, blocks, NovelJson.Text(value, "imageStyle"), updatedBook, resolvedChapter,
                chapter.ChapterUrl, title, blocks, RulesRevision: null, Conversion: null, Processed: false);
        }
    }

    private static bool IsSwitchableSourceFailure(Exception error) => error switch
    {
        OperationCanceledException or MeowFilm.Platform.Storage.StorageException or ObjectDisposedException => false,
        InvalidOperationException { Message: "SHUTTING_DOWN" } => false,
        BridgeException { Code: "CANCELLED" or "CLOSED" or "STORAGE_ERROR" or "CORRUPT_STORAGE" or "STALE_SOURCE" or "SOURCE_DISABLED" or "SOURCE_NOT_FOUND" } => false,
        BridgeException { Code: "TIMEOUT" or "NETWORK_ERROR" or "HTTP_ERROR" or "SCRIPT_ERROR" or "RULE_ERROR" or "NOT_FOUND" or "UNAUTHORIZED" } => true,
        _ => false
    };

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

        Entry = next with { Anchor = resolvedAnchor };
        Chapters = chapters.Select(c => c.Index == content.Chapter.Index ? content.Chapter : c).ToArray();
        Chapter = content.Chapter;
        Blocks = content.Blocks;
        ContentTitle = content.Title;
        ImageStyle = content.ImageStyle;
        HasContent = true; IntroStage = false;
        rawContent = new RawContentState(content.RawTitle, content.RawBlocks, content.ImageStyle, content.RulesRevision, content.Conversion);
    }

    private static string Signature(IReadOnlyList<NovelBlock> blocks) =>
        Convert.ToHexString(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(blocks, NovelJson.Options)));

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
        ContentTitle = clean.Title; Blocks = clean.Blocks;
        rawContent = new RawContentState(raw.Title, raw.Blocks, raw.ImageStyle, clean.RulesRevision, clean.Conversion);
    }

    public Task SwitchSourceAsync(NovelBook candidate, CancellationToken token = default, bool confirmedUnknown = false, Func<NovelBook, NovelBook, CancellationToken, Task<bool>>? confirmUnknown = null) => Start(async (owner, ct) =>
    {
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
            if (CommitInitial(new(next.Book, next.Chapters, next.IdentityKey), owner)) await SaveInitialShelfMetadataAsync(owner, ct);
            return;
        }
        var anchor = Entry.Anchor ?? new();
        int? index = await MatchAsync(next.Chapters, anchor, "switch_source", ct);
        if (index is null) throw new OperationCanceledException(ct);
        var chapter = next.Chapters[index.Value];
        var result = await ContentAsync(next.Book, next.Chapters, chapter, ct, requiresProcessedContent: true);
        ct.ThrowIfCancellationRequested(); if (!ReferenceEquals(owner, request)) return;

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
                var cached = await library.ReadCandidateCacheAsync(next.IdentityKey, sources.Sources, ct);
                var known = await rules.SourceCandidatesAsync(cached.Append(next.Book), next.Book, ct);
                var acceptedKeys = known.Candidates.Where(candidate => candidate.SameBook && !candidate.NeedsConfirmation)
                    .Select(candidate => candidate.InstallationId + "\n" + candidate.BookUrl).ToHashSet(StringComparer.Ordinal);
                var accepted = cached.Append(next.Book).Where(book => acceptedKeys.Contains(book.SourceIdentity)).ToArray();
                await library.SaveCandidateCacheAsync(next.IdentityKey, accepted, sources.Sources, ct);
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
                var next = CurrentEntry() with { Anchor = anchor, ReadAt = DateTimeOffset.UtcNow, ChapterCount = Chapters.Count };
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
        Cancel(); request?.Dispose(); request = CancellationTokenSource.CreateLinkedTokenSource(token);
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
                    var loaded = await library.ReadEntryAsync(Entry, ct);
                    ct.ThrowIfCancellationRequested();
                    if (!ReferenceEquals(owner, request)) return false;
                    Entry = loaded with
                    {
                        Book = Entry.Book,
                        Anchor = HasContent ? Entry.Anchor : loaded.Anchor,
                        ReadAt = HasContent ? Entry.ReadAt : loaded.ReadAt,
                        ContentSignature = HasContent ? Entry.ContentSignature : loaded.ContentSignature,
                        ChapterCount = HasContent ? Entry.ChapterCount : loaded.ChapterCount
                    };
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
    public void Cancel() { request?.Cancel(); Loading = false; }
    internal Task RetireAsync() { SelectChapterAsync = null; ConfirmUnknownSourceAsync = null; return PrepareShutdownAsync(); }
    public async Task PrepareShutdownAsync()
    {
        SelectChapterAsync = null; ConfirmUnknownSourceAsync = null; paidContext = null;
        Cancel();
        await work.PauseAsync();
        Interlocked.Exchange(ref request, null)?.Dispose();
    }
}
