using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed record NovelBookRecord(
    string InstallationId,
    long Revision,
    string BookUrl,
    string Name,
    string Author,
    string CoverUrl,
    string Intro,
    string TocUrl,
    string LatestChapterTitle,
    StorageValue? Extras);

internal sealed record NovelEntryRecord(
    string BookId,
    string IdentityKey,
    NovelBookRecord Book,
    bool OnShelf,
    long? AddedAtMs,
    long? PinnedAtMs,
    long? ReadAtMs,
    NovelAnchor? Anchor,
    int ChapterCount,
    string ContentSignature);

internal static class NovelLibraryStore
{
    internal static NovelEntryRecord[] LoadEntries(DatabaseSession db)
    {
        var groupedVariables = new Dictionary<string, List<TypedValueNodes.NodeRow>>(StringComparer.Ordinal);
        foreach (var (bookId, row) in db.Query("""
            SELECT book_id,node_id,parent_id,prop_key,item_index,kind,bool_value,int_value,real_value,text_value
            FROM novel_book_variables
            ORDER BY book_id, node_id
            """, r => (BookId: r.GetString(0), Row: TypedValueNodes.ReadRow(r, 1))))
        {
            if (!groupedVariables.TryGetValue(bookId, out var list))
            {
                list = [];
                groupedVariables[bookId] = list;
            }
            list.Add(row);
        }

        var extrasByBookId = new Dictionary<string, StorageValue>(groupedVariables.Count, StringComparer.Ordinal);
        foreach (var (bookId, list) in groupedVariables)
        {
            var decoded = TypedValueNodes.Decode(list);
            if (decoded is null || decoded.Kind != StorageValueKind.Object)
                throw new StorageException(StorageError.Corrupt);
            extrasByBookId[bookId] = decoded;
        }

        return db.Query("""
            SELECT b.book_id,b.identity_key,b.on_shelf,b.added_at_ms,b.pinned_at_ms,e.chapter_count,e.content_signature,
                   b.installation_id,e.book_revision,b.book_url,b.name,b.author,b.cover_url,b.intro,b.toc_url,b.latest_chapter_title,
                   p.chapter_url,p.chapter_title,p.chapter_index,p.block_index,p.utf16_offset,p.ratio,p.read_at_ms,e.subline_ratio,e.in_title_zone
            FROM novel_books b
            LEFT JOIN windows_novel_book_extras e ON e.book_id=b.book_id
            LEFT JOIN novel_progress p ON p.book_id=b.book_id
            ORDER BY e.position, b.book_id
            """, row => ReadEntry(row, extrasByBookId.GetValueOrDefault(row.GetString(0)))).ToArray();
    }

    internal static (NovelEntryRecord[] Entries, NovelAppearance? PersistedAppearance, NovelRule[] Rules) LoadAll(DatabaseSession db)
    {
        var entries = LoadEntries(db);
        var persistedAppearance = ReadAppearance(db);
        var rules = ReadRules(db);
        return (entries, persistedAppearance, rules);
    }

    internal static NovelEntryRecord? FindEntry(DatabaseSession db, string bookId)
    {
        var extras = TypedValueNodes.ReadObject(db, "novel_book_variables", [("book_id", bookId)]);
        return db.TryQuerySingle("""
            SELECT b.book_id,b.identity_key,b.on_shelf,b.added_at_ms,b.pinned_at_ms,e.chapter_count,e.content_signature,
                   b.installation_id,e.book_revision,b.book_url,b.name,b.author,b.cover_url,b.intro,b.toc_url,b.latest_chapter_title,
                   p.chapter_url,p.chapter_title,p.chapter_index,p.block_index,p.utf16_offset,p.ratio,p.read_at_ms,e.subline_ratio,e.in_title_zone
            FROM novel_books b
            LEFT JOIN windows_novel_book_extras e ON e.book_id=b.book_id
            LEFT JOIN novel_progress p ON p.book_id=b.book_id
            WHERE b.book_id=$id
            """, row => ReadEntry(row, extras), out var entry, ("$id", bookId))
            ? entry
            : null;
    }

