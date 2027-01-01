using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using System.Text.Json;
using MeowFilm.Capabilities.Library;
using MeowFilm.Core;
using MeowFilm.Core.Debug;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed class NovelLibraryChangeEventArgs(bool entries = false, bool appearance = false, bool rules = false, IReadOnlyList<string>? changedBookIds = null) : EventArgs
{
    internal bool Entries => entries;
    internal bool Appearance => appearance;
    internal bool Rules => rules;
    internal IReadOnlyList<string> ChangedBookIds => changedBookIds ?? [];
}

/// <summary>Native shelf, history, appearance and user rules. Never stores source definitions or cookies.</summary>
public sealed class NovelLibrary(IStorageDatabase database, IStorageDatabase cacheDatabase)
{
    public const string StorageOwner = "novel.library.v1";
    private static readonly HashSet<string> StandardBookFields = new(StringComparer.Ordinal)
    {
        "installationId", "revision", "bookUrl", "name", "author", "coverUrl", "intro", "tocUrl", "latestChapterTitle"
    };
    private NovelEntry[]? entries;
    private NovelAppearance? appearance;
    private NovelAppearance? readingAppearance;
    private readonly object appearanceGate = new();
    private bool appearancePending;
    private long appearanceEditedAt;
    private NovelRule[]? rules;
    public IReadOnlyList<NovelSearchCleanRule> SearchCleanRules { get; private set; } = [];
    private long rulesRevision;
    private bool initialized;
    private readonly SemaphoreSlim serial = new(1, 1);
    private readonly NovelOperationLifetime work = new();
    public IReadOnlyList<NovelEntry> Entries => entries ?? [];
    public NovelAppearance Appearance { get { lock (appearanceGate) return appearance ?? new(); } }
    internal NovelAppearance ReadingAppearance { get { lock (appearanceGate) return readingAppearance ??= Appearance.ForReading(); } }
    public IReadOnlyList<NovelRule> Rules => rules ?? [];
    internal long RulesRevision => rulesRevision;
    public event EventHandler? Changed;
    internal IEnumerable<NovelEntry> OrderedShelfEntries() => Entries
        .Where(e => e.OnShelf)
        .OrderByDescending(e => e.PinnedAt is not null)
        .ThenByDescending(e => e.PinnedAt)
        .ThenByDescending(e => e.ReadAt ?? e.AddedAt)
        .ThenBy(e => e.Book.Name, StringComparer.CurrentCulture);
    internal IEnumerable<NovelEntry> OrderedHistoryEntries() => Entries
        .Where(e => e.ReadAt is not null)
        .OrderByDescending(e => e.ReadAt);

    public Task InitializeAsync(CancellationToken token = default) => work.Run(async ct =>
    {
        await serial.WaitAsync(ct);
        try { await LoadAsync(ct); return true; }
        finally { serial.Release(); }
    }, token);

    private async Task LoadAsync(CancellationToken token)
    {
        if (initialized) return;
        var (loadedRecords, loadedAppearance, loadedRules) = await database.ReadSnapshotAsync(NovelLibraryStore.LoadAll, token);
        SearchCleanRules = await database.ReadSnapshotAsync(NovelLibraryStore.ReadSearchRules, token);
        entries = loadedRecords.Select(FromRecord).ToArray();
        lock (appearanceGate) { appearance = loadedAppearance; readingAppearance = null; }
        rules = loadedRules; rulesRevision++;
        initialized = true;
        Changed?.Invoke(this, new NovelLibraryChangeEventArgs(appearance: true, rules: true));
    }

    internal async Task<IReadOnlyList<NovelBook>> ReadCandidateCacheAsync(string identityKey, IReadOnlyList<NovelSource> currentSources, CancellationToken token, string? primaryInstallationId = null)
    {
        var records = await cacheDatabase.ReadSnapshotAsync(db => NovelBookCandidateCacheStore.Read(db, identityKey), token);
        var sourceById = currentSources.Where(source => source.Enabled &&
            (source.CanSearch || source.InstallationId == primaryInstallationId))
            .ToDictionary(source => source.InstallationId, StringComparer.Ordinal);
        return records.Where(record => sourceById.TryGetValue(record.InstallationId, out var source) && source.Revision == record.Revision)
            .Select(FromBookRecord).ToArray();
    }

    internal Task<IReadOnlyList<NovelBook>> SaveCandidateCacheAsync(string identityKey, IReadOnlyList<NovelBook> incoming,
        IReadOnlyList<NovelSource> currentSources, CancellationToken token, string? primaryInstallationId = null) => cacheDatabase.WriteAsync(db =>
    {
        var sourceById = currentSources.Where(source => source.Enabled &&
            (source.CanSearch || source.InstallationId == primaryInstallationId))
            .ToDictionary(source => source.InstallationId, StringComparer.Ordinal);
        var books = NovelBookCandidateCacheStore.Read(db, identityKey)
            .Where(record => sourceById.TryGetValue(record.InstallationId, out var source) && source.Revision == record.Revision)
            .Select(FromBookRecord).ToList();
        var positions = books.Select((book, index) => (book.SourceIdentity, index)).ToDictionary(item => item.SourceIdentity, item => item.index, StringComparer.Ordinal);
        foreach (var book in incoming)
        {
            if (!sourceById.TryGetValue(book.InstallationId, out var source) || source.Revision != book.Revision) continue;
            if (positions.TryGetValue(book.SourceIdentity, out var index)) books[index] = book;
            else { positions.Add(book.SourceIdentity, books.Count); books.Add(book); }
        }
        NovelBookCandidateCacheStore.Replace(db, identityKey, books.Select(ToBookRecord).ToArray());
        return (IReadOnlyList<NovelBook>)books.ToArray();
    }, token);

