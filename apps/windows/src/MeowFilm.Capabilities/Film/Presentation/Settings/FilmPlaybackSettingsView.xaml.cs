using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Desktop;
using MeowFilm.Core.Debug;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

public partial class FilmPlaybackSettingsView : UserControl, INotifyPropertyChanged
{
    private readonly FilmPlaybackSettings service;
    private readonly Func<string?> targetId;
    private FilmPreferences? preferences;
    private Task? reading;
    private Task<bool>? mutation;
    private CancellationTokenSource? editorLifetime;
    private CancellationTokenSource? confirmLifetime;
    private string section = "preferences";
    private readonly OwnerDispatcher dispatcher;
    private bool active;
    private bool readBusy, libraryBusy, libraryLoaded, mutating, stopping;
    private readonly ObservableCollection<FilmOrderOption> ruleItems = [], panItems = [];
    private IReadOnlyList<FilmSettingRow> rows = [];
    private FilmLibraryMetadata metadata = new(new Dictionary<string, string>(), [], new Dictionary<string, FilmTargetMeta>());
    private readonly ObservableCollection<FilmSettingGroup> filteredManualGroups = [], filteredBlockGroups = [];

    internal FilmPlaybackSettingsView(FilmPlaybackSettings service, Func<string?> targetId, OwnerDispatcher dispatcher, string section = "preferences")
    {
        this.dispatcher = dispatcher;
        this.service = service; this.targetId = targetId; this.section = section;
        InitializeComponent();
        DefaultRateHost.Content = new FilmPlayerPreferencesView(service.Player, rateOnly: true);
        RuleOrder.ItemsSource = ruleItems; PanOrder.ItemsSource = panItems;
        PresentSection();
        if (section == "preferences") service.LibraryChanged += Service_LibraryChanged;
    }
    public bool Idle => !stopping && !readBusy && !mutating;
    public bool ReadFailed { get; private set; }
    public bool LibraryFailed { get; private set; }
    public bool CanRetryRead => Idle && !libraryBusy;
    public bool HasReadFailure => ReadFailed || LibraryFailed;
    public bool CanEditLibrary => Idle && !libraryBusy && !LibraryFailed;
    public IReadOnlyList<FilmSettingRow> Rows => rows;
    public IReadOnlyList<FilmSettingGroup> ManualGroups { get; private set; } = [];
    public IReadOnlyList<FilmSettingGroup> BlockGroups { get; private set; } = [];
    public ObservableCollection<FilmSettingGroup> FilteredManualGroups => filteredManualGroups;
    public ObservableCollection<FilmSettingGroup> FilteredBlockGroups => filteredBlockGroups;
    public IReadOnlyList<FilmSettingRow> SelectedManualRows => (ManualTargets.SelectedItem as FilmSettingGroup)?.Rows ?? [];
    public IReadOnlyList<FilmSettingRow> SelectedBlockRows => (BlockTargets.SelectedItem as FilmSettingGroup)?.Rows ?? [];
    public string CurrentManualTargetId => (ManualTargets.SelectedItem as FilmSettingGroup)?.Id ?? "";
    public string CurrentBlockTargetId => (BlockTargets.SelectedItem as FilmSettingGroup)?.Id ?? "";
    public string CurrentManualTitle => (ManualTargets.SelectedItem as FilmSettingGroup)?.Title ?? "";
    public string CurrentBlockTitle => (BlockTargets.SelectedItem as FilmSettingGroup)?.Title ?? "";
    public bool CanRemoveManualTarget => CanEditLibrary && !string.IsNullOrWhiteSpace(CurrentManualTargetId);
    public bool CanRemoveBlockTarget => CanEditLibrary && !string.IsNullOrWhiteSpace(CurrentBlockTargetId);
    public bool HasNoManualRows => SelectedManualRows.Count == 0;
    public bool HasNoBlockRows => SelectedBlockRows.Count == 0;
    public event PropertyChangedEventHandler? PropertyChanged;
    internal object BuildDebugSnapshot() => new
    {
        manualGroups = ManualGroups.Select(group => new { targetId = group.Id, title = group.Title, poster = group.Poster, count = group.Rows.Count,
            items = group.Rows.Select(row => new { id = FilmJson.Text(row.Value, "id"), row.SourceDisplay, row.LineOrPanDisplay,
                detailId = row.DetailOrShareDisplay, row.Enabled, row.FailureCount }).ToArray() }).ToArray(),
        blockGroups = BlockGroups.Select(group => new { targetId = group.Id, title = group.Title, poster = group.Poster, count = group.Rows.Count,
            items = group.Rows.Select(row => new { id = FilmJson.Text(row.Value, "id"), row.SourceDisplay, row.LineOrPanDisplay,
                detailId = row.DetailOrShareDisplay, row.Enabled, row.FailureCount }).ToArray() }).ToArray(),
        historyFastStart = preferences?.HistoryFastStart ?? false
    };

