using System.IO;
using System.Text.Json;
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
    private readonly Dictionary<string, MenuFlyout> sourceRowMenus = new(StringComparer.Ordinal);
    private readonly Dictionary<string, MenuFlyout> ruleRowMenus = new(StringComparer.Ordinal);
    private string tab = "sources", sourceQuery = "", ruleQuery = "";
    private string? sourceGroup, sourceProtocol, ruleGroup;
    private int sourceStatus, sort;
    private bool reverse, ungroupedRules, disposed, shuttingDown, switchingTab;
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
        InitSourceMenus();
        InitRuleMenus();
        ApplyTabVisuals();
        visibility = DesktopVisual.ObserveVisibility(this, visible =>
        {
            if (disposed || shuttingDown) return;
            if (!visible) { Cancel(); return; }
            Resume();
            RefreshActiveTab();
            Run(async ct => { await module.Library.InitializeAsync(ct); await module.Sources.EnsureReadyAsync(ct); RefreshActiveTab(); }, waitPrevious: true);
        });
    }

    internal object DebugOpenDialog(string dialog, string? sourceId = null)
    {
        switch (dialog)
        {
            case "new_source": Run(ct => EditSourceAsync(null, "legado", ct)); break;
            case "edit_source":
                var source = sourceId is null ? module.Sources.Sources.FirstOrDefault() : module.Sources.Sources.FirstOrDefault(x => x.InstallationId == sourceId);
                if (source is null) throw DebugApiException.NotFound("Novel source not found.");
                Run(ct => EditSourceAsync(source, source.Protocol, ct)); break;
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

    private void AutoSwitch_Click(object sender, RoutedEventArgs e) => Run(ct => module.Library.SaveAppearanceAsync(module.Library.Appearance with { AutoSwitchSource = AutoSwitchCheck.IsChecked == true }, ct));
    private void AddSearchRule_Click(object sender, RoutedEventArgs e) => Run(ct => EditSearchRuleAsync(new NovelSearchCleanRule(Guid.NewGuid().ToString("N"), ""), ct));
    private void RefreshSearchRules()
    {
        AutoSwitchCheck.IsChecked = module.Library.Appearance.AutoSwitchSource;
        string query = ruleQuery.Trim();
        SearchRuleList.SetRows(module.Library.SearchCleanRules.Select(r => new ManagementRow(r.Id, r.Pattern, r.Replacement, r.Enabled,
            () => Run(ct => EditSearchRuleAsync(r, ct)), enabled => Run(ct => SaveSearchRuleAsync(r with { Enabled = enabled }, ct)),
            Menu(Item("删除", () => Run(ct => RemoveSearchRuleAsync(r, ct)))))).Where(r => query.Length == 0 || r.Title.Contains(query, StringComparison.CurrentCultureIgnoreCase) || r.Detail.Contains(query, StringComparison.CurrentCultureIgnoreCase)).ToArray(), module.Library.SearchCleanRules.Count,
            module.Library.SearchCleanRules.Select(r => r.Id).ToHashSet(StringComparer.Ordinal), "暂无搜索净化规则");
    }
    private Task RemoveSearchRulesAsync(NovelSearchCleanRule[] rules, CancellationToken token) => module.Library.SaveSearchCleanRulesAsync(module.Library.SearchCleanRules.Where(r => !rules.Any(x => x.Id == r.Id)).ToArray(), token);
    private Task SaveSearchRuleAsync(NovelSearchCleanRule rule, CancellationToken token)
    {
        var rules = module.Library.SearchCleanRules.ToList(); int index = rules.FindIndex(r => r.Id == rule.Id);
        if (index < 0) rules.Add(rule); else rules[index] = rule;
        return module.Library.SaveSearchCleanRulesAsync(rules, token);
    }
    private Task RemoveSearchRuleAsync(NovelSearchCleanRule rule, CancellationToken token) => module.Library.SaveSearchCleanRulesAsync(module.Library.SearchCleanRules.Where(r => r.Id != rule.Id).ToArray(), token);
    private Task EditSearchRuleAsync(NovelSearchCleanRule rule, CancellationToken token)
    {
        var pattern = new TextBox { Text = rule.Pattern, Height = 34, FontWeight = Microsoft.UI.Text.FontWeights.Normal, Style = (Style)Application.Current.Resources["MeowFilm.ManagementInput"] };
        var replacement = new TextBox { Text = rule.Replacement, Height = 34, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
        var regex = new CheckBox { Content = "正则表达式", IsChecked = rule.IsRegex, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
        var enabled = new CheckBox { Content = "启用", IsChecked = rule.Enabled, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
        var panel = new StackPanel { Spacing = 8 }; panel.Children.Add(pattern); panel.Children.Add(replacement); panel.Children.Add(regex); panel.Children.Add(enabled);
        var required = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        required.Children.Add(new TextBlock { Text = "匹配规则", FontWeight = Microsoft.UI.Text.FontWeights.Normal });
        required.Children.Add(new TextBlock { Text = "*", Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["MeowFilm.Brush.Error"], FontWeight = Microsoft.UI.Text.FontWeights.Normal });
        panel.Children.Insert(0, required);
        panel.Children.Insert(2, new TextBlock { Text = "替换为", FontWeight = Microsoft.UI.Text.FontWeights.Normal });
        return ShowActionDialogAsync(this, "搜索净化规则", panel, message => NoticeOutlet.Post(this, message),
            () => string.IsNullOrWhiteSpace(pattern.Text) ? throw new InvalidDataException("匹配规则不能为空") : SaveSearchRuleAsync(rule with { Pattern = pattern.Text, Replacement = replacement.Text, IsRegex = regex.IsChecked == true, Enabled = enabled.IsChecked == true }, token), "操作失败，请检查输入或重试", token);
    }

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
            (sourceStatus == 0 || sourceStatus == 1 && s.Enabled || sourceStatus == 2 && !s.Enabled || sourceStatus == 3 && s.EnabledExplore || sourceStatus == 4 && !s.EnabledExplore) &&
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
        foreach (string stale in sourceRowMenus.Keys.Where(id => !validIds.Contains(id)).ToArray())
            sourceRowMenus.Remove(stale);
        SourceList.SetRows(VisibleSources().Select(source => new ManagementRow(source.InstallationId, source.Name,
            string.Join(" · ", new[] { NovelSourceDraft.Title(source.Protocol), source.Group, source.ErrorCode }.Where(value => !string.IsNullOrEmpty(value))), source.Enabled,
            () => Run(ct => EditSourceAsync(source, source.Protocol, ct)), enabled => Run(ct => module.Sources.UpdateAsync(source, new { enabled }, ct)), GetSourceRowMenu(source.InstallationId), source.ErrorCode is not null)).ToArray(),
            allSources.Count, validIds, allSources.Count == 0 ? "暂无书源，请先导入" : "没有匹配的书源");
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

        SourceList.More.ContextFlyout = Menu(
            Item("导出选中书源", () => Run(ct => ExportSourcesAsync(SourceList.Selected.ToArray(), ct))),
            Item("启用所选", () => Run(ct => BatchSourcesAsync(true, ct))),
            Item("禁用所选", () => Run(ct => BatchSourcesAsync(false, ct))));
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
        string[] statuses = ["已启用", "已禁用", "已启用发现", "已禁用发现"];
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
        if (sourceRowMenus.TryGetValue(installationId, out var cached)) return cached;
        var menu = Menu();
        menu.Opening += (_, _) =>
        {
            menu.Items.Clear();
            var source = module.Sources.Sources.FirstOrDefault(s => s.InstallationId == installationId);
            if (source is null) return;
            menu.Items.Add(Item("置顶", () => Run(ct => MoveSourceAsync(source, true, ct))));
            menu.Items.Add(Item("置底", () => Run(ct => MoveSourceAsync(source, false, ct))));
            if (source.HasExplore) menu.Items.Add(Item(source.EnabledExplore ? "禁用发现" : "启用发现", () => Run(ct => module.Sources.UpdateAsync(source, new { enabledExplore = !source.EnabledExplore }, ct))));
            if (source.Enabled && source.Actions.Contains("login")) menu.Items.Add(Item("登录", () => Run(async ct => { await module.Sources.InvokeAsync(source, "login", new { }, ct); module.Notify("书源登录已完成"); })));
            menu.Items.Add(Item("导出", () => Run(ct => ExportSourcesAsync([source.InstallationId], ct))));
            menu.Items.Add(Item("删除", () => Run(ct => RemoveSourcesAsync([source], ct))));
        };
        sourceRowMenus[installationId] = menu;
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

    internal async Task ImportFromAsync(FrameworkElement owner, CancellationToken token)
    {
        var input = new NovelImportInputDialogView("书源地址或 JSON 内容", "", rows: 4, automationId: "novel.source.import.text");
        JsonElement preview = default;
        if (await ShowActionDialogAsync(owner, "导入书源", input, input.ShowError, async () =>
        {
            string value = input.InputText.Trim();
            if (value.Length == 0) throw new InvalidDataException("请输入书源地址或 JSON 内容");
            preview = Uri.TryCreate(value, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https"
                ? await module.Sources.PreviewImportAsync(url: value, token: token)
                : await module.Sources.PreviewImportAsync(text: value, token: token);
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
        if (disposed || shuttingDown) return;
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

    private IReadOnlyList<NovelRule> VisibleRules() => module.Library.Rules.OrderBy(r => r.Order).ThenBy(r => r.Name, StringComparer.CurrentCulture).Where(rule =>
        (!ungroupedRules || rule.Group.Length == 0) && (ruleGroup is null || NovelGroups.Split(rule.Group).Contains(ruleGroup)) &&
        (ruleQuery.Trim().Length == 0 || new[] { rule.Name, rule.Group, rule.Pattern, rule.Replacement, rule.Scope }.Any(value => value.Contains(ruleQuery.Trim(), StringComparison.CurrentCultureIgnoreCase)))).ToArray();

    private void RefreshRules()
    {
        var allRules = module.Library.Rules;
        var validIds = allRules.Select(r => r.Id).ToHashSet(StringComparer.Ordinal);
        foreach (string stale in ruleRowMenus.Keys.Where(id => !validIds.Contains(id)).ToArray())
            ruleRowMenus.Remove(stale);
        RuleList.SetRows(VisibleRules().Select(rule => new ManagementRow(rule.Id, rule.Name.Length == 0 ? rule.Pattern : rule.Name, rule.Group, rule.Enabled,
            () => Run(ct => EditRuleAsync(rule, ct)), enabled => Run(ct => SaveRuleAsync(rule with { Enabled = enabled }, ct)),
            GetRuleRowMenu(rule.Id))).ToArray(),
            allRules.Count, validIds, allRules.Count == 0 ? "暂无替换规则，请先新建" : "没有匹配的替换规则");
    }

    private void InitRuleMenus()
    {
        var groupMenu = Menu();
        groupMenu.Opening += (_, _) => PopulateRuleGroupsMenu(groupMenu);
        ruleGroups.ContextFlyout = groupMenu;

        ruleMore.ContextFlyout = Menu(
            Item("新建替换", () => Run(ct => EditRuleAsync(new NovelRule { Order = module.Library.Rules.Count }, ct))),
            Item("本地导入", () => Run(ImportRuleFileAsync)),
            Item("网络导入", () => Run(ImportRuleUrlAsync)),
            Item("二维码导入", () => Run(ImportRuleQrAsync)),
            Item("导出替换规则", () => Run(ct => ExportRulesAsync(module.Library.Rules, ct))));

        RuleList.More.ContextFlyout = Menu(
            Item("导出选中规则", () => Run(ct => ExportRulesAsync(module.Library.Rules.Where(r => RuleList.Selected.Contains(r.Id)).ToArray(), ct))));
    }

    private void PopulateRuleGroupsMenu(MenuFlyout menu)
    {
        menu.Items.Clear();
        menu.Items.Add(Item("分组管理", () => Run(ct => ManageGroupsAsync(false, ct))));
        menu.Items.Add(Item("全部分组", () => { ruleGroup = null; ungroupedRules = false; RefreshRules(); }, ruleGroup is null && !ungroupedRules));
        menu.Items.Add(Item("无分组", () => { ruleGroup = null; ungroupedRules = true; RefreshRules(); }, ungroupedRules));
        PopulateGroups(menu, module.Library.Rules.Select(rule => rule.Group), ruleGroup, group =>
            { ruleGroup = group; ungroupedRules = false; RefreshRules(); });
    }

    private static void PopulateGroups(MenuFlyout menu, IEnumerable<string> values, string? selected, Action<string> select)
    {
        foreach (string group in values.SelectMany(NovelGroups.Split).Distinct().Order(StringComparer.CurrentCulture))
            menu.Items.Add(Item(group, () => select(group), selected == group));
    }

    private MenuFlyout GetRuleRowMenu(string ruleId)
    {
        if (ruleRowMenus.TryGetValue(ruleId, out var cached)) return cached;
        var menu = Menu();
        menu.Opening += (_, _) =>
        {
            menu.Items.Clear();
            var rule = module.Library.Rules.FirstOrDefault(r => r.Id == ruleId);
            if (rule is null) return;
            menu.Items.Add(Item("置顶", () => Run(ct => MoveRuleAsync(rule, true, ct))));
            menu.Items.Add(Item("置底", () => Run(ct => MoveRuleAsync(rule, false, ct))));
            menu.Items.Add(Item("删除", () => Run(ct => RemoveRulesAsync([rule], ct))));
        };
        ruleRowMenus[ruleId] = menu;
        return menu;
    }

    private Task EditRuleAsync(NovelRule rule, CancellationToken token)
    {
        var editor = new NovelRuleEditor(rule, module.Notify);
        return ShowActionDialogAsync(this, "替换规则编辑", editor, editor.ShowError,
            () => SaveRuleAsync(editor.Read(), token), "操作失败，请检查输入或重试", token, width: 560);
    }

    private async Task SaveRuleAsync(NovelRule rule, CancellationToken token)
    {
        if (string.IsNullOrWhiteSpace(rule.Name)) throw new InvalidDataException("规则名称不能为空");
        if (string.IsNullOrWhiteSpace(rule.Pattern)) throw new InvalidDataException("匹配规则不能为空");
        NovelRuleImport.Validate(rule);
        var next = module.Library.Rules.ToList();
        int at = next.FindIndex(r => r.Id == rule.Id);
        if (at < 0) next.Add(rule); else next[at] = rule;
        await SaveRulesAsync(next, token);
    }

    private Task SaveRulesAsync(IReadOnlyList<NovelRule> rules, CancellationToken token) =>
        module.Library.SaveRulesAsync(rules, token);

    private Task MoveRuleAsync(NovelRule rule, bool top, CancellationToken token)
    {
        var next = module.Library.Rules.OrderBy(r => r.Order).Where(r => r.Id != rule.Id).ToList();
        if (top) next.Insert(0, rule); else next.Add(rule);
        return SaveRulesAsync(next.Select((r, i) => r with { Order = i }).ToArray(), token);
    }

    private async Task RemoveRulesAsync(NovelRule[] rules, CancellationToken token)
    {
        if (rules.Length == 0 || !await ConfirmDeleteAsync("删除替换规则", $"删除所选 {rules.Length} 条规则？", token)) return;
        var ids = rules.Select(rule => rule.Id).ToHashSet();
        await SaveRulesAsync(module.Library.Rules.Where(rule => !ids.Contains(rule.Id)).ToArray(), token);
    }

    private Task ImportRuleFileAsync(CancellationToken token) =>
        ImportFileAsync((_, text) => PreviewRulesAsync(text, token), token, ".json", ".txt", "*");

    private async Task ImportRuleQrAsync(CancellationToken token)
    {
        string? path = await NovelPresentation.OpenFileAsync(this, ".png", ".jpg", ".jpeg", ".bmp", "*");
        token.ThrowIfCancellationRequested();
        if (path is null) return;
        string text = await ReadRuleQrAsync(path, token);
        await PreviewRulesAsync(text, token);
    }

    private static Task<string> ReadRuleQrAsync(string path, CancellationToken token) => Task.Run(() =>
    {
        token.ThrowIfCancellationRequested();
        var image = ReaderImagePixels.Decode(File.ReadAllBytes(path), 0);
        token.ThrowIfCancellationRequested();
        var reader = new ZXing.BarcodeReaderGeneric { Options = new ZXing.Common.DecodingOptions { PossibleFormats = [ZXing.BarcodeFormat.QR_CODE], TryHarder = true } };
        return reader.Decode(image.Pixels, image.PixelWidth, image.PixelHeight, ZXing.RGBLuminanceSource.BitmapFormat.BGRA32)?.Text
            ?? throw new InvalidDataException("未识别到二维码内容");
    }, token);

    private async Task ImportRuleUrlAsync(CancellationToken token)
    {
        var input = new NovelImportInputDialogView("替换规则地址", "", rows: 1, automationId: "management.import.url", placeholder: "请输入网络替换规则地址");
        string text = "";
        if (await ShowActionDialogAsync(this, "网络导入", input, input.ShowError,
            async () => { text = await NovelRuleImport.FetchUrlAsync(input.InputText.Trim(), token); },
            "网络导入失败，请重试", token, "确定", onOpened: input.FocusInput))
            await PreviewRulesAsync(text, token);
    }

    private Task PreviewRulesAsync(string text, CancellationToken token)
    {
        var (rules, failures) = NovelRuleImport.ParseBatch(text, token);
        var current = module.Library.Rules.ToDictionary(rule => rule.Id);
        var entries = rules.Select(rule => (
            Title: rule.Name.Length == 0 ? rule.Pattern : rule.Name,
            Detail: rule.Group, Status: NovelRuleImport.Status(rule, current.GetValueOrDefault(rule.Id)))).ToArray();
        return PreviewImportAsync(this, "导入替换规则", entries, failures,
            Enumerable.Range(0, rules.Length).Where(index => entries[index].Status != "已有"),
            selected => MergeRulesAsync(rules.Where((_, index) => selected.Contains(index)).ToArray(), token),
            "请选择要导入的替换规则", "导入替换规则失败，请重试", token);
    }

    private Task MergeRulesAsync(IReadOnlyList<NovelRule> rules, CancellationToken token)
    {
        var next = module.Library.Rules.ToList();
        foreach (var rule in rules)
        {
            int at = next.FindIndex(r => r.Id == rule.Id);
            if (at < 0) next.Add(rule); else next[at] = rule;
        }
        return SaveRulesAsync(next, token);
    }

    private Task ExportRulesAsync(IReadOnlyList<NovelRule> rules, CancellationToken token) => ExportJsonAsync("replace-rules.json",
        () => Task.FromResult(JsonSerializer.Serialize(rules, NovelJson.Options)), "净化规则已导出", token);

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