    internal async Task<NovelEntry> ReadEntryAsync(NovelEntry entry, CancellationToken token)
    {
        var record = await database.ReadSnapshotAsync(db => NovelLibraryStore.FindEntry(db, entry.BookId), token);
        return record is null ? entry : FromRecord(record);
    }

    private static void Validate(NovelEntry entry)
    {
        bool validAnchor = (entry.Anchor is null) == (entry.ReadAt is null) &&
            (entry.Anchor is null ||
             (!string.IsNullOrEmpty(entry.Anchor.ChapterUrl) && entry.Anchor.ChapterTitle is not null &&
              entry.Anchor.ChapterIndex >= 0 && entry.Anchor.BlockIndex >= 0 && entry.Anchor.Utf16Offset >= 0 &&
              double.IsFinite(entry.Anchor.Ratio) && entry.Anchor.Ratio is >= 0 and <= 1 &&
              double.IsFinite(entry.Anchor.SublineRatio) && entry.Anchor.SublineRatio is >= 0 and <= 1 &&
              entry.ReadAt!.Value.ToUnixTimeMilliseconds() > 0));
        bool valid = !string.IsNullOrEmpty(entry.BookId) && entry.IdentityKey is not null && entry.Book is { } book &&
            !string.IsNullOrEmpty(book.InstallationId) && !string.IsNullOrEmpty(book.BookUrl) && book.Revision > 0 &&
            book.Name is not null && book.Author is not null && book.CoverUrl is not null && book.Intro is not null &&
            book.TocUrl is not null && book.LatestChapterTitle is not null && entry.ContentSignature is not null && entry.ChapterCount >= 0 &&
            validAnchor;
        if (!valid) throw new StorageException(StorageError.InvalidRequest);
    }
    private static void ValidateAppearance(NovelAppearance value)
    {
        bool valid = value is not null &&
            value.Mode is "cover" or "slide" or "none" or "scroll" &&
            NovelAppearance.ValidSize(value.FontSize) &&
            value.FontWeight is >= 100 and <= 900 && double.IsFinite(value.AnimateMs) && value.AnimateMs is >= 0 and <= 500 &&
            double.IsFinite(value.Brightness) && value.Brightness is >= 0.3 and <= 1.0 &&
            NovelAppearance.ValidFamily(value.FontFamily) &&
            NovelAppearance.ValidLineHeight(value.FontSize, value.LineHeight) &&
            double.IsFinite(value.ParagraphSpacing) && value.ParagraphSpacing >= 0 &&
            double.IsFinite(value.Margin) && value.Margin >= 0 && double.IsFinite(value.Margin * 2) &&
            double.IsFinite(value.TopMargin) && value.TopMargin >= 0 &&
            double.IsFinite(value.BottomMargin) && value.BottomMargin >= 0 &&
            double.IsFinite(value.ContentWidth) && value.ContentWidth > 0 &&
            value.Conversion is "none" or "simplified" or "traditional" &&
            value.Theme >= 0 && value.Theme < NovelAppearance.Themes.Length &&
            (value.StageColor == "" || NovelAppearance.TryParseColor(value.StageColor, out _, out _, out _, out _)) &&
            (value.PopupColor == "" || NovelAppearance.TryParseColor(value.PopupColor, out _, out _, out _, out _)) &&
            NovelAppearance.TryParseColor(value.Foreground, out _, out _, out _, out _) &&
            NovelAppearance.TryParseColor(value.Background, out _, out _, out _, out _) &&
            double.IsFinite(value.AutoSpeed) && value.AutoSpeed is >= 1 and <= 10 &&
            value.AutoReadMode is "paged" or "scroll" &&
            value.SearchConcurrency >= 1 &&
            value.AutoSwitchConcurrency >= 1 &&
            value.ClickAreaMode is "three-zone" or "nine-grid" &&
            value.ClickZones is not null && value.ClickZones.AllValid();
        if (!valid) throw new StorageException(StorageError.InvalidRequest);
    }
    private static void ValidateRules(IReadOnlyList<NovelRule> rules)
    {
        if (rules.Any(r => string.IsNullOrEmpty(r.Id) || r.Name is null || r.Group is null || string.IsNullOrEmpty(r.Pattern) ||
            r.Replacement is null || r.Scope is null || r.ExcludeScope is null || r.TimeoutMillisecond is <= 0 or > 3000) ||
            rules.Select(r => r.Id).Distinct(StringComparer.Ordinal).Count() != rules.Count)
            throw new StorageException(StorageError.InvalidRequest);
    }

    private static NovelEntry FromRecord(NovelEntryRecord record)
    {
        var book = FromBookRecord(record.Book);
        return new NovelEntry(
            record.BookId,
            record.IdentityKey,
            book,
            record.OnShelf,
            record.AddedAtMs is { } added ? DateTimeOffset.FromUnixTimeMilliseconds(added) : null,
            record.PinnedAtMs is { } pinned ? DateTimeOffset.FromUnixTimeMilliseconds(pinned) : null,
            record.ReadAtMs is { } readAt ? DateTimeOffset.FromUnixTimeMilliseconds(readAt) : null,
            record.Anchor,
            record.ChapterCount,
            record.ContentSignature);
    }

    internal static NovelBook FromBookRecord(NovelBookRecord record)
    {
        var data = record.Extras is { Kind: StorageValueKind.Object, ObjectFields.Count: > 0 } extras
            ? StorageValueJson.ToJsonElement(extras) : default;
        return new NovelBook(record.InstallationId, record.Revision, record.BookUrl, record.Name, record.Author,
            record.CoverUrl, record.Intro, record.TocUrl, record.LatestChapterTitle, data);
    }