    internal static NovelEntryRecord UpsertEntry(DatabaseSession db, NovelEntryRecord entry, StorageValue? previousExtras)
    {
        bool hadProgressBefore = db.Scalar<long?>("SELECT 1 FROM novel_progress WHERE book_id=$id", ("$id", entry.BookId)) is not null;
        var prevShelf = db.TryQuerySingle(
            "SELECT on_shelf, pinned_at_ms FROM novel_books WHERE book_id=$id",
            r => (OnShelf: r.GetBool(0), PinnedAtMs: r.GetNullableInt64(1)),
            out var shelfInfo,
            ("$id", entry.BookId)) ? shelfInfo : ((bool OnShelf, long? PinnedAtMs)?)null;

        long position = db.TryQuerySingle(
            "SELECT position FROM windows_novel_book_extras WHERE book_id=$id",
            row => row.GetInt64(0), out var existingPos, ("$id", entry.BookId))
            ? existingPos
            : db.Scalar<long>("SELECT COALESCE(MAX(position) + 1, 0) FROM windows_novel_book_extras");

        db.Execute("""
            INSERT INTO novel_books(
                book_id,installation_id,book_url,identity_key,name,author,toc_url,cover_url,intro,latest_chapter_title,
                on_shelf,pinned_at_ms,added_at_ms)
            VALUES(
                $bookId,$inst,$bookUrl,$identity,$name,$author,$tocUrl,$coverUrl,$intro,$latest,
                $onShelf,$pinnedAt,$addedAt)
            ON CONFLICT(book_id) DO UPDATE SET
                installation_id=excluded.installation_id,
                book_url=excluded.book_url,
                identity_key=excluded.identity_key,
                name=excluded.name,
                author=excluded.author,
                toc_url=excluded.toc_url,
                cover_url=excluded.cover_url,
                intro=excluded.intro,
                latest_chapter_title=excluded.latest_chapter_title,
                on_shelf=excluded.on_shelf,
                pinned_at_ms=excluded.pinned_at_ms,
                added_at_ms=excluded.added_at_ms
            """,
            ("$bookId", entry.BookId),
            ("$inst", entry.Book.InstallationId),
            ("$bookUrl", entry.Book.BookUrl),
            ("$identity", entry.IdentityKey),
            ("$name", entry.Book.Name),
            ("$author", entry.Book.Author),
            ("$tocUrl", entry.Book.TocUrl),
            ("$coverUrl", entry.Book.CoverUrl),
            ("$intro", entry.Book.Intro),
            ("$latest", entry.Book.LatestChapterTitle),
            ("$onShelf", entry.OnShelf),
            ("$pinnedAt", entry.PinnedAtMs),
            ("$addedAt", entry.AddedAtMs ?? 0L));

        db.Execute("""
            INSERT INTO windows_novel_book_extras(book_id,position,chapter_count,content_signature,book_revision,subline_ratio,in_title_zone)
            VALUES($bookId,$pos,$chapterCount,$sig,$rev,$subline,$titleZone)
            ON CONFLICT(book_id) DO UPDATE SET
                chapter_count=excluded.chapter_count,
                content_signature=excluded.content_signature,
                book_revision=excluded.book_revision,
                subline_ratio=excluded.subline_ratio,
                in_title_zone=excluded.in_title_zone
            """,
            ("$bookId", entry.BookId),
            ("$pos", position),
            ("$chapterCount", entry.ChapterCount),
            ("$sig", entry.ContentSignature),
            ("$rev", entry.Book.Revision),
            ("$subline", entry.Anchor?.SublineRatio ?? 0), ("$titleZone", entry.Anchor?.InTitleZone == true));

        if (entry.Anchor is null && entry.ReadAtMs is null)
        {
            db.Execute("DELETE FROM novel_progress WHERE book_id=$id", ("$id", entry.BookId));
        }
        else if (entry.Anchor is { } anchor && entry.ReadAtMs is { } readAtMs &&
                 !string.IsNullOrEmpty(anchor.ChapterUrl) && readAtMs > 0)
        {
            db.Execute("""
                INSERT INTO novel_progress(
                    book_id,chapter_url,chapter_title,chapter_index,block_index,utf16_offset,ratio,read_at_ms)
                VALUES($bookId,$aUrl,$aTitle,$aIdx,$aBlk,$aOff,$aRatio,$readAt)
                ON CONFLICT(book_id) DO UPDATE SET
                    chapter_url=excluded.chapter_url,
                    chapter_title=excluded.chapter_title,
                    chapter_index=excluded.chapter_index,
                    block_index=excluded.block_index,
                    utf16_offset=excluded.utf16_offset,
                    ratio=excluded.ratio,
                    read_at_ms=excluded.read_at_ms
                """,
                ("$bookId", entry.BookId),
                ("$aUrl", anchor.ChapterUrl),
                ("$aTitle", anchor.ChapterTitle),
                ("$aIdx", anchor.ChapterIndex),
                ("$aBlk", anchor.InTitleZone ? 0 : anchor.BlockIndex),
                ("$aOff", anchor.InTitleZone ? 0 : anchor.Utf16Offset),
                ("$aRatio", anchor.InTitleZone ? 0 : anchor.Ratio),
                ("$readAt", readAtMs));
        }
        else
        {
            throw new StorageException(StorageError.InvalidRequest);
        }

        if (!StorageValue.StructuralEquals(previousExtras, entry.Book.Extras))
            TypedValueNodes.Replace(db, "novel_book_variables", [("book_id", entry.BookId)], entry.Book.Extras);

        // Same-transaction dirty pointer write (F7 + G6-fix2):
        // - First reading history or shelf/pin change -> available_at_ms = 0 (immediate push)
        // - Subsequent reading progress update -> fixed 30s throttle window limited to state='pending'
        bool hasProgress = entry.Anchor is not null && entry.ReadAtMs is not null;
        bool shelfChanged = prevShelf is null || prevShelf.Value.OnShelf != entry.OnShelf || prevShelf.Value.PinnedAtMs != entry.PinnedAtMs;
        if (hasProgress)
        {
            bool isFirstHistory = !hadProgressBefore;
            SyncOutboxHelper.EnqueueNovelProgressInTransaction(db, entry.BookId, isFirstHistory || shelfChanged);
        }
        else
        {
            SyncOutboxHelper.EnqueueInTransaction(db, "novel_book", entry.BookId, "upsert", availableAtMs: 0);
        }

        return entry;
    }