    internal async Task<object?> TryDebugPlaybackSettingsActionAsync(string command, JsonElement? parameters, CancellationToken token)
    {
        switch (command)
        {
            case "historyfaststartinfo":
                if (HistoryFastStartInfo.Flyout is not { } flyout)
                    return new { shown = false, key = "historyFastStartInfo" };
                flyout.ShowAt(HistoryFastStartInfo);
                return new { shown = true, key = "historyFastStartInfo" };
            case "manual.search": return await service.SearchTmdbTargetsAsync(DebugParams.GetString(parameters, "query") ?? "", token);
            case "manual.sitesearch": return await service.SearchSiteDetailsAsync(DebugParams.GetString(parameters, "sourceKey") ?? "",
                DebugParams.GetString(parameters, "query") ?? "", DebugParams.GetInt(parameters, "page") ?? 1, token);
            case "manual.save":
                if (parameters is not { ValueKind: JsonValueKind.Object } input || !input.TryGetProperty("item", out var item))
                    throw DebugApiException.InvalidArgument("manual.save requires item.");
                await service.SaveManualAsync(item); await LoadAsync(); return new { saved = true };
            case "manual.remove": await service.RemoveManualAsync(DebugParams.GetString(parameters, "id") ?? ""); await LoadAsync(); return new { removed = true };
            case "manual.removetarget": await service.RemoveManualsByTargetAsync(DebugParams.GetString(parameters, "targetId") ?? ""); await LoadAsync(); return new { removed = true };
            case "block.removetarget": await service.RemoveBlocksByTargetAsync(DebugParams.GetString(parameters, "targetId") ?? ""); await LoadAsync(); return new { removed = true };
            case "block.clear": await service.RemoveBlockAsync(null); await LoadAsync(); return new { cleared = true };
            case "block.remove":
                if (parameters is not { ValueKind: JsonValueKind.Object } blockArgs || !blockArgs.TryGetProperty("block", out var block))
                    throw DebugApiException.InvalidArgument("block.remove requires block.");
                await service.RemoveBlockAsync(block); await LoadAsync(); return new { removed = true };
            default: return null;
        }
    }