    internal static NovelBookRecord ToBookRecord(NovelBook bookValue)
    {
        bookValue = bookValue.WithoutTransientTocHtml();
        StorageValue? extras = null;
        if (bookValue.Data.ValueKind == JsonValueKind.Object)
        {
            List<StorageValueField>? fields = null;
            foreach (var prop in bookValue.Data.EnumerateObject())
            {
                if (StandardBookFields.Contains(prop.Name)) continue;
                fields ??= [];
                fields.Add(new StorageValueField(prop.Name, StorageValueJson.FromJsonElement(prop.Value)));
            }
            if (fields is { Count: > 0 })
                extras = StorageValue.FromObject(fields);
        }
        return new NovelBookRecord(
            bookValue.InstallationId,
            bookValue.Revision,
            bookValue.BookUrl,
            bookValue.Name,
            bookValue.Author,
            bookValue.CoverUrl,
            bookValue.Intro,
            bookValue.TocUrl,
            bookValue.LatestChapterTitle,
            extras);
    }

    private static NovelEntryRecord ToRecord(NovelEntry entry)
    {
        var book = ToBookRecord(entry.Book);
        return new NovelEntryRecord(
            entry.BookId,
            entry.IdentityKey,
            book,
            entry.OnShelf,
            entry.AddedAt?.ToUnixTimeMilliseconds(),
            entry.PinnedAt?.ToUnixTimeMilliseconds(),
            entry.ReadAt?.ToUnixTimeMilliseconds(),
            entry.Anchor,
            entry.ChapterCount,
            entry.ContentSignature);
    }

    private Task EditEntry(string id, Func<NovelEntry?, NovelEntry?> edit, CancellationToken token) => work.Run(async ct =>
    {
        await serial.WaitAsync(ct);
        try
        {
            if (!initialized) await LoadAsync(ct);
            var result = await database.WriteAsync(db =>
            {
                NovelEntryRecord? currentRecord = NovelLibraryStore.FindEntry(db, id);
                NovelEntry? current = currentRecord is null ? null : FromRecord(currentRecord);
                var next = edit(current);
                if (next is not null)
                {
                    Validate(next);
                    if (next.BookId != id) throw new StorageException(StorageError.InvalidRequest);
                }
                var nextRecord = next is null ? null : ToRecord(next);
                if (NovelLibraryStore.EntryEquals(nextRecord, currentRecord) &&
                    (nextRecord is null || NovelLibraryStore.FindConflictingEntries(db, nextRecord).Length == 0))
                    return (Changed: false, Entry: next, RemovedIds: Array.Empty<string>());
                if (nextRecord is null)
                {
                    if (!NovelLibraryStore.DeleteEntry(db, id))
                        return (Changed: false, Entry: null, RemovedIds: Array.Empty<string>());
                    db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                    return (Changed: true, Entry: null, RemovedIds: Array.Empty<string>());
                }
                var (savedRecord, removedIds) = NovelLibraryStore.UpsertEntry(db, nextRecord);
                var savedEntry = FromRecord(savedRecord);
                db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                return (Changed: true, Entry: savedEntry, RemovedIds: removedIds);
            }, ct);
            if (result.Changed)
            {
                SyncOutboxHelper.NotifyCommitted("novel_book", id);
                if (entries is not null)
                {
                    var removed = result.RemovedIds.Length > 0 ? result.RemovedIds.ToHashSet(StringComparer.Ordinal) : null;
                    var remaining = entries.Where(e => e.BookId != id && (removed is null || !removed.Contains(e.BookId)));
                    entries = result.Entry is null ? remaining.ToArray() : remaining.Append(result.Entry).ToArray();
                }
                Changed?.Invoke(this, new NovelLibraryChangeEventArgs(entries: true,
                    changedBookIds: result.RemovedIds.Concat(result.Entry is null ? [] : [result.Entry.BookId]).ToArray()));
            }
            return true;
        }
        finally { serial.Release(); }
    }, token);

    public NovelEntry? Find(NovelBook book, string key)
    {
        var exact = Entries.Where(e => e.Book.SourceIdentity == book.SourceIdentity).ToArray();
        if (exact.Length == 1) return exact[0];
        if (exact.Length > 1)
        {
            DebugLog.Warn(DebugCategories.Novel, "library", "find.multiple_exact", new
            {
                sourceIdentity = book.SourceIdentity,
                matchCount = exact.Length
            });
            return SelectPreferred(exact);
        }
        if (key.Length == 0) return null;
        var byIdentity = Entries.Where(e => e.IdentityKey == key).ToArray();
        if (byIdentity.Length <= 1) return byIdentity.FirstOrDefault();
        DebugLog.Warn(DebugCategories.Novel, "library", "find.multiple_identity", new
        {
            identityKey = key,
            bookName = book.Name,
            matchCount = byIdentity.Length
        });
        return SelectPreferred(byIdentity);
    }
    private static NovelEntry SelectPreferred(NovelEntry[] matches) => matches
        .OrderByDescending(e => e.OnShelf)
        .ThenByDescending(e => e.ReadAt ?? DateTimeOffset.MinValue)
        .ThenByDescending(e => e.AddedAt ?? DateTimeOffset.MinValue)
        .ThenBy(e => e.BookId, StringComparer.Ordinal)
        .First();
    public Task SaveSearchCleanRulesAsync(IReadOnlyList<NovelSearchCleanRule> values, CancellationToken token = default) => work.Run(async ct =>
    {
        await serial.WaitAsync(ct);
        try
        {
            if (!initialized) await LoadAsync(ct);
            await database.WriteAsync(db =>
            {
                NovelLibraryStore.SaveSearchRules(db, values);
                db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                return true;
            }, ct);
            SearchCleanRules = values.ToArray();
            Changed?.Invoke(this, new NovelLibraryChangeEventArgs(rules: true));
            return true;
        }
        finally { serial.Release(); }
    }, token);