    internal static bool DeleteEntry(DatabaseSession db, string bookId)
    {
        bool deleted = db.Execute("DELETE FROM novel_books WHERE book_id=$id", ("$id", bookId)) > 0;
        if (deleted)
            SyncOutboxHelper.EnqueueInTransaction(db, "novel_book", bookId, "delete", availableAtMs: 0);
        return deleted;
    }

    internal static NovelAppearance? ReadAppearance(DatabaseSession db)
    {
        if (!db.TryQuerySingle("""
            SELECT s.mode,s.font_size,s.font_weight,s.font_family,s.line_spacing,s.paragraph_spacing,s.margin,s.content_width,
                   s.conversion,s.theme,s.foreground,s.background,s.background_image_blob,s.auto_speed,
                   p.auto_switch_source,p.animate_ms,p.brightness,p.top_margin,p.bottom_margin,p.stage_color,p.popup_color,p.auto_read_mode,p.click_area_mode,p.search_concurrency,p.auto_switch_concurrency
            FROM novel_reading_settings s LEFT JOIN windows_novel_preferences p ON p.singleton=s.singleton
            WHERE s.singleton = 1
            """, row =>
            {
                var baseValue = new NovelAppearance
                {
                    Mode = row.GetString(0),
                    FontSize = row.GetDouble(1),
                    FontWeight = ReadInt32(row, 2),
                    FontFamily = row.GetString(3),
                    LineHeight = row.GetDouble(4),
                    ParagraphSpacing = row.GetDouble(5),
                    Margin = row.GetDouble(6),
                    ContentWidth = row.GetDouble(7),
                    Conversion = row.GetString(8),
                    Theme = row.GetInt32(9),
                    Foreground = row.GetString(10),
                    Background = row.GetString(11),
                    BackgroundImage = row.IsDBNull(12) ? null : row.GetFieldValue<byte[]>(12),
                    AutoSpeed = row.GetDouble(13)
                };
                if (row.IsDBNull(14)) return baseValue;
                return baseValue with
                {
                    AutoSwitchSource = row.GetBool(14),
                    AnimateMs = ReadFinite(row.GetDouble(15)),
                    Brightness = ReadFinite(row.GetDouble(16)) / 100.0,
                    TopMargin = row.GetDouble(17),
                    BottomMargin = row.GetDouble(18),
                    StageColor = row.GetString(19),
                    PopupColor = row.GetString(20),
                    AutoReadMode = row.GetString(21),
                    ClickAreaMode = row.GetString(22),
                    SearchConcurrency = row.GetInt32(23),
                    AutoSwitchConcurrency = row.GetInt32(24)
                };
            }, out var value))
            return null;

        var three = NovelClickZones.Default.ThreeZoneArray();
        var nine = NovelClickZones.Default.NineGridArray();
        foreach (var (mode, zoneIndex, action) in db.Query("""
            SELECT mode, zone_index, action FROM windows_novel_click_area_actions
            """, r => (r.GetString(0), r.GetInt32(1), r.GetString(2))))
        {
            string mapped = action == "prev" ? "previous" : action;
            if (mode == "three-zone" && zoneIndex is >= 0 and < 3)
                three[zoneIndex] = mapped;
            else if (mode == "nine-grid" && zoneIndex is >= 0 and < 9)
                nine[zoneIndex] = mapped;
        }
        return value with { ClickZones = NovelClickZones.FromArrays(three, nine) };
    }

