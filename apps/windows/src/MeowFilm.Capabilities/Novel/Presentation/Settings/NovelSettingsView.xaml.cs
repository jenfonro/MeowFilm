using System.ComponentModel;
using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;

namespace MeowFilm.Capabilities;

public sealed partial class NovelSettingsView : UserControl, IDisposable
{
    private readonly NovelCapability module;
    private readonly Button sourceSort, sourceGroups, sourceMore, ruleGroups, ruleMore;
    private FrameworkElement? activeDialogSurface;
    private NovelSourceEditor? activeSourceEditor;
    private readonly Dictionary<string, NovelSettingsSourceRow> sourceRows = new(StringComparer.Ordinal);
    private readonly HashSet<Grid> sourceRowGrids = [];
    private CancellationTokenSource? batchDetection;
    private bool? sourceWide;
    private static readonly ManagementColumn[] SourceColumns =
    [
        new("书源名称", new(1.8, GridUnitType.Star), 120, Alignment: HorizontalAlignment.Left),
        new("检测状态", new(1, GridUnitType.Star), 96),
        new("启用", new(64, GridUnitType.Pixel), 60),
        new("发现", new(64, GridUnitType.Pixel), 60),
        new("搜索", new(64, GridUnitType.Pixel), 60),
        new("操作", new(172, GridUnitType.Pixel), 168)
    ];
    private readonly Dictionary<string, MenuFlyout> ruleRowMenus = new(StringComparer.Ordinal);
    private string tab = "sources", sourceQuery = "", ruleQuery = "";
    private string? sourceGroup, sourceProtocol, ruleGroup;
    private int sourceStatus, sort;
    private bool reverse, ungroupedRules, disposed, shuttingDown, switchingTab, admitting = true;
    private CancellationTokenSource pending = new();
    private Task? activeRun;
    private readonly IDisposable visibility;

    internal string CurrentDebugTab => tab;

    internal bool SelectDebugTab(string nextTab)
    {
        var normalized = nextTab.Trim().ToLowerInvariant();
        if (normalized is not ("sources" or "rules" or "clean")) return false;
        if (tab == normalized) return true;
        SetTab(normalized);
        return true;
    }

    internal object BuildDebugSnapshot() => new
    {
        domain = "novel",
        section = tab,
        tabs = DesktopDebugTabs.FromDefinitions([("sources", "书源管理"), ("rules", "替换净化"), ("clean", "搜索净化")], tab, "settings-section"),
        sourceCount = module.Sources.Sources.Count,
        enabledSourceCount = module.Sources.Sources.Count(s => s.Enabled),
        ruleCount = module.Library.Rules.Count,
        searchCleanRuleCount = module.Library.SearchCleanRules.Count,
        autoSwitchSource = module.Library.Appearance.AutoSwitchSource,
        autoSwitchConcurrency = module.Library.Appearance.AutoSwitchConcurrency,
        appearance = module.Library.Appearance,
        sources = module.Sources.Sources.Take(100).Select((s, i) => new
        {
            index = i,
            installationId = s.InstallationId,
            name = s.Name,
            url = s.SourceUrl,
            group = s.Group,
            protocol = s.Protocol,
            enabled = s.Enabled,
            enabledExplore = s.EnabledExplore,
            enabledSearch = s.EnabledSearch,
            detectionResult = s.Detection?.Result,
            errorCode = s.ErrorCode
        }).ToArray()
    };

    internal NovelSettingsView(NovelCapability module)
    {
        this.module = module;
        InitializeComponent();
        sourceSort = MenuButton("\uE8CB", "排序"); sourceGroups = MenuButton("\uE71C", "分组与协议"); sourceMore = MenuButton("\uE710", "添加书源");
        ruleGroups = MenuButton("\uE71C", "分组"); ruleMore = MenuButton("\uE712", "更多");
        foreach (var button in new[] { sourceSort, sourceGroups, sourceMore }) SourceList.Tools.Children.Add(button);
        foreach (var button in new[] { ruleGroups, ruleMore }) RuleList.Tools.Children.Add(button);
        SourceList.Search.PlaceholderText = "搜索书源"; AutomationProperties.SetName(SourceList.Search, "搜索书源");
        RuleList.Search.PlaceholderText = "搜索替换规则"; AutomationProperties.SetName(RuleList.Search, "搜索替换规则");
        SearchRuleList.Search.PlaceholderText = "搜索净化规则"; AutomationProperties.SetName(SearchRuleList.Search, "搜索净化规则");
        SourceList.Search.TextChanged += (_, _) => { sourceQuery = SourceList.Search.Text; RefreshSources(); };
        RuleList.Search.TextChanged += (_, _) => { ruleQuery = RuleList.Search.Text; RefreshRules(); };
        SearchRuleList.Search.TextChanged += (_, _) => { ruleQuery = SearchRuleList.Search.Text; RefreshSearchRules(); };
        SearchRuleList.Delete += () => Run(ct => RemoveSearchRulesAsync(module.Library.SearchCleanRules.Where(r => SearchRuleList.Selected.Contains(r.Id)).ToArray(), ct));
        SourceList.Delete += () => Run(ct => RemoveSourcesAsync(module.Sources.Sources.Where(s => SourceList.Selected.Contains(s.InstallationId)).ToArray(), ct));
        RuleList.Delete += () => Run(ct => RemoveRulesAsync(module.Library.Rules.Where(r => RuleList.Selected.Contains(r.Id)).ToArray(), ct));
        SyncSourceColumns(SourceList.ActualWidth);
        InitSourceMenus();
        InitRuleMenus();
        ApplyTabVisuals();
        visibility = DesktopVisual.ObserveVisibility(this, visible =>
        {
            if (disposed || shuttingDown) return;
            if (!visible) { admitting = false; batchDetection?.Cancel(); return; }
            admitting = true; Resume();
            RefreshActiveTab();
            Run(async ct => { await module.Library.InitializeAsync(ct); await module.Sources.EnsureReadyAsync(ct); RefreshActiveTab(); }, waitPrevious: true);
        });
    }

