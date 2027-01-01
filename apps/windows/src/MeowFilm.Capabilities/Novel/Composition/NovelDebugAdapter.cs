using MeowFilm.Desktop;
using System.Text.Json;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities;

internal sealed class NovelDebugAdapter(NovelCapability capability) : IDebugModuleAdapter
{
    private static readonly IReadOnlyList<string> NovelTargets =
    [
        "novel.home", "novel.data", "novel.book", "novel.reader", "settings.novel"
    ];

    public string DebugModuleId => capability.Id;
    public object? GetDebugAuxiliaryWindowRoot(string window) =>
        window.Trim().ToLowerInvariant() is "novel_reader" or "novel-reader" or "reader"
            ? capability.DebugView.ReaderWindowRoot
            : null;

    public async Task<byte[]?> CaptureDebugAuxiliaryWindowPngAsync(string window, CancellationToken cancellationToken)
    {
        if (window.Trim().ToLowerInvariant() is not ("novel_reader" or "novel-reader" or "reader")) return null;
        return await capability.DebugView.CaptureReaderWindowPngAsync(cancellationToken);
    }
    public IReadOnlyList<string> SupportedDebugTargets => NovelTargets;

    public string? DescribeCurrentTarget(bool settingsOpen, out string? settingsSection)
    {
        if (settingsOpen)
        {
            settingsSection = capability.DebugSettings.CurrentDebugTab;
            return "settings.novel";
        }
        settingsSection = null;
        return capability.Route switch
        {
            NovelCapability.HomeRoute => "novel.home",
            NovelCapability.DataRoute => "novel.data",
            NovelCapability.ReaderRoute => "novel.reader",
            _ => "novel.home"
        };
    }