    internal static bool BytesEqual(byte[]? left, byte[]? right) =>
        ReferenceEquals(left, right) || (left is not null && right is not null && left.AsSpan().SequenceEqual(right));

    internal static bool AppearanceEquals(NovelAppearance? left, NovelAppearance? right)
    {
        if (ReferenceEquals(left, right)) return true;
        if (left is null || right is null) return false;
        return (left with { BackgroundImage = null }) == (right with { BackgroundImage = null }) &&
               BytesEqual(left.BackgroundImage, right.BackgroundImage);
    }

    internal static void SaveAppearance(DatabaseSession db, NovelAppearance value, NovelAppearance? previous)
    {
        db.Execute("""
            INSERT INTO windows_novel_preferences(singleton,auto_switch_source,animate_ms,brightness,top_margin,bottom_margin,stage_color,popup_color,auto_read_mode,click_area_mode,search_concurrency,auto_switch_concurrency)
            VALUES(1,$auto_switch_source,$animate_ms,$brightness,$top_margin,$bottom_margin,$stage_color,$popup_color,$auto_read_mode,$click_area_mode,$search_concurrency,$auto_switch_concurrency)
            ON CONFLICT(singleton) DO UPDATE SET
                auto_switch_source=excluded.auto_switch_source,
                animate_ms=excluded.animate_ms,
                brightness=excluded.brightness,
                top_margin=excluded.top_margin,
                bottom_margin=excluded.bottom_margin,
                stage_color=excluded.stage_color,
                popup_color=excluded.popup_color,
                auto_read_mode=excluded.auto_read_mode,
                click_area_mode=excluded.click_area_mode,
                search_concurrency=excluded.search_concurrency,
                auto_switch_concurrency=excluded.auto_switch_concurrency
            """,
            ("$auto_switch_source", value.AutoSwitchSource),
            ("$animate_ms", Math.Clamp((int)Math.Round(value.AnimateMs), 0, 500)),
            ("$brightness", Math.Clamp((int)Math.Round(value.Brightness * 100), 30, 100)),
            ("$top_margin", value.TopMargin),
            ("$bottom_margin", value.BottomMargin),
            ("$stage_color", value.StageColor),
            ("$popup_color", value.PopupColor),
            ("$auto_read_mode", value.AutoReadMode),
            ("$click_area_mode", value.ClickAreaMode),
            ("$search_concurrency", value.SearchConcurrency),
            ("$auto_switch_concurrency", value.AutoSwitchConcurrency));

        var zones = value.ClickZones ?? NovelClickZones.Default;
        var prevZones = previous?.ClickZones ?? NovelClickZones.Default;
        if (previous is null || !Equals(prevZones, zones))
        {
            var three = zones.ThreeZoneArray();
            for (int i = 0; i < 3; i++)
            {
                string dbAction = three[i] == "previous" ? "prev" : three[i];
                db.Execute("""
                    INSERT INTO windows_novel_click_area_actions(mode,zone_index,action)
                    VALUES('three-zone',$idx,$action)
                    ON CONFLICT(mode,zone_index) DO UPDATE SET action=excluded.action
                    """, ("$idx", i), ("$action", dbAction));
            }
            var nine = zones.NineGridArray();
            for (int i = 0; i < 9; i++)
            {
                string dbAction = nine[i] == "previous" ? "prev" : nine[i];
                db.Execute("""
                    INSERT INTO windows_novel_click_area_actions(mode,zone_index,action)
                    VALUES('nine-grid',$idx,$action)
                    ON CONFLICT(mode,zone_index) DO UPDATE SET action=excluded.action
                    """, ("$idx", i), ("$action", dbAction));
            }
        }

        if (previous is null || !BytesEqual(previous.BackgroundImage, value.BackgroundImage))
        {
            db.Execute("""
                INSERT INTO novel_reading_settings(
                    singleton,mode,font_size,font_weight,font_family,line_spacing,paragraph_spacing,margin,content_width,
                    conversion,theme,foreground,background,auto_speed,background_image_blob)
                VALUES(
                    1,$mode,$fontSize,$fontWeight,$fontFamily,$lineSpacing,$paragraphSpacing,$margin,$contentWidth,
                    $conversion,$theme,$foreground,$background,$autoSpeed,$backgroundImage)
                ON CONFLICT(singleton) DO UPDATE SET
                    mode=excluded.mode,
                    font_size=excluded.font_size,
                    font_weight=excluded.font_weight,
                    font_family=excluded.font_family,
                    line_spacing=excluded.line_spacing,
                    paragraph_spacing=excluded.paragraph_spacing,
                    margin=excluded.margin,
                    content_width=excluded.content_width,
                    conversion=excluded.conversion,
                    theme=excluded.theme,
                    foreground=excluded.foreground,
                    background=excluded.background,
                    auto_speed=excluded.auto_speed,
                    background_image_blob=excluded.background_image_blob
                """,
                ("$mode", value.Mode),
                ("$fontSize", value.FontSize),
                ("$fontWeight", (long)value.FontWeight),
                ("$fontFamily", value.FontFamily),
                ("$lineSpacing", value.LineHeight),
                ("$paragraphSpacing", value.ParagraphSpacing),
                ("$margin", value.Margin),
                ("$contentWidth", value.ContentWidth),
                ("$conversion", value.Conversion),
                ("$theme", value.Theme),
                ("$foreground", value.Foreground),
                ("$background", value.Background),
                ("$autoSpeed", value.AutoSpeed),
                ("$backgroundImage", value.BackgroundImage));
        }
        else
        {
            db.Execute("""
                UPDATE novel_reading_settings SET
                    mode=$mode,
                    font_size=$fontSize,
                    font_weight=$fontWeight,
                    font_family=$fontFamily,
                    line_spacing=$lineSpacing,
                    paragraph_spacing=$paragraphSpacing,
                    margin=$margin,
                    content_width=$contentWidth,
                    conversion=$conversion,
                    theme=$theme,
                    foreground=$foreground,
                    background=$background,
                    auto_speed=$autoSpeed
                WHERE singleton = 1
                """,
                ("$mode", value.Mode),
                ("$fontSize", value.FontSize),
                ("$fontWeight", (long)value.FontWeight),
                ("$fontFamily", value.FontFamily),
                ("$lineSpacing", value.LineHeight),
                ("$paragraphSpacing", value.ParagraphSpacing),
                ("$margin", value.Margin),
                ("$contentWidth", value.ContentWidth),
                ("$conversion", value.Conversion),
                ("$theme", value.Theme),
                ("$foreground", value.Foreground),
                ("$background", value.Background),
                ("$autoSpeed", value.AutoSpeed));
        }
        SyncOutboxHelper.EnqueueInTransaction(db, "novel_settings", "singleton", "upsert", availableAtMs: 0);
    }