    public Task RecordReadingAsync(NovelEntry entry, CancellationToken token = default) => EditEntry(entry.BookId, current =>
        current is null ? entry : entry with { OnShelf = current.OnShelf, AddedAt = current.AddedAt, PinnedAt = current.PinnedAt }, token);
    public Task SaveMetadataAsync(NovelEntry entry, CancellationToken token = default) => EditEntry(entry.BookId, current =>
        current is null ? null : current with { Book = entry.Book, IdentityKey = entry.IdentityKey, ChapterCount = entry.ChapterCount }, token);
    public Task ToggleShelfAsync(NovelEntry entry, CancellationToken token = default) => EditEntry(entry.BookId, current =>
    {
        if (current is null) return entry with { OnShelf = true, AddedAt = DateTimeOffset.UtcNow, PinnedAt = null, ReadAt = null, Anchor = null };
        var next = current with { OnShelf = !current.OnShelf, AddedAt = current.OnShelf ? null : DateTimeOffset.UtcNow,
            PinnedAt = current.OnShelf ? null : current.PinnedAt };
        return next.OnShelf || next.ReadAt is not null ? next : null;
    }, token);
    public Task ClearHistoryAsync(CancellationToken token = default) => work.Run(async ct =>
    {
        await serial.WaitAsync(ct);
        try
        {
            var result = await database.WriteAsync(db =>
            {
                var deletedIds = db.Query("SELECT book_id FROM novel_books WHERE on_shelf = 0", r => r.GetString(0));
                var updatedIds = db.Query("SELECT p.book_id FROM novel_progress p INNER JOIN novel_books b ON b.book_id = p.book_id WHERE b.on_shelf = 1", r => r.GetString(0));
                int deletedProgress = db.Execute("DELETE FROM novel_progress");
                int deletedBooks = db.Execute("DELETE FROM novel_books WHERE on_shelf = 0");
                bool any = deletedProgress > 0 || deletedBooks > 0;
                if (any)
                {
                    foreach (var bookId in deletedIds) SyncOutboxHelper.EnqueueInTransaction(db, "novel_book", bookId, "delete", availableAtMs: 0);
                    foreach (var bookId in updatedIds) SyncOutboxHelper.EnqueueInTransaction(db, "novel_book", bookId, "upsert", availableAtMs: 0);
                    db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                }
                var (records, _, _) = NovelLibraryStore.LoadAll(db);
                return (Changed: any, Entries: records.Select(FromRecord).ToArray());
            }, ct);
            if (result.Changed)
            {
                SyncOutboxHelper.NotifyCommitted("novel_book", "");
                entries = result.Entries;
                Changed?.Invoke(this, new NovelLibraryChangeEventArgs(entries: true));
            }
            return true;
        }
        finally { serial.Release(); }
    }, token);

    public Task UpdateAppearanceAsync(Func<NovelAppearance, NovelAppearance> update, CancellationToken token = default) =>
        UpdateAppearanceCoreAsync(update, debounce: false, token);

    internal Task UpdateAppearanceDebouncedAsync(Func<NovelAppearance, NovelAppearance> update, CancellationToken token = default) =>
        UpdateAppearanceCoreAsync(update, debounce: true, token);

    private Task UpdateAppearanceCoreAsync(Func<NovelAppearance, NovelAppearance> update, bool debounce, CancellationToken token) => work.Run(async ct =>
    {
        if (!initialized)
        {
            await serial.WaitAsync(ct);
            try { await LoadAsync(ct); }
            finally { serial.Release(); }
        }
        bool changed;
        lock (appearanceGate)
        {
            var next = update(Appearance);
            ValidateAppearance(next);
            changed = !Equals(appearance, next);
            if (changed)
            {
                appearance = next;
                readingAppearance = null;
                appearancePending = true;
                appearanceEditedAt = System.Diagnostics.Stopwatch.GetTimestamp();
            }
        }
        if (changed) Changed?.Invoke(this, new NovelLibraryChangeEventArgs(appearance: true));
        if (debounce)
        {
            // Admitted edits survive presentation cancellation; only the idle interval is coalesced.
            await Task.Delay(TimeSpan.FromMilliseconds(180));
            lock (appearanceGate)
                if (System.Diagnostics.Stopwatch.GetElapsedTime(appearanceEditedAt).TotalMilliseconds < 180) return true;
        }
        await FlushPendingAppearanceCoreAsync();
        return true;
    }, token);

    internal Task FlushPendingAppearanceAsync() => work.Run(async _ =>
    {
        await FlushPendingAppearanceCoreAsync();
        return true;
    });

    private async Task FlushPendingAppearanceCoreAsync()
    {
        await serial.WaitAsync();
        try
        {
            while (true)
            {
                NovelAppearance snapshot;
                lock (appearanceGate)
                {
                    if (!appearancePending) return;
                    snapshot = Appearance;
                }
                bool appearanceWritten = await database.WriteAsync(db =>
                {
                    var current = NovelLibraryStore.ReadAppearance(db) ?? new NovelAppearance();
                    if (Equals(current, snapshot)) return false;
                    NovelLibraryStore.SaveAppearance(db, snapshot);
                    db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                    return true;
                }, CancellationToken.None);
                if (appearanceWritten) SyncOutboxHelper.NotifyCommitted("novel_settings", "singleton");
                lock (appearanceGate)
                {
                    // A completed write never replaces a newer preview.
                    if (ReferenceEquals(appearance, snapshot)) appearancePending = false;
                    if (!appearancePending) return;
                }
            }
        }
        finally { serial.Release(); }
    }

    public Task SaveRulesAsync(IReadOnlyList<NovelRule> rules, CancellationToken token = default) =>
        UpdateRulesAsync(_ => rules, token);