    internal object DebugOpenDialog(string dialog, string? sourceId = null, string? initialText = null)
    {
        switch (dialog)
        {
            case "new_source": Run(ct => EditSourceAsync(null, "legado", ct)); break;
            case "edit_source":
                var source = sourceId is null ? module.Sources.Sources.FirstOrDefault() : module.Sources.Sources.FirstOrDefault(x => x.InstallationId == sourceId);
                if (source is null) throw DebugApiException.NotFound("Novel source not found.");
                Run(ct => EditSourceAsync(source, source.Protocol, ct)); break;
            case "import_sources":
            case "import_source_url":
                SetTab("sources");
                Run(ct => ImportFromAsync(this, ct, initialText ?? ""));
                break;
            case "groups": Run(ct => ManageGroupsAsync(true, ct)); break;
            case "new_rule": SetTab("rules"); Run(ct => EditRuleAsync(new NovelRule { Order = module.Library.Rules.Count }, ct)); break;
            case "new_clean_rule": SetTab("clean"); Run(ct => EditSearchRuleAsync(new NovelSearchCleanRule(Guid.NewGuid().ToString("N"), ""), ct)); break;
            default: throw DebugApiException.InvalidArgument("Unknown novel settings dialog.");
        }
        return new { opened = true, dialog };
    }
    internal object DebugScrollSourceEditor(double ratio)
    {
        var editor = (DesktopModalHost.Find(this)?.ActiveContent as NovelSourceEditorDialogView)?.Editor ?? activeSourceEditor;
        if (editor is null) throw DebugApiException.InvalidState("No novel source editor is open.");
        return new { scrolled = editor.ScrollFieldsToRatio(ratio), ratio };
    }
    internal object DebugCloseDialog()
    {
        var surface = DesktopModalHost.Find(this)?.ActiveContent ?? activeDialogSurface;
        if (surface is not null) DesktopModalHost.CloseFor(this, surface);
        activeDialogSurface = null; activeSourceEditor = null;
        return new { closed = surface is not null };
    }

    internal void PostNotice(string text) => NoticeOutlet.Post(this, text);

    private void Tab_Checked(object sender, RoutedEventArgs e)
    {
        if (switchingTab || sender is not RadioButton { Tag: string id } || tab == id) return;
        SetTab(id);
    }

    private void AutoSwitch_Click(object sender, RoutedEventArgs e) => Run(ct => module.Library.UpdateAppearanceAsync(current => current with { AutoSwitchSource = AutoSwitchCheck.IsChecked == true }, ct));
    private void SearchConcurrency_LostFocus(object sender, RoutedEventArgs e)
    {
        var current = module.Library.Appearance.SearchConcurrency;
        if (!int.TryParse(SearchConcurrencyInput.Text, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out int value) || value < 1)
        {
            SearchConcurrencyInput.Text = current.ToString(System.Globalization.CultureInfo.InvariantCulture);
            return;
        }
        if (value == current) return;
        Run(ct => module.Library.UpdateAppearanceAsync(appearance => appearance with { SearchConcurrency = value }, ct));
    }
    private void AutoSwitchConcurrency_LostFocus(object sender, RoutedEventArgs e)
    {
        var current = module.Library.Appearance.AutoSwitchConcurrency;
        if (!int.TryParse(AutoSwitchConcurrencyInput.Text, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out int value) || value < 1)
        {
            AutoSwitchConcurrencyInput.Text = current.ToString(System.Globalization.CultureInfo.InvariantCulture);
            return;
        }
        if (value != current) Run(ct => module.Library.UpdateAppearanceAsync(appearance => appearance with { AutoSwitchConcurrency = value }, ct));
    }
    private void AddSearchRule_Click(object sender, RoutedEventArgs e) => Run(ct => EditSearchRuleAsync(new NovelSearchCleanRule(Guid.NewGuid().ToString("N"), ""), ct));
    private void SetTab(string nextTab)
    {
        tab = nextTab;
        ApplyTabVisuals();
        RefreshActiveTab();
    }