    internal static NovelSearchCleanRule[] ReadSearchRules(DatabaseSession db) => db.Query("""
        SELECT rule_id,pattern,replacement,is_regex,is_enabled,timeout_ms
        FROM windows_novel_search_clean_rules ORDER BY position,rule_id
        """, r => new NovelSearchCleanRule(r.GetString(0), r.GetString(1), r.GetString(2), r.GetBool(3), r.GetBool(4), r.GetInt32(5))).ToArray();

    internal static void SaveSearchRules(DatabaseSession db, IReadOnlyList<NovelSearchCleanRule> rules)
    {
        var ids = rules.Select(r => r.Id).ToHashSet(StringComparer.Ordinal);
        foreach (var old in ReadSearchRules(db))
            if (!ids.Contains(old.Id)) db.Execute("DELETE FROM windows_novel_search_clean_rules WHERE rule_id=$id", ("$id", old.Id));
        for (int i = 0; i < rules.Count; i++)
        {
            var r = rules[i];
            db.Execute("""
                INSERT INTO windows_novel_search_clean_rules(rule_id,position,pattern,replacement,is_regex,is_enabled,timeout_ms)
                VALUES($id,$pos,$pattern,$replacement,$regex,$enabled,$timeout)
                ON CONFLICT(rule_id) DO UPDATE SET position=excluded.position,pattern=excluded.pattern,
                    replacement=excluded.replacement,is_regex=excluded.is_regex,is_enabled=excluded.is_enabled,timeout_ms=excluded.timeout_ms
                """, ("$id", r.Id), ("$pos", i), ("$pattern", r.Pattern), ("$replacement", r.Replacement),
                ("$regex", r.IsRegex), ("$enabled", r.Enabled), ("$timeout", r.TimeoutMs));
        }
    }