    private void Changed(string name = "") => PropertyChanged?.Invoke(this, new(name));
    private void ManualTargets_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        Changed(nameof(SelectedManualRows));
        Changed(nameof(CurrentManualTargetId)); Changed(nameof(CurrentManualTitle)); Changed(nameof(CanRemoveManualTarget));
        Changed(nameof(HasNoManualRows));
    }
    private void BlockTargets_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        Changed(nameof(SelectedBlockRows));
        Changed(nameof(CurrentBlockTargetId)); Changed(nameof(CurrentBlockTitle)); Changed(nameof(CanRemoveBlockTarget));
        Changed(nameof(HasNoBlockRows));
    }
    private void Notify(string value) => NoticeOutlet.Post(this, value);
    internal void SelectSection(string value)
    {
        if (stopping) return;
        if (section != value) { Deactivate(); section = value; }
        PresentSection();
    }
    internal void RefreshPreferences(FilmPreferences value)
    {
        preferences = value;
        PopulatePreferences(value);
        Changed(nameof(BuildDebugSnapshot));
    }

    internal void HydrateLocalPreferences()
    {
        if (service.CachedPreferences is { } cached)
        {
            preferences = cached;
            PopulatePreferences(cached);
            readBusy = false;
            Changed(nameof(Idle));
        }
    }

    internal async Task ShowAsync(string value)
    {
        SelectSection(value);
        active = true;
        if (stopping) return;
        if ((preferences is null || section == "preferences" && !libraryLoaded) && IsLoaded && DesktopVisual.IsVisible(this)) await LoadAsync();
    }
    private void Service_LibraryChanged(object? sender, EventArgs e)
    {
        _ = dispatcher.Queue.TryEnqueue(() =>
        {
            if (mutating) return;
            libraryLoaded = false;
            if (IsLoaded && DesktopVisual.IsVisible(this)) _ = LoadAsync();
        });
    }
    private void PresentSection()
    {
        PreferencesForm.Visibility = section == "preferences" ? Visibility.Visible : Visibility.Collapsed;
        CleanForm.Visibility = section == "clean" ? Visibility.Visible : Visibility.Collapsed;
    }
    internal void Deactivate()
    {
        active = false;
        editorLifetime?.Cancel();
        confirmLifetime?.Cancel();
        Changed();
    }
    internal void InvalidateCache() { preferences = null; libraryLoaded = false; }
    internal async Task PrepareShutdownAsync()
    {
        stopping = true;
        if (section == "preferences") service.LibraryChanged -= Service_LibraryChanged;
        Deactivate();
        // Drain admitted work, not the historical outcome of the last save. A failed
        // save is reported by its UI wrapper; it is not a failed resource retirement.
        await Task.WhenAll(reading ?? Task.CompletedTask, (Task?)mutation ?? Task.CompletedTask);
    }
    private async void View_Loaded(object sender, RoutedEventArgs e)
    {
        active = true;
        HydrateLocalPreferences();
        if (preferences is null)
            try { await LoadAsync(); }
            catch (OperationCanceledException) { }
            catch (ObjectDisposedException) { }
    }
    private void View_Unloaded(object sender, RoutedEventArgs e)
    {
        if (!IsLoaded) Deactivate();
    }
    private async void Retry_Click(object sender, RoutedEventArgs e)
    {
        if (HasReadFailure && CanRetryRead)
            try { await LoadAsync(); }
            catch (OperationCanceledException) { }
            catch (ObjectDisposedException) { }
    }
    private Task LoadAsync()
    {
        if (!active || stopping || !IsLoaded || !DesktopVisual.IsVisible(this)) return Task.CompletedTask;
        if (mutation is { IsCompleted: false })
            return AfterPendingAsync();
        if (reading is { IsCompleted: false }) return reading;
        return reading = ReadAsync();
    }
    private async Task AfterPendingAsync()
    {
        while (active && !stopping)
        {
            if (mutation is { IsCompleted: false } write) { await write; continue; }
            if (reading is { IsCompleted: false } load) { await load; continue; }
            break;
        }
        if (active && !stopping && reading is null or { IsCompleted: true }) _ = LoadAsync();
    }
    private async Task ReadAsync()
    {
        using var currentRead = new CancellationTokenSource();
        var token = currentRead.Token;
        string requestedSection = section;
        string? selectedManual = (ManualTargets.SelectedItem as FilmSettingGroup)?.Id;
        string? selectedBlock = (BlockTargets.SelectedItem as FilmSettingGroup)?.Id;
        dispatcher.VerifyAccess();
        HydrateLocalPreferences();
        readBusy = preferences is null; ReadFailed = LibraryFailed = false; Changed();
        try
        {
            var loaded = preferences ?? await service.ReadPreferencesAsync(token);
            if (preferences is null) { PopulatePreferences(loaded); preferences = loaded; }
            readBusy = false;
            libraryBusy = active && !stopping && requestedSection == section && requestedSection == "preferences";
            Changed();
            if (libraryBusy)
            {
                try
                {
                    var value = await service.ReadLibraryAsync(token);
                    metadata = FilmSettingsLogic.ParseLibraryMetadata(value);
                    var manual = FilmSettingsLogic.ReadLibraryRows(value, "manual", metadata);
                    var blocks = FilmSettingsLogic.ReadLibraryRows(value, "blocks", metadata);
                    libraryLoaded = true;
                    rows = manual.Concat(blocks).ToArray();
                    ManualGroups = FilmSettingsLogic.GroupLibraryRows(manual, metadata, true);
                    BlockGroups = FilmSettingsLogic.GroupLibraryRows(blocks, metadata, false);
                    FilterGroups(ManualFilter, null!);
                    FilterGroups(BlockFilter, null!);
                    Changed();
                    ManualTargets.SelectedItem = filteredManualGroups.FirstOrDefault(group => group.Id == selectedManual) ?? filteredManualGroups.FirstOrDefault();
                    BlockTargets.SelectedItem = filteredBlockGroups.FirstOrDefault(group => group.Id == selectedBlock) ?? filteredBlockGroups.FirstOrDefault();
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested) { }
                catch (Exception error)
                {
                    DebugLog.Warn(DebugCategories.FilmPlayback, "film.playback", "library.read.error", error: error);
                    if (active && !stopping)
                    {
                        LibraryFailed = true;
                        if (!FilmPlaybackError.IsCancelled(error))
                            Notify(FilmPlaybackError.Message(error, "匹配记录读取失败"));
                    }
                }
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.FilmPlayback, "film.playback", "preferences.read.error", error: error);
            if (active && !stopping)
            {
                ReadFailed = true;
                if (!FilmPlaybackError.IsCancelled(error))
                    Notify(FilmPlaybackError.Message(error, "影视设置读取失败"));
            }
        }
        finally
        {
            readBusy = libraryBusy = false; Changed();
        }
    }
    private static void ReconcileGroups(ObservableCollection<FilmSettingGroup> current, IReadOnlyList<FilmSettingGroup> next)
    {
        for (int i = 0; i < next.Count; i++)
        {
            int old = -1;
            for (int j = i; j < current.Count; j++) if (current[j].Id == next[i].Id) { old = j; break; }
            if (old < 0) current.Insert(i, next[i]);
            else { if (old != i) current.Move(old, i); current[i].ApplyFrom(next[i]); }
        }
        while (current.Count > next.Count) current.RemoveAt(current.Count - 1);
    }

    private async void HistoryFastStart_Click(object sender, RoutedEventArgs e)
    {
        if (preferences is not { } current || !Idle) return;
        var next = current with { HistoryFastStart = HistoryFastStartToggle.IsChecked == true };
        await MutateAsync(() => service.SavePreferencesAsync(next, "historyFastStart"), saved => { preferences = saved; PopulatePreferences(saved); }, "");
    }

    private void PopulatePreferences(FilmPreferences value)
    {
        if (section == "clean") CleanKeywords.Text = string.Join(",", value.SiteCleanKeywords);
        else
        {
            ReplaceOrder(ruleItems, value.RuleOrder); ReplaceOrder(panItems, value.PanOrder);
            Keywords.Text = string.Join(",", value.Keywords);
            HistoryFastStartToggle.IsChecked = value.HistoryFastStart;
        }
    }
    private void PopulateOrders()
    {
        if (preferences is not { } value) return;
        ReplaceOrder(ruleItems, value.RuleOrder); ReplaceOrder(panItems, value.PanOrder);
    }
    private static void ReplaceOrder(ObservableCollection<FilmOrderOption> items, string[] order)
    {
        order = order.Distinct(StringComparer.Ordinal).ToArray();
        foreach (var item in items.Where(item => !order.Contains(item.Id, StringComparer.Ordinal)).ToArray()) items.Remove(item);
        for (int index = 0; index < order.Length; index++)
        {
            var item = items.FirstOrDefault(item => item.Id == order[index]);
            if (item is null) items.Insert(index, new(order[index], FilmSettingsLogic.FormatOptionLabel(order[index])));
            else if (items.IndexOf(item) != index) items.Move(items.IndexOf(item), index);
        }
    }
    private async void Order_Move(object? sender, SettingsPriorityMoveEventArgs e)
    {
        if (preferences is null || !Idle || sender is not SettingsPriorityList list ||
            list.ItemsSource is not ObservableCollection<FilmOrderOption> items) return;
        int source = items.IndexOf((FilmOrderOption)e.Source), destination = items.IndexOf((FilmOrderOption)e.Target);
        if (source < 0 || destination < 0 || source == destination) return;
        items.Move(source, destination);
        var order = items.Select(item => item.Id).ToArray();
        var draft = ReferenceEquals(list, RuleOrder) ? preferences with { RuleOrder = order } : preferences with { PanOrder = order };
        bool saved = await MutateAsync(() => service.SavePreferencesAsync(draft, ReferenceEquals(list, RuleOrder) ? "ruleOrder" : "panOrder"),
            value => { preferences = value; PopulateOrders(); }, "设置已保存");
        if (!saved && active && !stopping) PopulateOrders();
    }
    private FilmPreferences Draft() => section == "clean"
        ? preferences! with { SiteCleanKeywords = FilmSettingsLogic.ParseKeywords(CleanKeywords.Text) }
        : preferences! with { Keywords = FilmSettingsLogic.ParseKeywords(Keywords.Text) };
    private async void SavePreferences_Click(object sender, RoutedEventArgs e)
    {
        if (preferences is null || !Idle) return;
        var draft = Draft();
        await MutateAsync(() => service.SavePreferencesAsync(draft, section == "clean" ? "siteCleanKeywords" : "keywords"), saved =>
        {
            preferences = saved;
            if (section == "clean") CleanKeywords.Text = string.Join(",", saved.SiteCleanKeywords);
            else Keywords.Text = string.Join(",", saved.Keywords);
        }, "设置已保存");
    }
    private async void Restore_Click(object sender, RoutedEventArgs e)
    {
        if (preferences is null || !Idle || sender is not Button { Tag: string group }) return;
        var (next, field) = FilmSettingsLogic.BuildRestorePreferences(preferences, group);
        await MutateAsync(() => service.SavePreferencesAsync(next, field), saved =>
        {
            preferences = saved;
            if (group == "keywords") Keywords.Text = string.Join(",", saved.Keywords);
            else if (group == "clean") CleanKeywords.Text = string.Join(",", saved.SiteCleanKeywords);
            else PopulateOrders();
        }, "已恢复默认");
    }
    private Task<bool> MutateAsync<T>(Func<Task<T>> action, Action<T>? publish, string success)
    {
        if (!Idle) return Task.FromResult(false);
        mutating = true; Changed();
        return mutation = RunAsync();

        async Task<bool> RunAsync()
        {
            try
            {
                // Durable work keeps its original payload and settles after a view retires.
                var saved = await action();
                publish?.Invoke(saved);
                if (active && !stopping && IsLoaded && DesktopVisual.IsVisible(this)) Notify(success);
                return true;
            }
            catch (Exception error)
            {
                DebugLog.Warn(DebugCategories.FilmPlayback, "film.playback", "settings.write.error", error: error);
                // An admitted write belongs to the settings owner, not the selected
                // section. Its failure is still a notification, never stale row data.
                Notify("保存失败");
                return false;
            }
            finally { mutating = false; Changed(); }
        }
    }
    private async void ManualEnabled_Toggled(object sender, RoutedEventArgs e)
    {
        if (sender is not CheckBox { Tag: FilmSettingRow row } toggle || !row.Manual || !CanEditLibrary) return;
        var item = JsonNode.Parse(row.Value.GetRawText())!.AsObject();
        item["enabled"] = toggle.IsChecked == true;
        await MutateAsync(() => service.SaveManualAsync(JsonSerializer.SerializeToElement(item)), null, "人工匹配已更新");
        if (active && !stopping) await LoadAsync();
    }

    private async void Remove_Click(object sender, RoutedEventArgs e)
    {
        if (!CanEditLibrary || sender is not Button { Tag: FilmSettingRow row } || !Rows.Contains(row)) return;
        if (!await ConfirmAsync("删除记录", row.Title)) return;
        if (!active || stopping) return;
        await MutateAsync(async () =>
        {
            if (row.Manual) await service.RemoveManualAsync(FilmJson.RequiredText(row.Value, "id"));
            else await service.RemoveBlockAsync(row.Value);
            return true;
        }, null, "记录已删除");
        if (active && !stopping) await LoadAsync();
    }
    private async void ClearRecords_Click(object sender, RoutedEventArgs e)
    {
        if (!CanEditLibrary || section != "preferences") return;
        if (!await ConfirmAsync("清空匹配禁用记录", "清空全部匹配禁用记录？") || !active || stopping) return;
        await MutateAsync(() => service.RemoveBlockAsync(null), null, "匹配禁用记录已清空");
        if (active && !stopping) await LoadAsync();
    }
    private async void RemoveManualTarget_Click(object sender, RoutedEventArgs e) => await SafeRemoveTargetAsync(sender, true);
    private async void RemoveBlockTarget_Click(object sender, RoutedEventArgs e) => await SafeRemoveTargetAsync(sender, false);
    private async Task SafeRemoveTargetAsync(object sender, bool manual)
    {
        try { await RemoveTargetAsync(sender, manual); }
        catch (OperationCanceledException) { }
        catch (Exception error) { NoticeOutlet.Post(this, error.Message, level: "error"); }
    }
    private async Task RemoveTargetAsync(object sender, bool manual)
    {
        if (sender is not Button { Tag: string target } || string.IsNullOrWhiteSpace(target) || !CanEditLibrary) return;
        if (!await ConfirmAsync("删除整片记录", "确定删除该影片的全部记录？") || !active || stopping) return;
        await MutateAsync(() => manual ? service.RemoveManualsByTargetAsync(target) : service.RemoveBlocksByTargetAsync(target), null, "记录已删除");
        if (active && !stopping) await LoadAsync();
    }
    private void FilterGroups(object sender, TextChangedEventArgs e)
    {
        string query = ((TextBox)sender).Text.Trim();
        var source = ReferenceEquals(sender, ManualFilter) ? ManualGroups : BlockGroups;
        var destination = ReferenceEquals(sender, ManualFilter) ? filteredManualGroups : filteredBlockGroups;
        var filtered = source.Where(group => query.Length == 0 || (group.Title + " " + group.Rows.Select(row => row.SourceDisplay + " " + row.LineOrPanDisplay).Aggregate("", (a,b) => a + " " + b)).Contains(query, StringComparison.CurrentCultureIgnoreCase)).ToArray();
        ReconcileGroups(destination, filtered);
    }

    private async Task<bool> ConfirmAsync(string title, string content)
    {
        if (confirmLifetime is not null) return false;
        using var cts = new CancellationTokenSource();
        confirmLifetime = cts;
        var request = new DesktopDialogRequest
        {
            Title = title,
            Message = content,
            PrimaryButtonText = "确定",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Close
        };
        try
        {
            return await DesktopModalHost.ShowDialogAsync(this, request, cts.Token) == DesktopDialogResult.Primary;
        }
        catch (OperationCanceledException) { return false; }
        finally { if (ReferenceEquals(confirmLifetime, cts)) confirmLifetime = null; }
    }
    private void AddManual_Click(object sender, RoutedEventArgs e) => OpenEditor(null);
    private void Edit_Click(object sender, RoutedEventArgs e)
    { if (sender is Button { Tag: FilmSettingRow row } && Rows.Contains(row)) OpenEditor(row.Value); }

    private async void OpenEditor(JsonElement? stored)
    {
        try
        {
        if (!CanEditLibrary || section != "preferences" || editorLifetime is not null) return;
        string selectedTarget = (ManualTargets.SelectedItem as FilmSettingGroup)?.Id ?? targetId() ?? "";
        var editor = new FilmManualMatchDialogView(stored, selectedTarget, service);
        await editor.PrepareAsync();
        var cts = new CancellationTokenSource();
        editorLifetime = cts;
        bool savedOk = false;
        var request = new DesktopDialogRequest
        {
            Title = stored is null ? "添加人工匹配" : "编辑人工匹配",
            Content = editor,
            PrimaryButtonText = "保存",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary,
            MinWidth = 560,
            MaxWidth = 680,
            OnPrimaryAsync = async () =>
            {
                if (!active || stopping || !ReferenceEquals(editorLifetime, cts) || !Idle) return false;
                if (!editor.TryBuildPayload(out var payload, out var errorMessage))
                {
                    Notify(errorMessage!);
                    return false;
                }
                bool saved = await MutateAsync(() => service.SaveManualAsync(payload), null, "人工匹配已保存");
                if (!active || stopping || !ReferenceEquals(editorLifetime, cts)) return true;
                if (saved) { savedOk = true; return true; }
                return false;
            }
        };
        try
        {
            await DesktopModalHost.ShowDialogAsync(this, request, cts.Token);
        }
        catch (OperationCanceledException) { }
        finally
        {
            editor.ClearSensitiveInputs();
            if (ReferenceEquals(editorLifetime, cts)) editorLifetime = null;
            cts.Dispose();
        }
        if (savedOk && active && !stopping) await LoadAsync();

        }
        catch (OperationCanceledException) { }
        catch (Exception error) { NoticeOutlet.Post(this, error.Message, level: "error"); }

}

    }