    private Task UpdateRulesAsync(Func<IReadOnlyList<NovelRule>, IReadOnlyList<NovelRule>> update, CancellationToken token) => work.Run(async ct =>
    {
        await serial.WaitAsync(ct);
        try
        {
            if (!initialized) await LoadAsync(ct);
            var values = update(Rules).OrderBy(rule => rule.Order).ToArray();
            ValidateRules(values);
            if (initialized && this.rules is not null && NovelLibraryStore.RulesEqual(this.rules, values)) return true;
            bool changed = await database.WriteAsync(db =>
            {
                var previous = initialized && this.rules is not null ? this.rules : NovelLibraryStore.ReadRules(db);
                if (NovelLibraryStore.RulesEqual(previous, values)) return false;
                NovelLibraryStore.ReplaceRules(db, previous, values);
                db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                return true;
            }, ct);
            this.rules = values;
            if (changed)
            {
                SyncOutboxHelper.NotifyCommitted("novel_settings", "singleton");
                rulesRevision++;
                Changed?.Invoke(this, new NovelLibraryChangeEventArgs(rules: true));
            }
            return true;
        }
        finally { serial.Release(); }
    }, token);

    /// <summary>G6-fix2 explicit release after awaiting SaveProgress on leave/deactivate.</summary>
    public async Task ReleaseReadingOutboxAsync(string? bookId, CancellationToken token = default)
    {
        if (string.IsNullOrEmpty(bookId)) return;
        await SyncOutboxHelper.ReleasePendingThrottleAsync(database, "novel_book", bookId, token).ConfigureAwait(false);
        SyncOutboxHelper.NotifyCommitted("novel_book", bookId);
    }

    /// <summary>Reloads in-memory library state after remote sync writes under isApplyingRemote.</summary>
    public Task ReloadAfterSyncAsync(CancellationToken token = default) => work.Run(async ct =>
    {
        await serial.WaitAsync(ct);
        try
        {
            var (loadedRecords, loadedAppearance, loadedRules) = await database.ReadSnapshotAsync(NovelLibraryStore.LoadAll, ct);
            entries = loadedRecords.Select(FromRecord).ToArray();
            lock (appearanceGate) { appearance = loadedAppearance; readingAppearance = null; appearancePending = false; }
            rules = loadedRules; rulesRevision++;
            initialized = true;
            Changed?.Invoke(this, new NovelLibraryChangeEventArgs(entries: true, appearance: true, rules: true));
            return true;
        }
        finally { serial.Release(); }
    }, token);