    internal static NovelRule[] ReadRules(DatabaseSession db) =>
        db.Query("""
            SELECT rule_id,name,rule_group,pattern,replacement,is_regex,is_enabled,
                   scope_title,scope_content,scope,exclude_scope,sort_order,timeout_ms
            FROM novel_rules
            ORDER BY sort_order, position, rule_id
            """, row => new NovelRule
            {
                Id = row.GetString(0),
                Name = row.GetString(1),
                Group = row.GetString(2),
                Pattern = row.GetString(3),
                Replacement = row.GetString(4),
                IsRegex = row.GetBool(5),
                Enabled = row.GetBool(6),
                ScopeTitle = row.GetBool(7),
                ScopeContent = row.GetBool(8),
                Scope = row.GetString(9),
                ExcludeScope = row.GetString(10),
                Order = row.GetInt64(11),
                TimeoutMillisecond = row.GetInt32(12)
            }).ToArray();

    internal static void ReplaceRules(DatabaseSession db, IReadOnlyList<NovelRule> previous, IReadOnlyList<NovelRule> rules)
    {
        var prevMap = previous.Select((r, i) => (r.Id, Pos: i, Rule: r))
            .ToDictionary(x => x.Id, x => (x.Pos, x.Rule), StringComparer.Ordinal);
        var nextIds = rules.Select(r => r.Id).ToHashSet(StringComparer.Ordinal);
        foreach (var removed in prevMap.Keys)
            if (!nextIds.Contains(removed))
                db.Execute("DELETE FROM novel_rules WHERE rule_id=$id", ("$id", removed));

        for (int i = 0; i < rules.Count; i++)
        {
            var rule = rules[i];
            if (prevMap.TryGetValue(rule.Id, out var old) && old.Pos == i && old.Rule == rule) continue;
            db.Execute("""
                INSERT INTO novel_rules(
                    rule_id,position,name,rule_group,pattern,replacement,is_regex,is_enabled,
                    scope_title,scope_content,scope,exclude_scope,sort_order,timeout_ms)
                VALUES(
                    $id,$pos,$name,$grp,$pattern,$rep,$regex,$enabled,
                    $st,$sc,$scope,$ex,$ord,$timeout)
                ON CONFLICT(rule_id) DO UPDATE SET
                    position=excluded.position,
                    name=excluded.name,
                    rule_group=excluded.rule_group,
                    pattern=excluded.pattern,
                    replacement=excluded.replacement,
                    is_regex=excluded.is_regex,
                    is_enabled=excluded.is_enabled,
                    scope_title=excluded.scope_title,
                    scope_content=excluded.scope_content,
                    scope=excluded.scope,
                    exclude_scope=excluded.exclude_scope,
                    sort_order=excluded.sort_order,
                    timeout_ms=excluded.timeout_ms
                """,
                ("$id", rule.Id),
                ("$pos", i),
                ("$name", rule.Name),
                ("$grp", rule.Group),
                ("$pattern", rule.Pattern),
                ("$rep", rule.Replacement),
                ("$regex", rule.IsRegex),
                ("$enabled", rule.Enabled),
                ("$st", rule.ScopeTitle),
                ("$sc", rule.ScopeContent),
                ("$scope", rule.Scope),
                ("$ex", rule.ExcludeScope),
                ("$ord", rule.Order),
                ("$timeout", rule.TimeoutMillisecond));
        }
        SyncOutboxHelper.EnqueueInTransaction(db, "novel_settings", "singleton", "upsert", availableAtMs: 0);
    }

