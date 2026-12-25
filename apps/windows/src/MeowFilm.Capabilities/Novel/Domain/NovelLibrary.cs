using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using System.Text.Json;
using MeowFilm.Capabilities.Library;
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

    internal async Task<IReadOnlyList<NovelBook>> ReadCandidateCacheAsync(string identityKey, IReadOnlyList<NovelSource> currentSources, CancellationToken token)
    {
        var records = await cacheDatabase.ReadSnapshotAsync(db => NovelBookCandidateCacheStore.Read(db, identityKey), token);
        var sourceById = currentSources.Where(source => source.Enabled).ToDictionary(source => source.InstallationId, StringComparer.Ordinal);
        return records.Where(record => sourceById.TryGetValue(record.InstallationId, out var source) && source.Revision == record.Revision)
            .Select(FromBookRecord).ToArray();
    }

    internal Task<IReadOnlyList<NovelBook>> SaveCandidateCacheAsync(string identityKey, IReadOnlyList<NovelBook> incoming,
        IReadOnlyList<NovelSource> currentSources, CancellationToken token) => cacheDatabase.WriteAsync(db =>
    {
        var sourceById = currentSources.Where(source => source.Enabled).ToDictionary(source => source.InstallationId, StringComparer.Ordinal);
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
            value.ClickAreaMode is "three-zone" or "nine-grid" &&
            value.ClickZones is not null && value.ClickZones.AllValid();
        if (!valid) throw new StorageException(StorageError.InvalidRequest);
    }
    private static void ValidateRules(IReadOnlyList<NovelRule> rules)
    {
        if (rules.Any(r => string.IsNullOrEmpty(r.Id) || r.Name is null || r.Group is null || string.IsNullOrEmpty(r.Pattern) ||
            r.Replacement is null || r.Scope is null || r.ExcludeScope is null || r.TimeoutMillisecond <= 0) ||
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
    internal void MaterializeReading(NovelEntry value)
    {
        Validate(value);
        var current = entries ?? [];
        int index = Array.FindIndex(current, e => e.BookId == value.BookId);
        var snapshot = index < 0 ? current.Append(value).ToArray() : (NovelEntry[])current.Clone();
        if (index >= 0) snapshot[index] = value;
        entries = snapshot;
    }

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
                int deletedProgress = db.Execute("DELETE FROM novel_progress");
                int deletedBooks = db.Execute("DELETE FROM novel_books WHERE on_shelf = 0");
                bool any = deletedProgress > 0 || deletedBooks > 0;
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
                await database.WriteAsync(db =>
                {
                    var current = NovelLibraryStore.ReadAppearance(db) ?? new NovelAppearance();
                    if (Equals(current, snapshot)) return false;
                    NovelLibraryStore.SaveAppearance(db, snapshot);
                    db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                    return true;
                }, CancellationToken.None);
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

    public Task SaveRulesAsync(IReadOnlyList<NovelRule> rules, CancellationToken token = default) => work.Run(async ct =>
    {
        ValidateRules(rules); var values = rules.ToArray();
        await serial.WaitAsync(ct);
        try
        {
            if (!initialized) await LoadAsync(ct);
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
            if (changed) { rulesRevision++; Changed?.Invoke(this, new NovelLibraryChangeEventArgs(rules: true)); }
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
    public async Task ImportReadingTransferJsonAsync(JsonElement readEl, CancellationToken token = default)
    {
        await InitializeAsync(token);
        await UpdateAppearanceAsync(cur =>
        {
            string mode = TryGetString(readEl, "mode", out var m) && m is "cover" or "slide" or "none" or "scroll" ? m : cur.Mode;
            double fontSize = TryGetDouble(readEl, "fontSize", out double fs) && NovelAppearance.ValidSize(fs) ? fs : cur.FontSize;
            int fontWeight = TryGetInt32(readEl, "fontWeight", out int fw) && fw is >= 100 and <= 900 ? fw : (TryGetBool(readEl, "bold", out bool b) ? b ? 700 : 400 : cur.FontWeight);
            string family = TryGetString(readEl, "fontFamily", out var ff) && NovelAppearance.ValidFamily(ff) && ff != "PingFang SC" ? ff : "Microsoft YaHei UI";
            double lineSpacing = TryGetDouble(readEl, "lineSpacing", out double ls) && NovelAppearance.ValidLineHeight(fontSize, ls)
                ? ls
                : NovelAppearance.ValidLineHeight(fontSize, cur.LineHeight) ? cur.LineHeight : Math.Round(fontSize * 0.6, 1);
            double paraSpacing = TryGetDouble(readEl, "paragraphSpacing", out double ps) && ps >= 0 ? ps : cur.ParagraphSpacing;
            double margin = TryGetDouble(readEl, "margin", out double mg) && mg >= 0 && double.IsFinite(mg * 2) ? mg : cur.Margin;
            double width = TryGetDouble(readEl, "contentWidth", out double cw) && cw > 0 ? Math.Clamp(cw, 420, 580) : cur.ContentWidth;
            string conv = TryGetString(readEl, "conversion", out var cv) && cv is "none" or "simplified" or "traditional" ? cv : cur.Conversion;
            int theme = TryGetInt32(readEl, "theme", out int th) && th >= 0 && th < NovelAppearance.Themes.Length ? th : cur.Theme;
            string fg = TryGetString(readEl, "foreground", out var fgStr) && NovelAppearance.TryParseColor(fgStr, out _, out _, out _, out _) ? fgStr : cur.Foreground;
            string bg = TryGetString(readEl, "background", out var bgStr) && NovelAppearance.TryParseColor(bgStr, out _, out _, out _, out _) ? bgStr : cur.Background;
            byte[]? bgImg = cur.BackgroundImage;
            if (readEl.TryGetProperty("backgroundImage", out var image))
            {
                if (image.ValueKind == JsonValueKind.Null) bgImg = null;
                else if (image.ValueKind == JsonValueKind.String)
                {
                    string encoded = image.GetString()!;
                    var buffer = new byte[encoded.Length];
                    if (Convert.TryFromBase64String(encoded, buffer, out int count)) bgImg = count > 0 ? buffer[..count] : null;
                }
            }
            double autoSpeed = TryGetDouble(readEl, "autoSpeed", out double spd) && spd is >= 1 and <= 10 ? spd : cur.AutoSpeed;
            bool autoSwitch = TryGetBool(readEl, "autoSwitchSource", out var ass) ? ass : cur.AutoSwitchSource;
            double animate = TryGetDouble(readEl, "animateMs", out var ams) && ams is >= 0 and <= 500 ? ams : cur.AnimateMs;
            double brightness = TryGetDouble(readEl, "brightness", out var bri) && bri is >= 0.3 and <= 1 ? bri : cur.Brightness;

            var next = cur with
            {
                Mode = mode, FontSize = fontSize, FontWeight = fontWeight,
                FontFamily = family, LineHeight = lineSpacing, ParagraphSpacing = paraSpacing, Margin = margin,
                ContentWidth = width, Conversion = conv, Theme = theme, Foreground = fg, Background = bg,
                BackgroundImage = bgImg, AutoSpeed = autoSpeed, AutoSwitchSource = autoSwitch, AnimateMs = animate,
                Brightness = brightness,
                TopMargin = TryGetDouble(readEl, "topMargin", out var top) && top >= 0 ? top : cur.TopMargin,
                BottomMargin = TryGetDouble(readEl, "bottomMargin", out var bottom) && bottom >= 0 ? bottom : cur.BottomMargin,
                StageColor = TryGetString(readEl, "stageColor", out var stage) ? stage : cur.StageColor,
                PopupColor = TryGetString(readEl, "popupColor", out var popup) ? popup : cur.PopupColor,
                AutoReadMode = TryGetString(readEl, "autoReadMode", out var arm) ? arm : cur.AutoReadMode,
                ClickAreaMode = TryGetString(readEl, "clickAreaMode", out var cam) ? cam : cur.ClickAreaMode
            };
            return next;
        }, token);
    }
    public async Task ImportRulesTransferJsonAsync(JsonElement rulesEl, CancellationToken token = default)
    {
        await InitializeAsync(token);
        var seenIds = new HashSet<string>(StringComparer.Ordinal);
        var list = new List<NovelRule>();
        int idx = 0;
        foreach (var item in rulesEl.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object) continue;
            if (!TryGetString(item, "pattern", out var pattern) || string.IsNullOrEmpty(pattern)) continue;
            string id = TryGetString(item, "id", out var rid) && !string.IsNullOrWhiteSpace(rid) && !seenIds.Contains(rid)
                ? rid : Guid.NewGuid().ToString("N");
            seenIds.Add(id);
            string name = TryGetString(item, "name", out var rname) ? rname : "";
            string grp = TryGetString(item, "group", out var rgrp) ? rgrp : "";
            string rep = TryGetString(item, "replacement", out var rrep) ? rrep : "";
            bool isRegex = !TryGetBool(item, "isRegex", out bool br) || br;
            bool enabled = !TryGetBool(item, "isEnabled", out bool ben) || ben;
            bool sTitle = TryGetBool(item, "scopeTitle", out bool bst) && bst;
            bool sContent = !TryGetBool(item, "scopeContent", out bool bsc) || bsc;
            string scope = TryGetString(item, "scope", out var rsc) ? rsc : "";
            string exScope = TryGetString(item, "excludeScope", out var rex) ? rex : "";
            long order = TryGetInt64(item, "order", out long ord) ? ord : idx;
            int timeout = TryGetInt32(item, "timeoutMillisecond", out int tm) && tm > 0 ? tm : 3000;
            list.Add(new NovelRule
            {
                Id = id,
                Name = name,
                Group = grp,
                Pattern = pattern,
                Replacement = rep,
                IsRegex = isRegex,
                Enabled = enabled,
                ScopeTitle = sTitle,
                ScopeContent = sContent,
                Scope = scope,
                ExcludeScope = exScope,
                Order = order,
                TimeoutMillisecond = timeout
            });
            idx++;
        }
        await SaveRulesAsync(list, token);
    }

}