    /// <summary>Applies a remote novel_book sync record (shelf, reading progress, and variables) under isApplyingRemote.</summary>
    public Task ApplyRemoteBookAsync(string bookId, JsonElement? payload, bool deleted, long afterSeq = 0, bool forceOverwrite = false, CancellationToken token = default) => work.Run(async ct =>
    {
        await serial.WaitAsync(ct);
        try
        {
            if (!initialized) await LoadAsync(ct);
            var result = await database.WriteAsync(db =>
            {
                if (!forceOverwrite && SyncOutboxHelper.HasNewerOutboxInTransaction(db, "novel_book", bookId, afterSeq))
                    return (Changed: false, Entries: entries);

                var currentRec = NovelLibraryStore.FindEntry(db, bookId);
                var current = currentRec is null ? null : FromRecord(currentRec);

                if (deleted || payload is not { ValueKind: JsonValueKind.Object } obj)
                {
                    if (current is null) return (Changed: false, Entries: entries);
                    bool removed = NovelLibraryStore.DeleteEntry(db, bookId);
                    if (!removed) return (Changed: false, Entries: entries);
                    db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                    var (allAfterDel, _, _) = NovelLibraryStore.LoadAll(db);
                    return (Changed: true, Entries: allAfterDel.Select(FromRecord).ToArray());
                }

                string Str(string k, string fb = "") => obj.TryGetProperty(k, out var p) && p.ValueKind == JsonValueKind.String ? p.GetString()! : fb;
                string instId = Str("installationId", current?.Book.InstallationId ?? "");
                string bookUrl = Str("bookUrl", current?.Book.BookUrl ?? "");
                if (instId.Length == 0 || bookUrl.Length == 0) return (Changed: false, Entries: entries);

                long rev = obj.TryGetProperty("revision", out var rp) && rp.ValueKind == JsonValueKind.Number && rp.TryGetInt64(out long r) && r > 0
                    ? r : Math.Max(1L, current?.Book.Revision ?? 1L);
                string identityKey = Str("identityKey", current?.IdentityKey ?? "");
                bool onShelf = obj.TryGetProperty("onShelf", out var os) && os.ValueKind == JsonValueKind.True;
                DateTimeOffset? addedAt = obj.TryGetProperty("addedAtMs", out var aa) && aa.ValueKind == JsonValueKind.Number && aa.TryGetInt64(out long aMs) && aMs > 0
                    ? DateTimeOffset.FromUnixTimeMilliseconds(aMs) : current?.AddedAt;
                DateTimeOffset? pinnedAt = obj.TryGetProperty("pinnedAtMs", out var pa) && pa.ValueKind == JsonValueKind.Number && pa.TryGetInt64(out long pMs) && pMs > 0
                    ? DateTimeOffset.FromUnixTimeMilliseconds(pMs) : null;

                // Section 3 #10: absent or null progress MUST clear novel_progress row!
                NovelAnchor? anchor = null;
                DateTimeOffset? readAt = null;
                if (obj.TryGetProperty("progress", out var prog) && prog.ValueKind == JsonValueKind.Object)
                {
                    string chUrl = prog.TryGetProperty("chapterUrl", out var cu) && cu.ValueKind == JsonValueKind.String ? cu.GetString()! : "";
                    string chTitle = prog.TryGetProperty("chapterTitle", out var ctp) && ctp.ValueKind == JsonValueKind.String ? ctp.GetString()! : "";
                    int chIdx = prog.TryGetProperty("chapterIndex", out var ci) && ci.ValueKind == JsonValueKind.Number && ci.TryGetInt32(out int ciVal) && ciVal >= 0 ? ciVal : 0;
                    int blkIdx = prog.TryGetProperty("blockIndex", out var bi) && bi.ValueKind == JsonValueKind.Number && bi.TryGetInt32(out int biVal) && biVal >= 0 ? biVal : 0;
                    int utf16 = prog.TryGetProperty("utf16Offset", out var uo) && uo.ValueKind == JsonValueKind.Number && uo.TryGetInt32(out int uoVal) && uoVal >= 0 ? uoVal : 0;
                    double ratio = prog.TryGetProperty("ratio", out var rt) && rt.ValueKind == JsonValueKind.Number && rt.TryGetDouble(out double rtVal) && double.IsFinite(rtVal) ? Math.Clamp(rtVal, 0, 1) : 0;
                    long readMs = prog.TryGetProperty("readAtMs", out var rm) && rm.ValueKind == JsonValueKind.Number && rm.TryGetInt64(out long rmVal) && rmVal > 0 ? rmVal : 0;
                    if (chUrl.Length > 0 && readMs > 0)
                    {
                        anchor = new NovelAnchor(chUrl, chTitle, chIdx, blkIdx, utf16, ratio);
                        readAt = DateTimeOffset.FromUnixTimeMilliseconds(readMs);
                    }
                }

                if (!onShelf && readAt is null)
                {
                    if (current is null) return (Changed: false, Entries: entries);
                    bool removed = NovelLibraryStore.DeleteEntry(db, bookId);
                    if (!removed) return (Changed: false, Entries: entries);
                    db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                    var (allAfterDel, _, _) = NovelLibraryStore.LoadAll(db);
                    return (Changed: true, Entries: allAfterDel.Select(FromRecord).ToArray());
                }

                // Section 3 #10: absent or null variables MUST clear novel_book_variables rows!
                JsonElement bookData = obj.TryGetProperty("variables", out var varsEl) && varsEl.ValueKind == JsonValueKind.Object
                    ? varsEl.Clone()
                    : default;

                var book = new NovelBook(
                    instId, rev, bookUrl,
                    Str("name", current?.Book.Name ?? ""),
                    Str("author", current?.Book.Author ?? ""),
                    Str("coverUrl", current?.Book.CoverUrl ?? ""),
                    Str("intro", current?.Book.Intro ?? ""),
                    Str("tocUrl", current?.Book.TocUrl ?? ""),
                    Str("latestChapterTitle", current?.Book.LatestChapterTitle ?? ""),
                    bookData);
                int chapterCount = obj.TryGetProperty("chapterCount", out var cc) && cc.ValueKind == JsonValueKind.Number && cc.TryGetInt32(out int ccVal) && ccVal >= 0
                    ? ccVal : (current?.ChapterCount ?? 0);
                var nextEntry = new NovelEntry(bookId, identityKey, book, onShelf, addedAt, pinnedAt, readAt, anchor, chapterCount, current?.ContentSignature ?? "");

                NovelLibraryStore.UpsertEntry(db, ToRecord(nextEntry));
                db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                var (allRecords, _, _) = NovelLibraryStore.LoadAll(db);
                return (Changed: true, Entries: allRecords.Select(FromRecord).ToArray());
            }, ct);

            if (result.Changed)
            {
                entries = result.Entries;
                Changed?.Invoke(this, new NovelLibraryChangeEventArgs(entries: true, changedBookIds: [bookId]));
            }
            return true;
        }
        finally { serial.Release(); }
    }, token);