    internal static bool EntryEquals(NovelEntryRecord? first, NovelEntryRecord? second)
    {
        if (ReferenceEquals(first, second)) return true;
        if (first is null || second is null) return false;
        return first.BookId == second.BookId &&
               first.IdentityKey == second.IdentityKey &&
               first.OnShelf == second.OnShelf &&
               first.AddedAtMs == second.AddedAtMs &&
               first.PinnedAtMs == second.PinnedAtMs &&
               first.ReadAtMs == second.ReadAtMs &&
               first.ChapterCount == second.ChapterCount &&
               first.ContentSignature == second.ContentSignature &&
               Equals(first.Anchor, second.Anchor) &&
               first.Book.InstallationId == second.Book.InstallationId &&
               first.Book.Revision == second.Book.Revision &&
               first.Book.BookUrl == second.Book.BookUrl &&
               first.Book.Name == second.Book.Name &&
               first.Book.Author == second.Book.Author &&
               first.Book.CoverUrl == second.Book.CoverUrl &&
               first.Book.Intro == second.Book.Intro &&
               first.Book.TocUrl == second.Book.TocUrl &&
               first.Book.LatestChapterTitle == second.Book.LatestChapterTitle &&
               StorageValue.StructuralEquals(first.Book.Extras, second.Book.Extras);
    }

    internal static bool RulesEqual(IReadOnlyList<NovelRule> first, IReadOnlyList<NovelRule> second) => first.SequenceEqual(second);

    private static int ReadInt32(Microsoft.Data.Sqlite.SqliteDataReader row, int ordinal)
    {
        long value = row.GetInt64(ordinal);
        if (value < int.MinValue || value > int.MaxValue) throw new StorageException(StorageError.Corrupt);
        return (int)value;
    }

    private static int? ReadInt32Nullable(Microsoft.Data.Sqlite.SqliteDataReader row, int ordinal) => row.IsDBNull(ordinal) ? null : ReadInt32(row, ordinal);
    private static double ReadFinite(double value) => double.IsFinite(value) ? value : throw new StorageException(StorageError.Corrupt);

    private static NovelEntryRecord ReadEntry(Microsoft.Data.Sqlite.SqliteDataReader row, StorageValue? extras)
    {
        var book = new NovelBookRecord(
            row.GetString(7),
            row.GetNullableInt64(8) ?? 1,
            row.GetString(9),
            row.GetString(10),
            row.GetString(11),
            row.GetString(12),
            row.GetString(13),
            row.GetString(14),
            row.GetString(15),
            extras);

        long addedAtRaw = row.GetInt64(3);
        long? addedAtMs = addedAtRaw > 0 ? addedAtRaw : null;
        long? pinnedAtMs = row.GetNullableInt64(4);

        NovelAnchor? anchor = null;
        long? readAtMs = null;
        if (row.GetNullableString(16) is { Length: > 0 } aUrl && row.GetNullableInt64(22) is > 0 and var rawReadAt)
        {
            anchor = new NovelAnchor(
                aUrl,
                row.GetNullableString(17) ?? "",
                row.GetNullableInt32(18) ?? 0,
                row.GetNullableInt32(19) ?? 0,
                row.GetNullableInt32(20) ?? 0,
                row.GetNullableDouble(21) ?? 0,
                row.GetNullableDouble(23) ?? 0, row.GetNullableBool(24) == true);
            readAtMs = rawReadAt;
        }

        return new NovelEntryRecord(
            row.GetString(0),
            row.GetString(1),
            book,
            row.GetBool(2),
            addedAtMs,
            pinnedAtMs,
            readAtMs,
            anchor,
            ReadInt32Nullable(row, 5) ?? 0,
            row.GetNullableString(6) ?? "");
    }
}