    public async Task<bool> TryOpenDebugTargetAsync(string target, JsonElement? parameters, CancellationToken cancellationToken)
    {
        DebugLog.Info(DebugCategories.Novel, "debug.nav", "open.target", new { target, @params = parameters });
        switch (target)
        {
            case "novel.home":
            {
                if (DebugParams.GetString(parameters, "sourceId") is { Length: > 0 } sourceId)
                {
                    await capability.Sources.EnsureReadyAsync(cancellationToken);
                    var source = capability.Sources.Sources.FirstOrDefault(s =>
                        string.Equals(s.InstallationId, sourceId, StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(s.Name, sourceId, StringComparison.OrdinalIgnoreCase))
                        ?? throw DebugApiException.NotFound($"Novel source not found: '{sourceId}'.");
                    capability.Discovery.SelectExploreSource(source);
                }
                await capability.NavigateAsync(NovelCapability.HomeRoute, cancellationToken);
                return true;
            }
            case "novel.data":
            {
                if (DebugParams.GetString(parameters, "sourceId") is { Length: > 0 } sourceId)
                {
                    await capability.Sources.EnsureReadyAsync(cancellationToken);
                    var source = capability.Sources.Sources.FirstOrDefault(s =>
                        string.Equals(s.InstallationId, sourceId, StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(s.Name, sourceId, StringComparison.OrdinalIgnoreCase))
                        ?? throw DebugApiException.NotFound($"Novel source not found: '{sourceId}'.");
                    capability.Discovery.SelectExploreSource(source);
                }
                await capability.Discovery.EnsureHomeLoadedAsync(cancellationToken);
                if (capability.Discovery.DataSections.Count == 0)
                    throw DebugApiException.InvalidState("No novel discovery sections available.");
                var category = DebugParams.GetString(parameters, "category") ?? DebugParams.GetString(parameters, "sectionId");
                int? sectionIdx = DebugParams.GetInt(parameters, "sectionIndex");
                NovelDataSection selected = capability.Discovery.DataSections.Contains(capability.Discovery.ActiveNovelData)
                    ? capability.Discovery.ActiveNovelData
                    : capability.Discovery.DataSections[0];
                if (sectionIdx is { } si)
                {
                    if (si < 0 || si >= capability.Discovery.DataSections.Count)
                        throw DebugApiException.InvalidArgument($"sectionIndex {si} out of range (0..{capability.Discovery.DataSections.Count - 1}).");
                    selected = capability.Discovery.DataSections[si];
                }
                else if (!string.IsNullOrWhiteSpace(category))
                {
                    selected = capability.Discovery.DataSections.FirstOrDefault(s =>
                        string.Equals(s.Key, category, StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(s.Title, category, StringComparison.OrdinalIgnoreCase))
                        ?? throw DebugApiException.NotFound($"Novel section not found: '{category}'.");
                }
                await capability.Discovery.SwitchToDataSectionAsync(selected, cancellationToken);
                return true;
            }
            case "novel.book":
            {
                if (DebugParams.GetString(parameters, "bookId") is { Length: > 0 } bookId)
                {
                    var entry = capability.Library.Entries.FirstOrDefault(e =>
                        string.Equals(e.BookId, bookId, StringComparison.Ordinal) ||
                        string.Equals(e.Book.SourceIdentity, bookId, StringComparison.Ordinal) ||
                        string.Equals(e.Book.BookUrl, bookId, StringComparison.Ordinal));
                    if (entry is not null)
                    {
                        await capability.OpenEntryDirectAsync(entry, cancellationToken);
                        return true;
                    }
                    var card = capability.Discovery.ActiveNovelData.Items.Concat(capability.Discovery.Sections.SelectMany(s => s.Items))
                        .OfType<NovelCardItem>()
                        .FirstOrDefault(c =>
                            string.Equals(c.Book.SourceIdentity, bookId, StringComparison.Ordinal) ||
                            string.Equals(c.Book.BookUrl, bookId, StringComparison.Ordinal));
                    if (card is null)
                        throw DebugApiException.NotFound($"Novel bookId not found: '{bookId}'.");
                    await capability.ReceiveBookAsync(card.Book, cancellationToken);
                    await capability.OpenReaderDirectAsync(cancellationToken);
                    return true;
                }
                if (capability.Session is null) throw DebugApiException.InvalidState("No active novel book session.");
                await capability.OpenReaderDirectAsync(cancellationToken);
                return true;
            }
            case "novel.reader":
            {
                if (capability.Session is null) throw DebugApiException.InvalidState("No active novel session to read.");
                await capability.StartReadingDirectAsync(cancellationToken);
                return true;
            }
            default:
                return false;
        }
    }

    public Task<bool> TryOpenDebugSettingsSectionAsync(string section, CancellationToken cancellationToken)
    {
        if (string.Equals(section, "appearance", StringComparison.OrdinalIgnoreCase))
            return Task.FromResult(true);
        return Task.FromResult(capability.DebugSettings.SelectDebugTab(section));
    }

    public Task<object?> BuildDebugContentAsync(bool settingsOpen, int maxItems, bool includeRaw, CancellationToken cancellationToken)
    {
        if (settingsOpen)
        {
            var snap = capability.DebugSettings.BuildDebugSnapshot();
            return Task.FromResult<object?>(new DebugContent(Target: "settings.novel",
                Kind: "settings",
                Error: string.IsNullOrWhiteSpace(capability.Notice) ? null : capability.Notice,
                Tabs: DesktopDebugTabs.FromDefinitions([("sources", "书源管理"), ("rules", "替换净化"), ("clean", "搜索净化")], capability.DebugSettings.CurrentDebugTab, "settings-section"),
                Rows: capability.DebugSettings.CurrentDebugTab == "clean"
                    ? capability.Library.SearchCleanRules.Take(maxItems).Select((rule, index) => (object)new DebugRow(index,
                        rule.Id, rule.Pattern, rule.Replacement, rule.Enabled, "clean-rule", ["toggle"])).ToArray()
                    : capability.DebugSettings.CurrentDebugTab == "rules"
                    ? capability.Library.Rules.Take(maxItems).Select((rule, index) => (object)new DebugRow(index,
                        rule.Id, rule.Name.Length == 0 ? rule.Pattern : rule.Name, rule.Group, rule.Enabled, "rule", ["toggle"])).ToArray()
                    : capability.Sources.Sources.Take(maxItems).Select((source, index) => (object)new DebugRow(index,
                        source.InstallationId, source.Name, source.Group, source.Enabled, "source", ["toggle"])).ToArray(),
                Settings: snap));
        }

        if (capability.Route == NovelCapability.ReaderRoute && capability.Session is { } readerSession)
        {
            return Task.FromResult<object?>(new DebugContent(Target: "novel.reader",
                Kind: "reader",
                Loading: readerSession.Loading,
                Error: string.IsNullOrWhiteSpace(capability.Notice) ? null : capability.Notice,
                Reader: new
                {
                    bookId = readerSession.Entry.BookId,
                    bookName = readerSession.Book.Name,
                    author = readerSession.Book.Author,
                    sourceId = readerSession.Book.InstallationId,
                    chapterIndex = readerSession.Chapter?.Index,
                    introStage = readerSession.IntroStage,
                    introNoAvailableSource = readerSession.IntroNoAvailableSource,
                    bottomNotice = readerSession.BottomInlineNotice,
                    isAutoSwitchingNextChapter = readerSession.IsAutoSwitchingNextChapter,
                    chapterTitle = readerSession.Chapter?.Name ?? readerSession.ContentTitle,
                    chapterCount = readerSession.Chapters.Count,
                    pageStatus = capability.DebugView.DebugReaderPageStatus,
                    activePanel = capability.DebugView.DebugActiveReaderPanel,
                    autoReading = capability.DebugView.DebugAutoReading,
                    onShelf = readerSession.Entry.OnShelf,
                    ruleCount = capability.Library.Rules.Count,
                    isImmersive = capability.IsImmersive,
                    isImmersiveDark = capability.IsImmersiveDark,
                    loadError = readerSession.LoadError,
                    clickAreaMode = capability.Library.ReadingAppearance.ClickAreaMode,
                    autoReadMode = capability.Library.ReadingAppearance.AutoReadMode,
                    poppedOut = capability.DebugView.IsReaderPoppedOut,
                    readerWindowBounds = capability.DebugView.ReaderWindowBounds,
                    contentWidth = capability.Library.ReadingAppearance.ContentWidth
                }));
        }


        if (capability.Discovery.IsData)
            return Task.FromResult<object?>(BuildDataDebugContent(maxItems));

        return Task.FromResult<object?>(BuildHomeDebugContent(maxItems));
    }

    private object BuildHomeDebugContent(int maxItems)
    {
        var sections = capability.Discovery.Sections.Select((section, index) => (object)new DebugSection(
            index, section.Key, section.Title, "novel", "rail", section.Definition.Options.Count > 0,
            section.Items.Count, ProjectBooks(section.Items, maxItems))).ToArray();

        return new DebugContent(Target: "novel.home",
                Kind: sections.Length == 0 ? "empty" : "sections",
                Loading: capability.Discovery.IsDiscoveryBusy,
                Error: capability.Discovery.HomeState == NovelDiscoveryState.Failed
                ? (capability.Discovery.DiscoveryError.Length > 0 ? capability.Discovery.DiscoveryError : "LOAD_FAILED")
                : null,
                Sections: sections).WithExtra(new { selectedSource = capability.Discovery.ExploreSource is { } src
                ? new { id = src.InstallationId, name = src.Name }
                : null });
    }

    private object BuildDataDebugContent(int maxItems)
    {
        var active = capability.Discovery.DataSections.Contains(capability.Discovery.ActiveNovelData)
            ? capability.Discovery.ActiveNovelData
            : null;
        var tabs = DesktopDebugTabs.FromDefinitions(capability.Discovery.DataSections.Select(section => (section.Key, section.Title)).ToArray(), active?.Key, "category");
        var filters = (active?.FilterRows ?? []).SelectMany(row => row.Options.Select((option, index) =>
            (object)new DebugFilter(row.Key, index, option.Value, option.Label, option.IsSelected))).ToArray();
        object[] sections = active is null ? [] : [new DebugSection(0, active.Key, active.Title, "novel", "grid",
            active.ShowPageAction, active.Items.Count, ProjectBooks(active.Items, maxItems))];

        return new DebugContent(Target: "novel.data",
                Kind: "sections",
                Loading: active?.State == CatalogSectionState.Loading,
                Error: active?.State == CatalogSectionState.Failed ? active.StatusText : null,
                Tabs: tabs,
                Filters: filters,
                Sections: sections,
                HasMore: active?.ShowPageAction ?? false).WithExtra(new { selectedSource = capability.Discovery.ExploreSource is { } src
                ? new { id = src.InstallationId, name = src.Name }
                : null });
    }

    private static object[] ProjectBooks(IEnumerable<ICatalogCardDisplay> items, int maxItems) =>
        items.OfType<NovelCardItem>().Take(maxItems).Select((card, index) => (object)DesktopDebugCatalog.ProjectCard(
            index, card.Book.SourceIdentity, "novel", card.Book.Name, card.Book.Author, card.Book.LatestChapterTitle,
            card.Book.CoverUrl, meta: new { sourceId = card.Book.InstallationId, bookUrl = card.Book.BookUrl })).ToArray();

    public async Task<object?> TryHandleDebugActionAsync(string action, JsonElement? parameters, bool settingsOpen, CancellationToken cancellationToken)
    {
        switch (action)
        {
            case "refresh":
                if (capability.Discovery.IsData)
                {
                    await capability.Discovery.RefreshNovelDataAsync();
                    return new { refreshed = true, route = capability.Route };
                }
                if (capability.Discovery.IsHome)
                {
                    await capability.Discovery.RefreshNovelHomeAsync(cancellationToken);
                    return new { refreshed = true, route = capability.Route, sections = capability.Discovery.Sections.Count };
                }
                return new { refreshed = false, route = capability.Route };

            case "section.more":
            {
                if (!capability.Discovery.IsHome)
                    throw DebugApiException.InvalidState("section.more is only supported on novel.home.");
                var sec = ResolveHomeSection(parameters);
                await capability.Discovery.OpenNovelDataAsync(sec);
                return new { invoked = true, section = sec.Title, route = capability.Route };
            }

            case "section.item.invoke":
            {
                NovelBook book;
                if (capability.Discovery.IsData)
                {
                    book = ResolveNovelCard(capability.Discovery.ActiveNovelData.Items, parameters);
                }
                else if (capability.Discovery.IsHome)
                {
                    var sec = ResolveHomeSection(parameters);
                    book = ResolveNovelCard(sec.Items, parameters);
                }
                else
                {
                    throw DebugApiException.InvalidState("section.item.invoke is only supported on novel.home or novel.data.");
                }
                await capability.OpenBookAsync(book, cancellationToken);
                return new { invoked = true, id = book.SourceIdentity, title = book.Name, route = capability.Route };
            }

            case "tab.select":
            {
                var group = (DebugParams.GetString(parameters, "group") ?? "").Trim().ToLowerInvariant();
                var id = DebugParams.GetString(parameters, "id");
                var idx = DebugParams.GetInt(parameters, "index");
                if (group == "settings-section" || settingsOpen)
                {
                    string key;
                    if (!string.IsNullOrWhiteSpace(id)) key = id;
                    else if (idx is 0) key = "sources";
                    else if (idx is 1) key = "rules";
                    else if (idx is 2) key = "clean";
                    else throw DebugApiException.InvalidArgument("Novel settings tab index must be 0, 1, or 2.");
                    if (!capability.DebugSettings.SelectDebugTab(key)) throw DebugApiException.NotFound($"Unknown novel settings tab '{key}'.");
                    return new { group = "settings-section", selected = key };
                }

                if (capability.Discovery.IsData && capability.Discovery.ActiveNovelData.FilterRows.Count > 0 &&
                    (group == "" || group == "filter" || group == "category" && capability.Discovery.ActiveNovelData.FilterRows.Any(r => r.Key == "category")))
                {
                    // Prefer filter option selection when group is "filter" or matches an option in ActiveNovelData.
                    var row = capability.Discovery.ActiveNovelData.FilterRows[0];
                    if (group == "filter" ||
                        (group != "section" && (idx is not null || row.Options.Any(o =>
                            string.Equals(o.Value, id, StringComparison.OrdinalIgnoreCase) ||
                            string.Equals(o.Label, id, StringComparison.OrdinalIgnoreCase)))))
                    {
                        if (idx is null && string.IsNullOrWhiteSpace(id)) throw DebugApiException.NotFound($"Novel filter option not found: '{id}'.");
                        var option = DebugLookup.ResolveTab(row.Options.ToArray(), parameters, "Novel filter option", (option, key) =>
                            string.Equals(option.Value, key, StringComparison.OrdinalIgnoreCase) || string.Equals(option.Label, key, StringComparison.OrdinalIgnoreCase));
                        await capability.Discovery.SelectNovelDataFilterAsync(option);
                        return new { group = row.Key, selected = option.Label, id = option.Value };
                    }
                }

                if (capability.Discovery.DataSections.Count == 0)
                    throw DebugApiException.InvalidState("No novel sections available.");
                if (idx is null && string.IsNullOrWhiteSpace(id)) throw DebugApiException.NotFound("Novel section tab not found.");
                var target = DebugLookup.ResolveTab(capability.Discovery.DataSections, parameters, "Novel section tab", (section, key) =>
                    string.Equals(section.Key, key, StringComparison.OrdinalIgnoreCase) || string.Equals(section.Title, key, StringComparison.OrdinalIgnoreCase));
                await capability.Discovery.SwitchToDataSectionAsync(target, cancellationToken);
                return new { group = "section", selected = target.Title };
            }

            case "list.item.invoke":
            {
                if (settingsOpen)
                {
                    if (capability.DebugSettings.CurrentDebugTab == "rules")
                    {
                        var rule = DebugLookup.ResolveItem(capability.Library.Rules, parameters, "Novel rule", (item, key) =>
                            string.Equals(item.Id, key, StringComparison.OrdinalIgnoreCase) || string.Equals(item.Name, key, StringComparison.OrdinalIgnoreCase));
                        bool nextEnabled = DebugParams.GetBool(parameters, "enabled") ?? !rule.Enabled;
                        await capability.Library.SaveRulesAsync(capability.Library.Rules.Select(item => item.Id == rule.Id
                            ? item with { Enabled = nextEnabled } : item).ToArray(), cancellationToken);
                        return new { invoked = true, id = rule.Id, enabled = nextEnabled };
                    }
                    if (capability.DebugSettings.CurrentDebugTab == "clean")
                    {
                        var cleanRule = DebugLookup.ResolveItem(capability.Library.SearchCleanRules, parameters, "Novel search clean rule", (item, key) =>
                            string.Equals(item.Id, key, StringComparison.OrdinalIgnoreCase) || string.Equals(item.Pattern, key, StringComparison.OrdinalIgnoreCase));
                        bool nextEnabled = DebugParams.GetBool(parameters, "enabled") ?? !cleanRule.Enabled;
                        await capability.Library.SaveSearchCleanRulesAsync(capability.Library.SearchCleanRules.Select(item => item.Id == cleanRule.Id
                            ? item with { Enabled = nextEnabled } : item).ToArray(), cancellationToken);
                        return new { invoked = true, id = cleanRule.Id, enabled = nextEnabled };
                    }
                    var source = DebugLookup.ResolveItem(capability.Sources.Sources, parameters, "Novel source", (item, key) =>
                        string.Equals(item.InstallationId, key, StringComparison.OrdinalIgnoreCase) || string.Equals(item.Name, key, StringComparison.OrdinalIgnoreCase));
                    bool sourceEnabled = DebugParams.GetBool(parameters, "enabled") ?? !source.Enabled;
                    await capability.Sources.UpdateAsync(source, new { enabled = sourceEnabled }, cancellationToken);
                    return new { invoked = true, id = source.InstallationId, enabled = sourceEnabled };
                }
                var id = DebugParams.GetString(parameters, "id");
                var idxParam = DebugParams.GetInt(parameters, "index");
                if (capability.Route == NovelCapability.ReaderRoute && capability.Session is { } s)
                {
                    int idx = DebugLookup.ResolveIndex(s.Chapters, parameters, "Chapter", (chapter, key) =>
                        string.Equals(chapter.ChapterUrl, key, StringComparison.OrdinalIgnoreCase) || string.Equals(chapter.Name, key, StringComparison.OrdinalIgnoreCase));
                    await s.ReadAsync(idx, token: cancellationToken);
                    if (s.HasContent) await capability.OpenReaderDirectAsync(cancellationToken);
                    return new { invoked = true, chapterIndex = idx, title = s.Chapters[idx].Name };
                }
                if (capability.Discovery.IsData)
                {
                    var book = ResolveNovelCardByListParams(capability.Discovery.ActiveNovelData.Items, id, idxParam);
                    await capability.OpenBookAsync(book, cancellationToken);
                    return new { invoked = true, title = book.Name };
                }
                throw DebugApiException.InvalidState($"list.item.invoke is not supported on route '{capability.Route}'.");
            }

            case "list.load_more":
                if (capability.Discovery.IsData)
                {
                    await capability.Discovery.LoadMoreNovelDataAsync();
                    return new { loadedMore = true, count = capability.Discovery.ActiveNovelData.Items.Count };
                }
                return new { loadedMore = false };

            case "setting.set":
            {
                var key = (DebugParams.GetString(parameters, "key") ?? "").Trim().ToLowerInvariant();
                if (parameters is not { ValueKind: JsonValueKind.Object } obj || !obj.TryGetProperty("value", out var val))
                    throw DebugApiException.InvalidArgument("Missing 'value'.");
                await capability.Library.UpdateAppearanceAsync(current => key switch
                {
                    "fontsize" or "font_size" when val.ValueKind == JsonValueKind.Number && val.TryGetDouble(out var fs) => current with { FontSize = fs },
                    "lineheight" or "line_height" when val.ValueKind == JsonValueKind.Number && val.TryGetDouble(out var lh) => current with { LineHeight = lh },
                    "theme" when val.ValueKind == JsonValueKind.Number && val.TryGetInt32(out var th) &&
                        th >= 0 && th < NovelAppearance.Themes.Length =>
                        current with
                        {
                            Theme = th,
                            StageColor = "",
                            Background = NovelAppearance.Themes[th].Paper,
                            PopupColor = "",
                            Foreground = NovelAppearance.Themes[th].Foreground
                        },
                    "brightness" when val.ValueKind == JsonValueKind.Number && val.TryGetDouble(out var br) =>
                        current with { Brightness = br > 1.0 ? br / 100.0 : br },
                    "margin" when val.ValueKind == JsonValueKind.Number && val.TryGetDouble(out var mg) =>
                        current with { Margin = mg },
                    "topmargin" or "top_margin" when val.ValueKind == JsonValueKind.Number && val.TryGetDouble(out var tm) =>
                        current with { TopMargin = tm },
                    "bottommargin" or "bottom_margin" when val.ValueKind == JsonValueKind.Number && val.TryGetDouble(out var bm) =>
                        current with { BottomMargin = bm },
                    "contentwidth" or "content_width" when val.ValueKind == JsonValueKind.Number && val.TryGetDouble(out var cw) =>
                        current with { ContentWidth = cw },
                    "paragraphspacing" or "paragraph_spacing" when val.ValueKind == JsonValueKind.Number && val.TryGetDouble(out var ps) =>
                        current with { ParagraphSpacing = ps },
                    "animatems" or "animate_ms" when val.ValueKind == JsonValueKind.Number && val.TryGetDouble(out var am) =>
                        current with { AnimateMs = am },
                    "stagecolor" or "stage_color" when val.ValueKind == JsonValueKind.String =>
                        current with { StageColor = val.GetString()! },
                    "popupcolor" or "popup_color" when val.ValueKind == JsonValueKind.String =>
                        current with { PopupColor = val.GetString()! },
                    "background" when val.ValueKind == JsonValueKind.String =>
                        current with { Background = val.GetString()! },
                    "foreground" when val.ValueKind == JsonValueKind.String =>
                        current with { Foreground = val.GetString()! },
                    "autoreadmode" or "auto_read_mode" when val.ValueKind == JsonValueKind.String =>
                        current with { AutoReadMode = val.GetString()! },
                    "clickareamode" or "click_area_mode" when val.ValueKind == JsonValueKind.String =>
                        current with { ClickAreaMode = val.GetString()! },
                    "autospeed" or "auto_speed" when val.ValueKind == JsonValueKind.Number && val.TryGetDouble(out var sp) =>
                        current with { AutoSpeed = sp },
                    "mode" when val.ValueKind == JsonValueKind.String => current with { Mode = val.GetString()! },
                    "conversion" when val.ValueKind == JsonValueKind.String => current with { Conversion = val.GetString()! },
                    "fontweight" when val.ValueKind == JsonValueKind.Number && val.TryGetInt32(out var weight) && weight is >= 100 and <= 900 => current with { FontWeight = weight },
                    "autoswitchsource" when val.ValueKind is JsonValueKind.True or JsonValueKind.False => current with { AutoSwitchSource = val.GetBoolean() },
                    "searchconcurrency" when val.ValueKind == JsonValueKind.Number && val.TryGetInt32(out var searchConcurrency) && searchConcurrency >= 1 => current with { SearchConcurrency = searchConcurrency },
                    "autoswitchconcurrency" when val.ValueKind == JsonValueKind.Number && val.TryGetInt32(out var autoSwitchConcurrency) && autoSwitchConcurrency >= 1 => current with { AutoSwitchConcurrency = autoSwitchConcurrency },
                    _ => throw DebugApiException.InvalidArgument($"Unsupported novel setting key/value for '{key}'.")
                }, cancellationToken);
                return new { saved = true, domain = "novel", key, appearance = capability.Library.Appearance };
            }

            case "setting.action":
            {
                var cmd = (DebugParams.GetString(parameters, "command") ?? "").Trim().ToLowerInvariant();
                if (cmd == "open_dialog")
                {
                    var initialText = DebugParams.GetString(parameters, "text") ?? DebugParams.GetString(parameters, "url");
                    if (parameters is { ValueKind: JsonValueKind.Object } dialogParams && dialogParams.TryGetProperty("urls", out var dialogUrls))
                    {
                        if (dialogUrls.ValueKind != JsonValueKind.Array) throw DebugApiException.InvalidArgument("'urls' must be an array.");
                        var joined = dialogUrls.EnumerateArray().Select(value => value.ValueKind == JsonValueKind.String ? value.GetString()! : throw DebugApiException.InvalidArgument("'urls' values must be strings.")).ToArray();
                        initialText = string.Join(Environment.NewLine, new[] { initialText }.Where(value => !string.IsNullOrWhiteSpace(value)).Concat(joined));
                    }
                    return capability.DebugSettings.DebugOpenDialog(DebugParams.GetString(parameters, "dialog") ?? "", DebugParams.GetString(parameters, "sourceId"), initialText);
                }
                if (cmd == "scroll_source_editor") return capability.DebugSettings.DebugScrollSourceEditor(DebugParams.GetDouble(parameters, "ratio") ?? 0.5);
                if (cmd == "close_dialog") return capability.DebugSettings.DebugCloseDialog();
                if (cmd is "toggle" or "toggle_source")
                {
                    var source = DebugLookup.ResolveItem(capability.Sources.Sources, parameters, "Novel source", (item, key) =>
                        string.Equals(item.InstallationId, key, StringComparison.OrdinalIgnoreCase) || string.Equals(item.Name, key, StringComparison.OrdinalIgnoreCase),
                        idKeys: ["sourceId", "id"]);
                    bool nextEnabled = DebugParams.GetBool(parameters, "enabled") ?? !source.Enabled;
                    await capability.Sources.UpdateAsync(source, new { enabled = nextEnabled }, cancellationToken);
                    return new { executed = true, domain = "novel", command = cmd, id = source.InstallationId, enabled = nextEnabled };
                }
                if (cmd is "source.detect" or "source.set_enabled_search")
                {
                    var source = DebugLookup.ResolveItem(capability.Sources.Sources, parameters, "Novel source", (item, key) =>
                        string.Equals(item.InstallationId, key, StringComparison.OrdinalIgnoreCase) || string.Equals(item.Name, key, StringComparison.OrdinalIgnoreCase),
                        idKeys: ["sourceId", "id"]);
                    if (cmd == "source.detect") await capability.Sources.ProbeAsync(source, cancellationToken);
                    else
                    {
                        bool enabledSearch = DebugParams.GetBool(parameters, "enabledSearch") ?? !source.EnabledSearch;
                        await capability.Sources.UpdateAsync(source, new { enabledSearch }, cancellationToken);
                    }
                    var saved = capability.Sources.Sources.Single(item => item.InstallationId == source.InstallationId);
                    return new { executed = true, domain = "novel", command = cmd, id = saved.InstallationId, saved.Enabled,
                        saved.EnabledExplore, saved.EnabledSearch, detectionResult = saved.Detection?.Result };
                }
                if (cmd is "source.set_enabled")
                {
                    bool enabled = DebugParams.GetBool(parameters, "enabled") ?? throw DebugApiException.InvalidArgument("Missing boolean 'enabled'.");
                    if (parameters is not { ValueKind: JsonValueKind.Object } obj ||
                        !obj.TryGetProperty("sourceIds", out var sourceIds) || sourceIds.ValueKind != JsonValueKind.Array || sourceIds.GetArrayLength() == 0)
                        throw DebugApiException.InvalidArgument("Missing non-empty 'sourceIds' array.");
                    var matched = sourceIds.EnumerateArray().Select(value =>
                    {
                        var id = value.ValueKind == JsonValueKind.String ? value.GetString()! : throw DebugApiException.InvalidArgument("'sourceIds' values must be strings.");
                        return capability.Sources.Sources.FirstOrDefault(source => source.InstallationId == id)
                            ?? throw DebugApiException.NotFound($"Novel source not found: '{id}'.");
                    }).ToArray();
                    await capability.Sources.UpdateBatchAsync(matched.Select(source => (source, (object)new { enabled })).ToArray(), cancellationToken);
                    return new { executed = true, domain = "novel", command = cmd, count = matched.Length, enabled };
                }
                if (cmd is "refresh_sources" or "reload_sources")
                {
                    await capability.Sources.RefreshAsync(cancellationToken);
                    return new { executed = true, domain = "novel", command = cmd, sourceCount = capability.Sources.Sources.Count };
                }
                if (cmd is "import_sources")
                {
                    var text = DebugParams.GetString(parameters, "text");
                    var url = DebugParams.GetString(parameters, "url");
                    if (parameters is { ValueKind: JsonValueKind.Object } sourceParams && sourceParams.TryGetProperty("urls", out var urls))
                    {
                        if (urls.ValueKind != JsonValueKind.Array) throw DebugApiException.InvalidArgument("'urls' must be an array.");
                        var importedUrls = urls.EnumerateArray().Select(value => value.ValueKind == JsonValueKind.String ? value.GetString()! : throw DebugApiException.InvalidArgument("'urls' values must be strings.")).ToArray();
                        url = string.Join(Environment.NewLine, new[] { url }.Where(value => !string.IsNullOrWhiteSpace(value)).Concat(importedUrls));
                    }
                    var fileName = DebugParams.GetString(parameters, "fileName");
                    var imported = await capability.Sources.ImportAsync(text, url, fileName, cancellationToken);
                    return new { executed = true, domain = "novel", command = cmd, imported, sourceCount = capability.Sources.Sources.Count };
                }
                throw DebugApiException.InvalidArgument($"Unsupported novel settings command '{cmd}'.");
            }

            default:
                return null;
        }
    }

    private NovelHomeSection ResolveHomeSection(JsonElement? parameters)
    {
        if (capability.Discovery.Sections.Count == 0) throw DebugApiException.InvalidState("No novel sections available.");
        return DebugLookup.ResolveSection(capability.Discovery.Sections.ToArray(), parameters, "Novel section", (section, id) =>
            string.Equals(section.Key, id, StringComparison.OrdinalIgnoreCase) || string.Equals(section.Title, id, StringComparison.OrdinalIgnoreCase));
    }
    private static NovelBook ResolveNovelCard(IReadOnlyList<ICatalogCardDisplay> rawItems, JsonElement? parameters)
    {
        var items = rawItems.OfType<NovelCardItem>().ToArray();
        if (items.Length == 0) throw DebugApiException.InvalidState("Target novel section has no items.");
        return DebugLookup.ResolveSectionItem(items, parameters, "Novel item", (card, id) =>
            string.Equals(card.Book.SourceIdentity, id, StringComparison.OrdinalIgnoreCase) ||
            string.Equals(card.Book.BookUrl, id, StringComparison.OrdinalIgnoreCase) || string.Equals(card.Book.Name, id, StringComparison.OrdinalIgnoreCase)).Book;
    }
    private static NovelBook ResolveNovelCardByListParams(IReadOnlyList<ICatalogCardDisplay> items, string? id, int? index) =>
        ResolveNovelCard(items, JsonSerializer.SerializeToElement(new { itemId = id, itemIndex = index }));

    public async Task<object?> TryDebugNovelCommandAsync(string command, JsonElement? parameters, CancellationToken cancellationToken)
    {
        DebugLog.Info(DebugCategories.Novel, "debug.command", "novel." + command, new { @params = parameters });
        switch (command)
        {
            case "popout_reader":
                capability.DebugView.PopoutReader();
                return new { poppedOut = capability.DebugView.IsReaderPoppedOut, bounds = capability.DebugView.ReaderWindowBounds };
            case "dock_reader":
                await capability.DebugView.DockReaderAsync(cancellationToken);
                return new { poppedOut = capability.DebugView.IsReaderPoppedOut, route = capability.Route };
            case "reader_window_state":
                return new
                {
                    poppedOut = capability.DebugView.IsReaderPoppedOut,
                    bounds = capability.DebugView.ReaderWindowBounds,
                    activePanel = capability.DebugView.IsReaderPoppedOut ? capability.DebugView.DebugActiveReaderPanel : null,
                    pageStatus = capability.DebugView.IsReaderPoppedOut ? capability.DebugView.DebugReaderPageStatus : null,
                    autoReading = capability.DebugView.IsReaderPoppedOut ? capability.DebugView.DebugAutoReading : (bool?)null
                };
            case "panel":
                if (capability.Route != NovelCapability.ReaderRoute && !capability.DebugView.IsReaderPoppedOut)
                    throw DebugApiException.InvalidState("Not currently in novel reader.");
                return await capability.DebugView.DebugSetReaderPanelAsync(DebugParams.GetString(parameters, "panel") ?? "none", cancellationToken);
            case "seek_ratio":
                if (capability.Route != NovelCapability.ReaderRoute && !capability.DebugView.IsReaderPoppedOut)
                    throw DebugApiException.InvalidState("Not currently in novel reader.");
                return await capability.DebugView.DebugSeekReaderRatioAsync(DebugParams.GetDouble(parameters, "ratio") ?? 0);
            case "wheel":
                if (capability.Route != NovelCapability.ReaderRoute && !capability.DebugView.IsReaderPoppedOut)
                    throw DebugApiException.InvalidState("Not currently in novel reader.");
                return await capability.DebugView.DebugReaderWheelAsync(DebugParams.GetInt(parameters, "delta") ?? -120);
            case "tap":
                if (capability.Route != NovelCapability.ReaderRoute && !capability.DebugView.IsReaderPoppedOut)
                    throw DebugApiException.InvalidState("Not currently in novel reader.");
                return await capability.DebugView.DebugReaderTapAsync(
                    DebugParams.GetDouble(parameters, "xRatio") ?? 0.5,
                    DebugParams.GetDouble(parameters, "yRatio") ?? 0.5);
            case "drag":
                if (capability.Route != NovelCapability.ReaderRoute && !capability.DebugView.IsReaderPoppedOut)
                    throw DebugApiException.InvalidState("Not currently in novel reader.");
                return await capability.DebugView.DebugReaderDragAsync(
                    DebugParams.GetDouble(parameters, "startXRatio") ?? 0.5,
                    DebugParams.GetDouble(parameters, "startYRatio") ?? 0.7,
                    DebugParams.GetDouble(parameters, "endXRatio") ?? 0.5,
                    DebugParams.GetDouble(parameters, "endYRatio") ?? 0.2,
                    DebugParams.GetInt(parameters, "steps") ?? 8);
            case "auto_read":
            {
                if (capability.Route != NovelCapability.ReaderRoute && !capability.DebugView.IsReaderPoppedOut)
                    throw DebugApiException.InvalidState("Not currently in novel reader.");
                bool nextEnabled = DebugParams.GetBool(parameters, "enabled") ?? !capability.DebugView.DebugAutoReading;
                string targetPanel = nextEnabled
                    ? (DebugParams.GetBool(parameters, "showPanel") == true ? "auto_panel" : "auto_read")
                    : "none";
                return await capability.DebugView.DebugSetReaderPanelAsync(targetPanel, cancellationToken);
            }
            case "open_book":
            {
                var bookId = DebugParams.GetString(parameters, "bookId") ?? throw DebugApiException.InvalidArgument("open_book requires 'bookId'.");
                var entry = capability.Library.Entries.FirstOrDefault(e => string.Equals(e.BookId, bookId, StringComparison.Ordinal))
                    ?? throw DebugApiException.NotFound($"BookId not found: '{bookId}'.");
                await capability.OpenEntryDirectAsync(entry, cancellationToken);
                return new { opened = true, bookId, name = entry.Book.Name };
            }
            case "start_reading":
                if (capability.Session is null) throw DebugApiException.InvalidState("No active novel book session.");
                await capability.StartReadingDirectAsync(cancellationToken);
                return new { reading = capability.Route == NovelCapability.ReaderRoute, chapter = capability.Session.Chapter?.Name };
            case "select_chapter":
            {
                var s = capability.Session ?? throw DebugApiException.InvalidState("No active novel session.");
                int idx = DebugParams.GetInt(parameters, "index") ?? throw DebugApiException.InvalidArgument("select_chapter requires 'index'.");
                if (idx < 0 || idx >= s.Chapters.Count) throw DebugApiException.InvalidArgument("Chapter index out of range.");
                await s.ReadAsync(idx, token: cancellationToken);
                return new { chapterIndex = idx, title = s.Chapter?.Name };
            }
            case "next_chapter":
            {
                var s = capability.Session ?? throw DebugApiException.InvalidState("No active novel session.");
                int next = (s.Chapter?.Index ?? -1) + 1;
                if (next < 0 || next >= s.Chapters.Count) throw DebugApiException.InvalidState("Already at last chapter.");
                await s.ReadAsync(next, token: cancellationToken);
                return new { chapterIndex = next, title = s.Chapter?.Name };
            }
            case "prev_chapter":
            {
                var s = capability.Session ?? throw DebugApiException.InvalidState("No active novel session.");
                int prev = (s.Chapter?.Index ?? 0) - 1;
                if (prev < 0 || prev >= s.Chapters.Count) throw DebugApiException.InvalidState("Already at first chapter.");
                await s.ReadAsync(prev, token: cancellationToken);
                return new { chapterIndex = prev, title = s.Chapter?.Name };
            }
            case "next_page":
            {
                if (capability.Route != NovelCapability.ReaderRoute && !capability.DebugView.IsReaderPoppedOut)
                    throw DebugApiException.InvalidState("Not currently in novel reader.");
                bool turned = await capability.DebugView.DebugTurnReaderPageAsync(1);
                return new { turned, pageStatus = capability.DebugView.DebugReaderPageStatus };
            }
            case "prev_page":
            {
                if (capability.Route != NovelCapability.ReaderRoute && !capability.DebugView.IsReaderPoppedOut)
                    throw DebugApiException.InvalidState("Not currently in novel reader.");
                bool turned = await capability.DebugView.DebugTurnReaderPageAsync(-1);
                return new { turned, pageStatus = capability.DebugView.DebugReaderPageStatus };
            }
            case "switch_source":
            {
                var s = capability.Session ?? throw DebugApiException.InvalidState("No active novel session.");
                var sourceId = DebugParams.GetString(parameters, "sourceId");
                var sourceIdx = DebugParams.GetInt(parameters, "sourceIndex");
                if (sourceId is null && sourceIdx is null)
                    throw DebugApiException.InvalidArgument("switch_source requires 'sourceId' or 'sourceIndex'.");
                using var consumer = await capability.AcquireSearchAsync(s.Book.Name, cancellationToken);
                consumer.SetActive(true);
                await consumer.StartAsync(cancellationToken);
                var match = await capability.Rules.SourceCandidatesAsync(consumer.Snapshot.Candidates, s.Book, cancellationToken);
                var keys = match.Candidates.Where(candidate => candidate.SameBook)
                    .Select(candidate => candidate.InstallationId + "\n" + candidate.BookUrl).ToHashSet(StringComparer.Ordinal);
                var candidates = consumer.Snapshot.Candidates.Where(book => keys.Contains(book.SourceIdentity) && capability.Sources.Sources.Any(source => source.InstallationId == book.InstallationId && source.Revision == book.Revision && source.CanSearch)).ToArray();
                    var picked = DebugLookup.ResolveItem(candidates, parameters, "Book source candidate",
                        (book, key) => string.Equals(book.InstallationId, key, StringComparison.OrdinalIgnoreCase),
                        ["sourceIndex"], ["sourceId"], defaultIndex: null);
                    bool confirmedUnknown = DebugParams.GetBool(parameters, "confirmUnknown") ?? false;
                    await s.SwitchSourceAsync(picked, cancellationToken, confirmedUnknown: confirmedUnknown);
                    return new { switched = true, sourceId = s.Book.InstallationId, bookName = s.Book.Name, chapter = s.Chapter?.Name };
            }
            case "toggle_shelf":
            {
                var s = capability.Session ?? throw DebugApiException.InvalidState("No active novel session.");
                await s.ShelfAsync(cancellationToken);
                return new { onShelf = s.Entry.OnShelf };
            }
            default:
                return null;
        }
    }
}
