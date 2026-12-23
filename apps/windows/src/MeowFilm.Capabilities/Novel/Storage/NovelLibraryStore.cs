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
    internal static (NovelEntryRecord[] Entries, NovelAppearance Appearance, NovelRule[] Rules) LoadAll(DatabaseSession db)
    {
        var entries = db.Query("""
            SELECT b.book_id,b.identity_key,b.on_shelf,b.added_at_ms,b.pinned_at_ms,e.chapter_count,e.content_signature,
                   b.installation_id,e.book_revision,b.book_url,b.name,b.author,b.cover_url,b.intro,b.toc_url,b.latest_chapter_title,
                   p.chapter_url,p.chapter_title,p.chapter_index,p.block_index,p.utf16_offset,p.ratio,p.read_at_ms,e.subline_ratio,e.in_title_zone
            FROM novel_books b
            LEFT JOIN windows_novel_book_extras e ON e.book_id=b.book_id
            LEFT JOIN novel_progress p ON p.book_id=b.book_id
            ORDER BY e.position, b.book_id
            """, row => ReadEntry(row, null)).ToArray();

        var appearance = ReadAppearance(db) ?? new NovelAppearance();
        var rules = ReadRules(db);
        return (entries, appearance, rules);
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

    internal static NovelEntryRecord[] FindConflictingEntries(DatabaseSession db, NovelEntryRecord entry) =>
        db.Query("""
            SELECT b.book_id,b.identity_key,b.on_shelf,b.added_at_ms,b.pinned_at_ms,e.chapter_count,e.content_signature,
                   b.installation_id,e.book_revision,b.book_url,b.name,b.author,b.cover_url,b.intro,b.toc_url,b.latest_chapter_title,
                   p.chapter_url,p.chapter_title,p.chapter_index,p.block_index,p.utf16_offset,p.ratio,p.read_at_ms,e.subline_ratio,e.in_title_zone
            FROM novel_books b
            LEFT JOIN windows_novel_book_extras e ON e.book_id=b.book_id
            LEFT JOIN novel_progress p ON p.book_id=b.book_id
            WHERE b.book_id<>$bookId
              AND ((b.installation_id=$inst AND b.book_url=$bookUrl)
                   OR ($identity<>'' AND b.identity_key=$identity))
            ORDER BY COALESCE(p.read_at_ms, 0) DESC, b.added_at_ms ASC, b.book_id ASC
            """,
            row => ReadEntry(row, null),
            ("$bookId", entry.BookId),
            ("$inst", entry.Book.InstallationId),
            ("$bookUrl", entry.Book.BookUrl),
            ("$identity", entry.IdentityKey)).ToArray();

    internal static (NovelEntryRecord Saved, string[] RemovedIds) UpsertEntry(DatabaseSession db, NovelEntryRecord entry)
    {
        var conflicts = FindConflictingEntries(db, entry);
        var removedIds = Array.Empty<string>();
        if (conflicts.Length > 0)
        {
            removedIds = conflicts.Select(c => c.BookId).ToArray();
            var merged = entry;
            foreach (var conflict in conflicts)
            {
                bool onShelf = merged.OnShelf || conflict.OnShelf;
                long? addedAt = merged.AddedAtMs;
                if (onShelf)
                {
                    if (conflict.OnShelf && conflict.AddedAtMs is { } conflictAdded)
                        addedAt = addedAt is { } currentAdded ? Math.Min(currentAdded, conflictAdded) : conflictAdded;
                }
                else
                {
                    addedAt = null;
                }
                long? pinnedAt = onShelf
                    ? (merged.PinnedAtMs is { } currentPinned && conflict.PinnedAtMs is { } conflictPinned
                        ? Math.Max(currentPinned, conflictPinned)
                        : merged.PinnedAtMs ?? conflict.PinnedAtMs)
                    : null;
                long? readAt = merged.ReadAtMs;
                NovelAnchor? anchor = merged.Anchor;
                int chapterCount = merged.ChapterCount;
                string contentSignature = merged.ContentSignature;
                if (readAt is null && anchor is null && conflict.ReadAtMs is not null && conflict.Anchor is not null)
                {
                    readAt = conflict.ReadAtMs;
                    anchor = conflict.Anchor;
                    if (chapterCount == 0 && conflict.ChapterCount > 0) chapterCount = conflict.ChapterCount;
                    if (contentSignature.Length == 0 && conflict.ContentSignature.Length > 0) contentSignature = conflict.ContentSignature;
                }
                merged = merged with
                {
                    OnShelf = onShelf,
                    AddedAtMs = addedAt,
                    PinnedAtMs = pinnedAt,
                    ReadAtMs = readAt,
                    Anchor = anchor,
                    ChapterCount = chapterCount,
                    ContentSignature = contentSignature
                };
                db.Execute("DELETE FROM novel_books WHERE book_id=$id", ("$id", conflict.BookId));
            }
            entry = merged;
        }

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

        TypedValueNodes.Replace(db, "novel_book_variables", [("book_id", entry.BookId)], entry.Book.Extras);
        return (entry, removedIds);
    }

    internal static bool DeleteEntry(DatabaseSession db, string bookId) =>
        db.Execute("DELETE FROM novel_books WHERE book_id=$id", ("$id", bookId)) > 0;

    internal static NovelAppearance? ReadAppearance(DatabaseSession db) =>
        db.TryQuerySingle("""
            SELECT s.mode,s.font_size,s.font_weight,s.font_family,s.line_spacing,s.paragraph_spacing,s.margin,s.content_width,
                   s.conversion,s.theme,s.foreground,s.background,s.background_image_blob,s.auto_speed,
                   p.auto_switch_source,p.click_zones_csv,p.animate_ms,p.brightness,p.font_weight,p.letter_spacing,p.title_size,p.title_top_spacing,p.title_bottom_spacing,p.paragraph_indent,p.tip_header_left,p.tip_header_center,p.tip_header_right,p.tip_footer_left,p.tip_footer_center,p.tip_footer_right,p.header_show_divider,p.footer_show_divider
            FROM novel_reading_settings s LEFT JOIN windows_novel_preferences p ON p.singleton=s.singleton
            WHERE s.singleton = 1
            """, row =>
            {
                var baseValue = new NovelAppearance
                {
                Mode = row.GetString(0),
                FontSize = row.GetDouble(1),
                Bold = row.GetDouble(2) >= 600.0,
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
                ClickZonesCsv = string.Join(',', row.GetString(15).Split(',').Select(t => t == "prev" ? "previous" : t)),
                AnimateMs = row.GetDouble(16),
                Brightness = row.GetDouble(17) / 100,
                FontWeight = (int)row.GetDouble(18),
                LetterSpacing = row.GetDouble(19),
                TitleSize = row.GetDouble(20),
                TitleTopSpacing = row.GetDouble(21),
                TitleBottomSpacing = row.GetDouble(22),
                ParagraphIndent = row.GetDouble(23),
                TipHeaderLeft = row.GetString(24) == "title" ? "book" : row.GetString(24),
                TipHeaderCenter = row.GetString(25) == "title" ? "book" : row.GetString(25),
                TipHeaderRight = row.GetString(26) == "title" ? "book" : row.GetString(26),
                TipFooterLeft = row.GetString(27) == "title" ? "book" : row.GetString(27),
                TipFooterCenter = row.GetString(28) == "title" ? "book" : row.GetString(28),
                TipFooterRight = row.GetString(29) == "title" ? "book" : row.GetString(29),
                HeaderShowDivider = row.GetBool(30),
                FooterShowDivider = row.GetBool(31)
                };
            }, out var value)
            ? value
            : null;

    internal static void SaveAppearance(DatabaseSession db, NovelAppearance value)
    {
        db.Execute("""
            INSERT INTO windows_novel_preferences(singleton,auto_switch_source,click_zones_csv,animate_ms,brightness,font_weight,letter_spacing,title_size,title_top_spacing,title_bottom_spacing,paragraph_indent,tip_header_left,tip_header_center,tip_header_right,tip_footer_left,tip_footer_center,tip_footer_right,header_show_divider,footer_show_divider)
            VALUES(1,$auto_switch_source,$click_zones_csv,$animate_ms,$brightness,$font_weight,$letter_spacing,$title_size,$title_top_spacing,$title_bottom_spacing,$paragraph_indent,$tip_header_left,$tip_header_center,$tip_header_right,$tip_footer_left,$tip_footer_center,$tip_footer_right,$header_show_divider,$footer_show_divider)
            ON CONFLICT(singleton) DO UPDATE SET
                auto_switch_source=excluded.auto_switch_source,
                click_zones_csv=excluded.click_zones_csv,
                animate_ms=excluded.animate_ms,
                brightness=excluded.brightness,
                font_weight=excluded.font_weight,
                letter_spacing=excluded.letter_spacing,
                title_size=excluded.title_size,
                title_top_spacing=excluded.title_top_spacing,
                title_bottom_spacing=excluded.title_bottom_spacing,
                paragraph_indent=excluded.paragraph_indent,
                tip_header_left=excluded.tip_header_left,
                tip_header_center=excluded.tip_header_center,
                tip_header_right=excluded.tip_header_right,
                tip_footer_left=excluded.tip_footer_left,
                tip_footer_center=excluded.tip_footer_center,
                tip_footer_right=excluded.tip_footer_right,
                header_show_divider=excluded.header_show_divider,
                footer_show_divider=excluded.footer_show_divider
            """,
            ("$auto_switch_source", value.AutoSwitchSource),
            ("$click_zones_csv", string.Join(',', value.ClickZonesCsv.Split(',').Select(t => t == "previous" ? "prev" : t))),
            ("$animate_ms", Math.Clamp((int)Math.Round(value.AnimateMs), 0, 500)),
            ("$brightness", Math.Clamp((int)Math.Round(value.Brightness * 100), 20, 100)),
            ("$font_weight", Math.Clamp(value.FontWeight, 100, 900)),
            ("$letter_spacing", value.LetterSpacing),
            ("$title_size", value.TitleSize),
            ("$title_top_spacing", value.TitleTopSpacing),
            ("$title_bottom_spacing", value.TitleBottomSpacing),
            ("$paragraph_indent", Math.Clamp((int)Math.Round(value.ParagraphIndent), 0, 6)),
            ("$tip_header_left", value.TipHeaderLeft == "book" ? "title" : value.TipHeaderLeft),
            ("$tip_header_center", value.TipHeaderCenter == "book" ? "title" : value.TipHeaderCenter),
            ("$tip_header_right", value.TipHeaderRight == "book" ? "title" : value.TipHeaderRight),
            ("$tip_footer_left", value.TipFooterLeft == "book" ? "title" : value.TipFooterLeft),
            ("$tip_footer_center", value.TipFooterCenter == "book" ? "title" : value.TipFooterCenter),
            ("$tip_footer_right", value.TipFooterRight == "book" ? "title" : value.TipFooterRight),
            ("$header_show_divider", value.HeaderShowDivider),
            ("$footer_show_divider", value.FooterShowDivider));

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
            ("$fontWeight", (double)value.FontWeight),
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
            row.GetNullableInt32(5) ?? 0,
            row.GetNullableString(6) ?? "");
    }
}