    private void ApplyTabVisuals()
    {
        switchingTab = true;
        try
        {
            SourcesTab.IsChecked = tab == "sources";
            RulesTab.IsChecked = tab == "rules";
            SearchRulesTab.IsChecked = tab == "clean";
            SourceList.Visibility = tab == "sources" ? Visibility.Visible : Visibility.Collapsed;
            RuleList.Visibility = tab == "rules" ? Visibility.Visible : Visibility.Collapsed;
            SearchRulePanel.Visibility = tab == "clean" ? Visibility.Visible : Visibility.Collapsed;
        }
        finally { switchingTab = false; }
    }

    public void Refresh() { if (disposed) return; RefreshSources(); RefreshRules(); RefreshSearchRules(); }
    private void RefreshActiveTab() { if (disposed) return; if (tab == "sources") RefreshSources(); else if (tab == "rules") RefreshRules(); else RefreshSearchRules(); }
    internal void RefreshSourcesIfVisible() { if (!disposed && DesktopVisual.IsVisible(this) && tab == "sources") RefreshSources(); }
    internal void RefreshRulesIfVisible()
    {
        if (disposed || !DesktopVisual.IsVisible(this)) return;
        if (tab == "rules") RefreshRules();
        else if (tab == "clean") RefreshSearchRules();
    }

    private IReadOnlyList<NovelSource> VisibleSources()
    {
        string query = sourceQuery.Trim();
        var values = module.Sources.Sources.Where(s => (sourceProtocol is null || s.Protocol == sourceProtocol) &&
            (sourceGroup is null || NovelGroups.Split(s.Group).Contains(sourceGroup)) &&
            (sourceStatus == 0 || sourceStatus == 1 && s.Enabled || sourceStatus == 2 && !s.Enabled || sourceStatus == 3 && s.EnabledExplore || sourceStatus == 4 && !s.EnabledExplore ||
             sourceStatus == 5 && s.EnabledSearch || sourceStatus == 6 && !s.EnabledSearch) &&
            (query.Length == 0 || new[] { s.Name, s.SourceUrl, s.Group }.Any(value => value.Contains(query, StringComparison.CurrentCultureIgnoreCase))));
        IOrderedEnumerable<NovelSource> ordered = sort switch
        {
            1 => values.OrderByDescending(s => s.Weight).ThenBy(s => s.Name, StringComparer.CurrentCulture),
            2 => values.OrderBy(s => s.Name, StringComparer.CurrentCulture),
            3 => values.OrderBy(s => s.SourceUrl, StringComparer.CurrentCulture).ThenBy(s => s.Name, StringComparer.CurrentCulture),
            4 => values.OrderByDescending(s => s.LastUpdateTime).ThenBy(s => s.Name, StringComparer.CurrentCulture),
            5 => values.OrderBy(s => s.RespondTime).ThenBy(s => s.Name, StringComparer.CurrentCulture),
            6 => values.OrderByDescending(s => s.Enabled).ThenBy(s => s.Name, StringComparer.CurrentCulture),
            _ => values.OrderBy(s => s.Order).ThenBy(s => s.Name, StringComparer.CurrentCulture)
        };
        var result = ordered.ThenBy(s => s.InstallationId, StringComparer.Ordinal);
        return (reverse ? result.Reverse() : result).ToArray();
    }

    private void RefreshSources()
    {
        var allSources = module.Sources.Sources;
        var validIds = allSources.Select(s => s.InstallationId).ToHashSet(StringComparer.Ordinal);
        foreach (string stale in sourceRows.Keys.Where(id => !validIds.Contains(id)).ToArray()) sourceRows.Remove(stale);
        foreach (var source in allSources)
        {
            if (sourceRows.TryGetValue(source.InstallationId, out var row)) row.Update(source);
            else sourceRows.Add(source.InstallationId, new(source));
        }
        var rows = VisibleSources().Select(source => sourceRows.TryGetValue(source.InstallationId, out var row)
            ? new ManagementRow(source.InstallationId, source.Name, "", source.Enabled, Item: row) : null)
            .Where(row => row is not null).Cast<ManagementRow>().ToArray();
        SourceList.SetRows(rows, allSources.Count, validIds,
            allSources.Count == 0 ? "暂无书源" : "没有匹配的书源");
    }

    private void SourceList_SizeChanged(object sender, SizeChangedEventArgs e) => SyncSourceColumns(e.NewSize.Width);