    /// <summary>Prunes non-dirty novel books missing from a fullReplace remote snapshot.</summary>
    public Task PruneMissingRemoteBooksAsync(IReadOnlySet<string> keepIds, bool respectDirty = true, CancellationToken token = default) => work.Run(async ct =>
    {
        await serial.WaitAsync(ct);
        try
        {
            var result = await database.WriteAsync(db =>
            {
                var dirty = respectDirty
                    ? db.Query("SELECT DISTINCT entity_key FROM sync_outbox_events WHERE domain='novel_book'", r => r.GetString(0)).ToHashSet(StringComparer.Ordinal)
                    : new HashSet<string>(StringComparer.Ordinal);
                var existing = db.Query("SELECT book_id FROM novel_books", r => r.GetString(0));
                bool any = false;
                foreach (var id in existing)
                {
                    if (keepIds.Contains(id) || dirty.Contains(id)) continue;
                    if (db.Execute("DELETE FROM novel_books WHERE book_id=$id", ("$id", id)) > 0) any = true;
                }
                if (any) db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                var (records, _, _) = NovelLibraryStore.LoadAll(db);
                return (Changed: any, Entries: records.Select(FromRecord).ToArray());
            }, ct);
            if (result.Changed)
            {
                entries = result.Entries;
                Changed?.Invoke(this, new NovelLibraryChangeEventArgs(entries: true));
            }
            return true;
        }
        finally { serial.Release(); }
    }, token);
    public async Task PrepareShutdownAsync()
    {
        await work.PauseAsync();
        await FlushPendingAppearanceCoreAsync();
    }
    public JsonObject ExportReadingTransferJson() => new()
    {
        ["mode"] = Appearance.Mode,
        ["fontSize"] = Appearance.FontSize,
        ["bold"] = Appearance.FontWeight >= 600,
        ["fontWeight"] = Appearance.FontWeight,
        ["fontFamily"] = Appearance.FontFamily,
        ["lineSpacing"] = Appearance.LineHeight,
        ["paragraphSpacing"] = Appearance.ParagraphSpacing,
        ["margin"] = Appearance.Margin,
        ["contentWidth"] = Appearance.ContentWidth,
        ["conversion"] = Appearance.Conversion,
        ["theme"] = Appearance.Theme,
        ["foreground"] = Appearance.Foreground,
        ["background"] = Appearance.Background,
        ["backgroundImage"] = Appearance.BackgroundImage is { Length: > 0 } backgroundImage
            ? Convert.ToBase64String(backgroundImage) : null,
        ["autoSpeed"] = Appearance.AutoSpeed,
        ["autoSwitchSource"] = Appearance.AutoSwitchSource,
        ["searchConcurrency"] = Appearance.SearchConcurrency,
        ["autoSwitchConcurrency"] = Appearance.AutoSwitchConcurrency,
        ["animateMs"] = Appearance.AnimateMs,
        ["brightness"] = Appearance.Brightness,
        ["topMargin"] = Appearance.TopMargin,
        ["bottomMargin"] = Appearance.BottomMargin,
        ["stageColor"] = Appearance.StageColor,
        ["popupColor"] = Appearance.PopupColor,
        ["autoReadMode"] = Appearance.AutoReadMode,
        ["clickAreaMode"] = Appearance.ClickAreaMode
    };
    public JsonArray ExportRulesTransferJson()
    {
        var result = new JsonArray();
        foreach (var r in Rules)
        {
            result.Add(new JsonObject
            {
                ["id"] = r.Id,
                ["name"] = r.Name,
                ["group"] = r.Group,
                ["pattern"] = r.Pattern,
                ["replacement"] = r.Replacement,
                ["isRegex"] = r.IsRegex,
                ["isEnabled"] = r.Enabled,
                ["scopeTitle"] = r.ScopeTitle,
                ["scopeContent"] = r.ScopeContent,
                ["scope"] = r.Scope,
                ["excludeScope"] = r.ExcludeScope,
                ["order"] = r.Order,
                ["timeoutMillisecond"] = r.TimeoutMillisecond
            });
        }

        return result;
    }
    public async Task<SettingsTransferGroupResult> ImportReadingTransferJsonAsync(JsonElement input, CancellationToken token = default)
    {
        var result = new SettingsTransferGroupResult("novel", "reading");
        await UpdateAppearanceAsync(current =>
        {
            T Read<T>(string key, T previous, bool valid, T value)
            {
                if (!input.TryGetProperty(key, out _)) return previous;
                if (!valid)
                {
                    result.AddUnadopted("INVALID_READING_" + key);
                    return previous;
                }
                if (EqualityComparer<T>.Default.Equals(previous, value)) { result.Unchanged++; return previous; }
                result.Applied++;
                return value;
            }
            string Text(string key, string previous, Func<string, bool> valid) =>
                Read(key, previous, TryGetString(input, key, out var value) && valid(value), value);
            double Number(string key, double previous, Func<double, bool> valid) =>
                Read(key, previous, TryGetDouble(input, key, out var value) && valid(value), value);
            int Integer(string key, int previous, Func<int, bool> valid) =>
                Read(key, previous, TryGetInt32(input, key, out var value) && valid(value), value);
            static bool IsColor(string value) => NovelAppearance.TryParseColor(value, out _, out _, out _, out _);
            static bool IsOptionalColor(string value) => value.Length == 0 || IsColor(value);

            bool hasSpacing = TryGetDouble(input, "lineSpacing", out var spacing);
            double fontSize = Number("fontSize", current.FontSize, value => NovelAppearance.ValidSize(value) &&
                (NovelAppearance.ValidLineHeight(value, current.LineHeight) ||
                    hasSpacing && NovelAppearance.ValidLineHeight(value, spacing)));
            double width = Read("contentWidth", current.ContentWidth,
                TryGetDouble(input, "contentWidth", out var proposedWidth) && proposedWidth > 0, Math.Clamp(proposedWidth, 420, 580));
            int weight = input.TryGetProperty("fontWeight", out _)
                ? Integer("fontWeight", current.FontWeight, value => value is >= 100 and <= 900)
                : Read("bold", current.FontWeight, TryGetBool(input, "bold", out bool bold), bold ? 700 : 400);

            byte[]? backgroundImage = current.BackgroundImage;
            if (input.TryGetProperty("backgroundImage", out var image))
            {
                byte[]? bytes = null;
                bool valid = image.ValueKind == JsonValueKind.Null;
                if (image.ValueKind == JsonValueKind.String)
                {
                    string encoded = image.GetString()!;
                    var buffer = new byte[encoded.Length];
                    valid = Convert.TryFromBase64String(encoded, buffer, out int count);
                    if (valid && count > 0) bytes = buffer[..count];
                }
                if (valid && bytes is not null && backgroundImage is not null && bytes.AsSpan().SequenceEqual(backgroundImage))
                    bytes = backgroundImage;
                backgroundImage = Read("backgroundImage", backgroundImage, valid, bytes);
            }

            return current with
            {
                Mode = Text("mode", current.Mode, value => value is "cover" or "slide" or "none" or "scroll"),
                FontSize = fontSize,
                FontWeight = weight,
                FontFamily = Text("fontFamily", current.FontFamily, value => NovelAppearance.ValidFamily(value) && value != "PingFang SC"),
                LineHeight = Number("lineSpacing", current.LineHeight, value => NovelAppearance.ValidLineHeight(fontSize, value)),
                ParagraphSpacing = Number("paragraphSpacing", current.ParagraphSpacing, value => value >= 0),
                Margin = Number("margin", current.Margin, value => value >= 0 && double.IsFinite(value * 2)),
                TopMargin = Number("topMargin", current.TopMargin, value => value >= 0),
                BottomMargin = Number("bottomMargin", current.BottomMargin, value => value >= 0),
                ContentWidth = width,
                Conversion = Text("conversion", current.Conversion, value => value is "none" or "simplified" or "traditional"),
                Theme = Integer("theme", current.Theme, value => value >= 0 && value < NovelAppearance.Themes.Length),
                Foreground = Text("foreground", current.Foreground, IsColor),
                Background = Text("background", current.Background, IsColor),
                StageColor = Text("stageColor", current.StageColor, IsOptionalColor),
                PopupColor = Text("popupColor", current.PopupColor, IsOptionalColor),
                BackgroundImage = backgroundImage,
                AutoSpeed = Number("autoSpeed", current.AutoSpeed, value => value is >= 1 and <= 10),
                AutoSwitchSource = Read("autoSwitchSource", current.AutoSwitchSource,
                    TryGetBool(input, "autoSwitchSource", out var autoSwitch), autoSwitch),
                SearchConcurrency = Integer("searchConcurrency", current.SearchConcurrency, value => value >= 1),
                AutoSwitchConcurrency = Integer("autoSwitchConcurrency", current.AutoSwitchConcurrency, value => value >= 1),
                AnimateMs = Number("animateMs", current.AnimateMs, value => value is >= 0 and <= 500),
                Brightness = Number("brightness", current.Brightness, value => value is >= 0.3 and <= 1),
                AutoReadMode = Text("autoReadMode", current.AutoReadMode, value => value is "paged" or "scroll"),
                ClickAreaMode = Text("clickAreaMode", current.ClickAreaMode, value => value is "three-zone" or "nine-grid")
            };
        }, token);
        return result;
    }

