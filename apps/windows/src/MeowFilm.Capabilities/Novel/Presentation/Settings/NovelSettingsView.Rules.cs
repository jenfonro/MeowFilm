using System.IO;
using System.Text.Json;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class NovelSettingsView
{
    private void RefreshSearchRules()
    {
        AutoSwitchCheck.IsChecked = module.Library.Appearance.AutoSwitchSource;
        string concurrency = module.Library.Appearance.SearchConcurrency.ToString(System.Globalization.CultureInfo.InvariantCulture);
        if (SearchConcurrencyInput.Text != concurrency) SearchConcurrencyInput.Text = concurrency;
        string autoConcurrency = module.Library.Appearance.AutoSwitchConcurrency.ToString(System.Globalization.CultureInfo.InvariantCulture);
        if (AutoSwitchConcurrencyInput.Text != autoConcurrency) AutoSwitchConcurrencyInput.Text = autoConcurrency;
        AutoSwitchConcurrencyInput.IsEnabled = module.Library.Appearance.AutoSwitchSource;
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
        var pattern = new TextBox { Text = rule.Pattern, Height = 34, FontWeight = Microsoft.UI.Text.FontWeights.Normal, Style = (Style)Application.Current.Resources["Settings.TextBox"] };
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

}