    private void SyncSourceColumns(double width)
    {
        bool wide = width >= 720;
        if (wide == sourceWide) return;
        sourceWide = wide;
        SourceList.SetColumns(wide ? SourceColumns : SourceColumns);
        foreach (var grid in sourceRowGrids) SyncRow(grid, wide);
    }

    private static void SyncRow(Grid grid, bool wide)
    {
        for (int i = 0; i < SourceColumns.Length; i++)
        {
            grid.ColumnDefinitions[i].Width = SourceColumns[i].Width;
            grid.ColumnDefinitions[i].MinWidth = SourceColumns[i].MinWidth;
        }
    }

    private void SourceRow_Loaded(object sender, RoutedEventArgs e)
    {
        var grid = (Grid)sender;
        sourceRowGrids.Add(grid);
        SyncRow(grid, sourceWide == true);
    }

    private void SourceRow_Unloaded(object sender, RoutedEventArgs e) => sourceRowGrids.Remove((Grid)sender);

    private void SourceEdit_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: NovelSettingsSourceRow row }) Run(ct => EditSourceAsync(row.Source, row.Source.Protocol, ct));
    }

    private void SourceMore_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: NovelSettingsSourceRow row } button) GetSourceRowMenu(row.Source.InstallationId).ShowAt(button);
    }

    private void SourceSwitch_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not CheckBox { Tag: string key, DataContext: NovelSettingsSourceRow row } button) return;
        bool value = button.IsChecked == true;
        button.IsChecked = key switch { "enabled" => row.Enabled, "enabledExplore" => row.EnabledExplore, _ => row.EnabledSearch };
        Run(ct => module.Sources.UpdateAsync(row.Source, new Dictionary<string, bool> { [key] = value }, ct));
    }

    private void SourceStatus_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: NovelSettingsSourceRow row } || row.Source.Detection is not { } detection) return;
        Run(async ct =>
        {
            if (await NovelSourceEditorDialogView.ShowDetectionAsync(this, row.Source.Name, detection, ct) == DesktopDialogResult.Primary)
                await ProbeSourceAsync(row, ct);
        });
    }

    private void SourceDetect_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: NovelSettingsSourceRow row }) Run(ct => ProbeSourceAsync(row, ct));
    }

    private async Task ProbeSourceAsync(NovelSettingsSourceRow row, CancellationToken token)
    {
        row.SetDetecting(true);
        try { await module.Sources.ProbeAsync(row.Source, token); }
        finally { row.SetDetecting(false); }
    }

    private async Task DetectSelectedSourcesAsync(CancellationToken token)
    {
        using var batch = CancellationTokenSource.CreateLinkedTokenSource(token);
        batchDetection = batch;
        using var slots = new SemaphoreSlim(4);
        try
        {
            var rows = SourceList.Selected.Select(id => sourceRows.TryGetValue(id, out var row) ? row : null)
                .Where(row => row is { CanDetect: true }).Cast<NovelSettingsSourceRow>().ToArray();
            await Task.WhenAll(rows.Select(async row =>
            {
                await slots.WaitAsync(batch.Token);
                try
                {
                    if (!admitting || tab != "sources") return;
                    await ProbeSourceAsync(row, batch.Token);
                }
                catch (OperationCanceledException) { }
                catch (Exception error)
                {
                    DebugLog.Warn(DebugCategories.Novel, "settings", "source.probe_failed", error: error);
                    if (admitting && tab == "sources") module.Notify($"{row.Name}：检测失败");
                }
                finally { slots.Release(); }
            }));
        }
        finally { batchDetection = null; }
    }

    private void InitSourceMenus()
    {
        var sortMenu = Menu();
        sortMenu.Opening += (_, _) => PopulateSourceSortMenu(sortMenu);
        sourceSort.ContextFlyout = sortMenu;

        var groupMenu = Menu();
        groupMenu.Opening += (_, _) => PopulateSourceGroupsMenu(groupMenu);
        sourceGroups.ContextFlyout = groupMenu;

        sourceMore.ContextFlyout = Menu(
            Item("新建书源", () => Run(ct => EditSourceAsync(null, "legado", ct))),
            Item("本地导入", () => Run(ImportSourceFileAsync)),
            Item("网络导入", () => Run(ImportSourceUrlAsync)),
            Item("粘贴导入", () => Run(async ct => await PreviewSourcesAsync(this, await module.Sources.PreviewImportAsync(text: await NovelPresentation.ClipboardTextAsync(), token: ct), ct))),
            Item("导出书源", () => Run(ct => ExportSourcesAsync(module.Sources.Sources.Select(s => s.InstallationId).ToArray(), ct))));

        var detect = Item("检测所选", () => Run(DetectSelectedSourcesAsync));
        var cancel = Item("取消检测", () => batchDetection?.Cancel());
        var batchMenu = Menu(detect, cancel,
            Item("导出选中书源", () => Run(ct => ExportSourcesAsync(SourceList.Selected.ToArray(), ct))),
            Item("启用所选", () => Run(ct => BatchSourcesAsync(true, ct))),
            Item("禁用所选", () => Run(ct => BatchSourcesAsync(false, ct))));
        batchMenu.Opening += (_, _) => { detect.IsEnabled = batchDetection is null; cancel.IsEnabled = batchDetection is not null; };
        SourceList.More.ContextFlyout = batchMenu;
    }

    private void PopulateSourceSortMenu(MenuFlyout menu)
    {
        menu.Items.Clear();
        menu.Items.Add(Item("反序", () => { reverse = !reverse; RefreshSources(); }, reverse));
        string[] sorts = ["手动", "智能", "名称", "地址", "更新时间", "响应时间", "启用"];
        for (int index = 0; index < sorts.Length; index++)
        {
            int captured = index;
            menu.Items.Add(Item(sorts[index], () => { sort = captured; RefreshSources(); }, sort == captured));
        }
    }

    private void PopulateSourceGroupsMenu(MenuFlyout menu)
    {
        menu.Items.Clear();
        var protocols = new MenuFlyoutSubItem { Text = "书源协议" };
        protocols.Items.Add(Item("全部协议", () => { sourceProtocol = null; RefreshSources(); }, sourceProtocol is null));
        foreach (string protocol in NovelSourceEditor.Protocols)
            protocols.Items.Add(Item(NovelSourceDraft.Title(protocol), () => { sourceProtocol = protocol; RefreshSources(); }, sourceProtocol == protocol));
        menu.Items.Add(Item("分组管理", () => Run(ct => ManageGroupsAsync(true, ct))));
        menu.Items.Add(protocols);
        menu.Items.Add(Item("全部分组", () => { sourceGroup = null; sourceStatus = 0; RefreshSources(); }, sourceGroup is null && sourceStatus == 0));
        string[] statuses = ["已启用", "已禁用", "已启用发现", "已禁用发现", "已启用搜索", "已禁用搜索"];
        for (int index = 0; index < statuses.Length; index++)
        {
            int status = index + 1;
            menu.Items.Add(Item(statuses[index], () => { sourceGroup = null; sourceStatus = status; RefreshSources(); }, sourceStatus == status));
        }
        PopulateGroups(menu, module.Sources.Sources.Select(source => source.Group), sourceGroup, group =>
            { sourceGroup = group; sourceStatus = 0; RefreshSources(); });
    }

    private MenuFlyout GetSourceRowMenu(string installationId)
    {
        var menu = Menu();
        menu.Opening += (_, _) =>
        {
            menu.Items.Clear();
            var source = module.Sources.Sources.FirstOrDefault(s => s.InstallationId == installationId);
            if (source is null) return;
            menu.Items.Add(Item("置顶", () => Run(ct => MoveSourceAsync(source, true, ct))));
            menu.Items.Add(Item("置底", () => Run(ct => MoveSourceAsync(source, false, ct))));
            menu.Items.Add(Item("检测", () =>
            {
                if (sourceRows.TryGetValue(installationId, out var row)) Run(ct => ProbeSourceAsync(row, ct));
            }));
            if (source.Enabled && source.Actions.Contains("login")) menu.Items.Add(Item("登录", () => Run(async ct => { await module.Sources.InvokeAsync(source, "login", new { }, ct); module.Notify("书源登录已完成"); })));
            menu.Items.Add(Item("导出", () => Run(ct => ExportSourcesAsync([source.InstallationId], ct))));
            menu.Items.Add(Item("删除", () => Run(ct => RemoveSourcesAsync([source], ct))));
        };
        return menu;
    }

    private async Task MoveSourceAsync(NovelSource source, bool top, CancellationToken token)
    {
        double edge = top ? module.Sources.Sources.Min(s => s.Order) : module.Sources.Sources.Max(s => s.Order);
        if (double.IsFinite(edge + (top ? -1 : 1)) && edge + (top ? -1 : 1) != edge && edge + (top ? -1 : 1) is > -1e308 and < 1e308) { await module.Sources.UpdateAsync(source, new { order = edge + (top ? -1 : 1) }, token); return; }
        var others = module.Sources.Sources.Where(s => s.InstallationId != source.InstallationId).OrderBy(s => s.Order).ToList();
        if (top) others.Insert(0, source); else others.Add(source);
        await module.Sources.UpdateBatchAsync(others.Select((item, index) => (item, (object)new { order = index })).ToArray(), token);
    }

    private Task BatchSourcesAsync(bool enabled, CancellationToken token) =>
        module.Sources.UpdateBatchAsync(module.Sources.Sources.Where(source => SourceList.Selected.Contains(source.InstallationId))
            .Select(source => (source, (object)new { enabled })).ToArray(), token);

    private async Task RemoveSourcesAsync(NovelSource[] sources, CancellationToken token)
    {
        if (sources.Length > 0 && await ConfirmDeleteAsync("删除书源", $"删除所选 {sources.Length} 个书源及其私有数据？", token))
            await module.Sources.RemoveBatchAsync(sources, token);
    }

    private async Task EditSourceAsync(NovelSource? source, string protocol, CancellationToken token)
    {
        string? definition = null;
        if (source is not null)
        {
            var current = await module.Sources.GetAsync(source, token);
            source = NovelJson.Decode<NovelSource>(current.GetProperty("source"));
            definition = NovelJson.Text(current, "definition");
        }

        activeSourceEditor = null;
        activeDialogSurface = DesktopModalHost.Find(this)?.ActiveContent;
        try
        {
        var editorTask = NovelSourceEditorDialogView.ShowAsync(
            this,
            module,
            source,
            protocol,
            definition,
            ImportSourceFileAsync,
            ImportSourceUrlAsync,
            async ct => await PreviewSourcesAsync(this, await module.Sources.PreviewImportAsync(text: await NovelPresentation.ClipboardTextAsync(), token: ct), ct),
            token);
        if (DesktopModalHost.Find(this)?.ActiveContent is NovelSourceEditorDialogView dialog) { activeDialogSurface = dialog; activeSourceEditor = dialog.Editor; }
        var importAfterClose = await editorTask;
        if (importAfterClose is not null && !token.IsCancellationRequested)
            await importAfterClose(token);
        }
        finally { activeDialogSurface = null; activeSourceEditor = null; }
    }

    private Task ImportSourceFileAsync(CancellationToken token) => ImportFileAsync(async (path, text) =>
        await PreviewSourcesAsync(this, await module.Sources.PreviewImportAsync(text: text, fileName: Path.GetFileName(path), token: token), token), token, ".json", ".txt", ".html", "*");

    private Task ImportSourceUrlAsync(CancellationToken token) => ImportFromAsync(this, token);

    internal async Task ImportFromAsync(FrameworkElement owner, CancellationToken token, string initialValue = "")
    {
        var input = new NovelImportInputDialogView("书源地址或 JSON 内容", initialValue, rows: 4, automationId: "novel.source.import.text");
        JsonElement preview = default;
        if (await ShowActionDialogAsync(owner, "导入书源", input, input.ShowError, async () =>
        {
            string value = input.InputText.Trim();
            if (value.Length == 0) throw new InvalidDataException("请输入书源地址或 JSON 内容");
            var lines = value.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
            var urls = lines.Where(line => Uri.TryCreate(line, UriKind.Absolute, out var lineUri) && lineUri.Scheme is "http" or "https").ToArray();
            if (urls.Length <= 1)
                preview = urls.Length == 1
                    ? await module.Sources.PreviewImportAsync(url: urls[0], token: token)
                    : await module.Sources.PreviewImportAsync(text: value, token: token);
            else
            {
                var results = await Task.WhenAll(urls.Select(url => module.Sources.PreviewImportAsync(url: url, token: token)));
                var items = new JsonArray(); var failures = new JsonArray(); int offset = 0;
                foreach (var result in results)
                {
                    int baseOffset = offset;
                    foreach (var item in result.GetProperty("items").EnumerateArray()) { items.Add(JsonNode.Parse(item.GetRawText())); offset++; }
                    foreach (var failure in result.GetProperty("failures").EnumerateArray())
                    {
                        var copy = JsonNode.Parse(failure.GetRawText())!.AsObject(); copy["index"] = copy["index"]!.GetValue<int>() + baseOffset; failures.Add(copy);
                    }
                }
                preview = JsonSerializer.Deserialize<JsonElement>(new JsonObject { ["items"] = items, ["failures"] = failures }.ToJsonString());
            }
        }, "解析失败，请检查输入或重试", token, "解析", onOpened: input.FocusInput))
            await PreviewSourcesAsync(owner, preview, token);
    }

    private async Task PreviewSourcesAsync(FrameworkElement owner, JsonElement preview, CancellationToken token)
    {
        var items = preview.GetProperty("items").EnumerateArray().Select(item => item.Clone()).ToArray();
        var entries = items.Select(item => (
            Title: NovelJson.Text(item, "name"),
            Detail: NovelSourceDraft.Title(NovelJson.Text(item, "protocol")) + " · " + NovelJson.Text(item, "group"),
            Status: item.GetProperty("exists").GetBoolean() ? "已存在" : "新增")).ToArray();
        await PreviewImportAsync(owner, "导入书源", entries, ImportErrors(preview).ToArray(), null, async selected =>
        {
            string text = "[" + string.Join(',', items.Where((_, index) => selected.Contains(index)).Select(item => NovelJson.Text(item, "definition"))) + "]";
            var result = await module.Sources.ImportAsync(text: text, token: token);
            var failures = ImportErrors(result).ToArray();
            module.Notify($"已导入 {result.GetProperty("sources").GetArrayLength()} 个书源" + (failures.Length == 0 ? "" : "\n" + string.Join("\n", failures)));
        }, "请选择要导入的书源", "导入书源失败，请重试", token);
    }

    private static IEnumerable<string> ImportErrors(JsonElement value) =>
        value.GetProperty("failures").EnumerateArray().Select(item => $"条目 {item.GetProperty("index").GetInt32() + 1} · {NovelJson.Text(item, "name")} · {NovelJson.Text(item, "code")}");

    private Task ExportSourcesAsync(string[] ids, CancellationToken token) => ExportJsonAsync("book-sources.json",
        async () => NovelJson.Text(await module.Sources.ExportAsync(ids, token), "text"), "书源已导出", token);

    private static Button MenuButton(string title, string name)
    {
        Button? button = null;
        button = ManagementList.Button(title, () =>
            (button!.ContextFlyout as MenuFlyout)?.ShowAt(button, new FlyoutShowOptions { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft }),
            "MeowFilm.IconButton");
        button.Padding = new(0);
        button.Width = button.Height = 40;
        AutomationProperties.SetName(button, name);
        return button;
    }

    private static MenuFlyout Menu(params MenuFlyoutItemBase[] items)
    {
        var menu = new MenuFlyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
        foreach (var item in items) menu.Items.Add(item);
        return menu;
    }

    private static MenuFlyoutItemBase Item(string title, Action action, bool? selected = null)
    {
        if (selected is { } check)
        {
            var toggle = new ToggleMenuFlyoutItem { Text = title, IsChecked = check };
            toggle.Click += (_, _) => action();
            return toggle;
        }
        var item = new MenuFlyoutItem { Text = title };
        item.Click += (_, _) => action();
        return item;
    }

    private void Run(Func<CancellationToken, Task> action, bool waitPrevious = false)
    {
        if (disposed || shuttingDown || !admitting) return;
        if (!waitPrevious && activeRun is { IsCompleted: false }) return;
        if (pending.IsCancellationRequested) Resume();
        var previous = waitPrevious ? activeRun : null;
        var token = pending.Token;
        activeRun = Execute();
        async Task Execute()
        {
            if (previous is not null) await previous;
            if (disposed || shuttingDown || token.IsCancellationRequested) return;
            try { await action(token); }
            catch (OperationCanceledException) { }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.Novel, "settings", "run.error", error: error);
                if (!disposed && !shuttingDown) module.Notify("小说设置操作失败，请重试");
            }
        }
    }

    public void Cancel()
    {
        if (disposed) return;
        if (!pending.IsCancellationRequested) pending.Cancel();
    }
    public Task DrainAsync()
    {
        shuttingDown = true;
        Cancel();
        return activeRun ?? Task.CompletedTask;
    }
    public void Resume()
    {
        if (disposed || shuttingDown) return;
        if (pending.IsCancellationRequested) { pending.Dispose(); pending = new(); }
    }
    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        visibility.Dispose();
        shuttingDown = true;
        if (!pending.IsCancellationRequested) pending.Cancel();
        pending.Dispose();
    }

    private Task ManageGroupsAsync(bool sources, CancellationToken token)
    {
        string[] ids = (sources ? SourceList.Selected : RuleList.Selected).ToArray();
        string[] ReadGroups() => (sources ? module.Sources.Sources.Select(s => s.Group) : module.Library.Rules.Select(r => r.Group))
            .SelectMany(NovelGroups.Split)
            .Distinct()
            .Order(StringComparer.CurrentCulture)
            .ToArray();

        async Task ChangeAsync(string? old, string? next, CancellationToken ct)
        {
            if (sources)
            {
                await module.Sources.UpdateBatchAsync(module.Sources.Sources.Where(source => old is null ? ids.Contains(source.InstallationId) : NovelGroups.Split(source.Group).Contains(old))
                    .Select(source => (source, (object)new { group = NovelGroups.Replacing(source.Group, old ?? "", next) })).ToArray(), ct);
            }
            else
            {
                await SaveRulesAsync(module.Library.Rules.Select(rule => (old is null ? ids.Contains(rule.Id) : NovelGroups.Split(rule.Group).Contains(old))
                    ? rule with { Group = NovelGroups.Replacing(rule.Group, old ?? "", next) }
                    : rule).ToArray(), ct);
            }
        }

        return NovelGroupManagerDialogView.ShowAsync(this, ids.Length > 0, ReadGroups, ChangeAsync, token);
    }
    private async Task ImportFileAsync(Func<string, string, Task> import, CancellationToken token, params string[] extensions)
    {
        string? path = await NovelPresentation.OpenFileAsync(this, extensions);
        token.ThrowIfCancellationRequested();
        if (path is not null) await import(path, await File.ReadAllTextAsync(path, token));
    }

    private async Task ExportJsonAsync(string name, Func<Task<string>> read, string notice, CancellationToken token)
    {
        string? path = await NovelPresentation.SaveJsonAsync(this, name);
        token.ThrowIfCancellationRequested();
        if (path is null) return;
        await File.WriteAllTextAsync(path, await read(), token);
        module.Notify(notice);
    }

    private async Task<bool> ConfirmDeleteAsync(string title, string message, CancellationToken token) =>
        await DesktopModalHost.ShowDialogAsync(this, new DesktopDialogRequest
        {
            Title = title, Message = message, PrimaryButtonText = "删除", CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Close
        }, token) == DesktopDialogResult.Primary;

    private Task PreviewImportAsync(FrameworkElement owner, string title,
        (string Title, string Detail, string Status)[] entries, IReadOnlyList<string> errors, IEnumerable<int>? initial,
        Func<IReadOnlySet<int>, Task> import, string emptyError, string errorText, CancellationToken token)
    {
        var preview = new NovelImportPreviewDialogView(entries, initial, errors);
        return ShowActionDialogAsync(owner, title, preview, preview.ShowError, async () =>
        {
            var selected = preview.SelectedIndices;
            if (selected.Count == 0) throw new InvalidDataException(emptyError);
            await import(selected);
        }, errorText, token, "确定导入", 560);
    }

    private static async Task<bool> ShowActionDialogAsync(FrameworkElement owner, string title, FrameworkElement content,
        Action<string> showError, Func<Task> save, string errorText, CancellationToken token,
        string primary = "保存", double width = 520, Action? onOpened = null) =>
        await DesktopModalHost.ShowDialogAsync(owner, new DesktopDialogRequest
        {
            Title = title, Content = content, PrimaryButtonText = primary, CloseButtonText = "取消", MaxWidth = width,
            DefaultButton = DesktopDialogDefaultButton.Primary, OnOpened = onOpened,
            OnPrimaryAsync = async () =>
            {
                try { await save(); return true; }
                catch (OperationCanceledException) { return false; }
                catch (Exception error) { showError(error is InvalidDataException ? error.Message : errorText); return false; }
            }
        }, token) == DesktopDialogResult.Primary;

}