    public async Task<SettingsTransferGroupResult> ImportRulesTransferJsonAsync(JsonElement input, CancellationToken token = default)
    {
        var result = new SettingsTransferGroupResult("novel", "rules");
        await UpdateRulesAsync(current =>
        {
            var existing = current.ToDictionary(rule => rule.Id, StringComparer.Ordinal);
            var valid = new List<NovelRule>();
            var seen = new HashSet<string>(StringComparer.Ordinal);
            foreach (var item in input.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object || !TryGetString(item, "pattern", out var pattern) || pattern.Length == 0)
                {
                    result.AddUnadopted("INVALID_RULE");
                    continue;
                }

                bool invalid = false;
                string Text(string key, string omitted)
                {
                    if (!item.TryGetProperty(key, out _)) return omitted;
                    if (TryGetString(item, key, out var value)) return value;
                    invalid = true;
                    return omitted;
                }
                bool Bool(string key, bool omitted)
                {
                    if (!item.TryGetProperty(key, out _)) return omitted;
                    if (TryGetBool(item, key, out bool value)) return value;
                    invalid = true;
                    return omitted;
                }

                string id = Text("id", Guid.NewGuid().ToString("N"));
                var previous = existing.GetValueOrDefault(id) ?? new NovelRule { Id = id, Order = valid.Count };
                long order = previous.Order;
                if (item.TryGetProperty("order", out _) && !TryGetInt64(item, "order", out order)) invalid = true;
                int timeout = previous.TimeoutMillisecond;
                if (item.TryGetProperty("timeoutMillisecond", out _) &&
                    (!TryGetInt32(item, "timeoutMillisecond", out timeout) || timeout is < 1 or > 3000))
                    invalid = true;
                var next = previous with
                {
                    Pattern = pattern,
                    Name = Text("name", previous.Name),
                    Group = Text("group", previous.Group),
                    Replacement = Text("replacement", previous.Replacement),
                    IsRegex = Bool("isRegex", previous.IsRegex),
                    Enabled = Bool("isEnabled", previous.Enabled),
                    ScopeTitle = Bool("scopeTitle", previous.ScopeTitle),
                    ScopeContent = Bool("scopeContent", previous.ScopeContent),
                    Scope = Text("scope", previous.Scope),
                    ExcludeScope = Text("excludeScope", previous.ExcludeScope),
                    Order = order,
                    TimeoutMillisecond = timeout
                };
                if (invalid || string.IsNullOrWhiteSpace(id) || !seen.Add(id)) result.AddUnadopted("INVALID_RULE");
                else valid.Add(next);
            }

            var updates = valid.ToDictionary(rule => rule.Id, StringComparer.Ordinal);
            var reordered = new HashSet<string>(StringComparer.Ordinal);
            if (result.Unadopted == 0)
            {
                var previousOrder = current.Where(rule => updates.TryGetValue(rule.Id, out var next) && rule.Order == next.Order)
                    .Select(rule => rule.Id).ToArray();
                var retained = previousOrder.ToHashSet(StringComparer.Ordinal);
                var nextOrder = valid.OrderBy(rule => rule.Order).Where(rule => retained.Contains(rule.Id)).Select(rule => rule.Id).ToArray();
                for (int i = 0; i < previousOrder.Length; i++)
                    if (previousOrder[i] != nextOrder[i]) reordered.Add(nextOrder[i]);
            }
            var plan = SettingsTransferListPlanner.Plan(input.GetArrayLength() == 0, valid, result.Unadopted,
                existing, rule => rule.Id, (previous, next) => previous == next && !reordered.Contains(next.Id));
            result.Applied = plan.Applied;
            result.Removed = plan.Removed;
            result.Unchanged = plan.Unchanged;
            result.ExplicitlyCleared = plan.ExplicitlyCleared;
            return plan.Mode switch
            {
                SettingsTransferListMode.ClearTransferable => [],
                SettingsTransferListMode.RejectAllInvalid => current,
                SettingsTransferListMode.ReplaceTransferable => valid,
                SettingsTransferListMode.UpsertPreserveExisting => current.Select(rule => updates.GetValueOrDefault(rule.Id, rule))
                    .Concat(plan.Added).ToArray(),
                _ => throw new InvalidOperationException()
            };
        }, token);
        return result;
    }
}