public sealed class NovelSettingsSourceRow(NovelSource source) : INotifyPropertyChanged
{
    public NovelSource Source { get; private set; } = source;
    public string Name => Source.Name;
    public string Detail => Source.Group.Length == 0 ? NovelSourceDraft.Title(Source.Protocol) : $"{NovelSourceDraft.Title(Source.Protocol)} · {Source.Group}";
    public bool Enabled => Source.Enabled;
    public bool EnabledExplore => Source.EnabledExplore;
    public bool EnabledSearch => Source.EnabledSearch;
    public bool CanToggleExplore => Enabled && Source.HasExplore;
    public bool CanToggleSearch => Enabled && Source.HasSearch;
    public bool Detecting { get; private set; }
    public bool CanDetect => !Detecting && Source.ErrorCode is null;
    public bool HasDetection => !Detecting && Source.Detection is not null;
    public string StateText => Detecting ? "检测中" : Source.ErrorCode is not null ? "损坏" :
        NovelSourceEditorDialogView.DetectionLabel(Source.Detection?.Result);
    public ManagementStatusTone StateTone => Detecting ? ManagementStatusTone.Info :
        Source.ErrorCode is not null ? ManagementStatusTone.Failure : Source.Detection?.Result switch
        {
            "valid" => ManagementStatusTone.Success,
            "explore_error" or "search_error" => ManagementStatusTone.Warning,
            "invalid" => ManagementStatusTone.Failure,
            _ => ManagementStatusTone.Neutral
        };
    public event PropertyChangedEventHandler? PropertyChanged;

    internal void Update(NovelSource source)
    {
        if (ReferenceEquals(Source, source)) return;
        Source = source;
        Notify(nameof(Name), nameof(Detail), nameof(CanDetect), nameof(Enabled), nameof(EnabledExplore), nameof(EnabledSearch), nameof(CanToggleExplore),
            nameof(CanToggleSearch), nameof(HasDetection), nameof(StateText), nameof(StateTone));
    }

    internal void SetDetecting(bool value)
    {
        Detecting = value;
        Notify(nameof(Detecting), nameof(CanDetect), nameof(HasDetection), nameof(StateText), nameof(StateTone));
    }

    private void Notify(params string[] properties)
    {
        foreach (var name in properties) PropertyChanged?.Invoke(this, new(name));
    }
}
