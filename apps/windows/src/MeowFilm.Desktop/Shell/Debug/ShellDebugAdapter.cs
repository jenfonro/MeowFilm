using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using System.Diagnostics;
using System.Text.Json;
using MeowFilm.Core.Debug;
using MeowFilm.Core;
using Microsoft.UI.Dispatching;

namespace MeowFilm.Desktop;

internal sealed partial class ShellDebugAdapter(ShellWindow shell) : IDebugShellHost
{
    private static readonly IReadOnlyList<string> ShellTargets =
    [
        "settings.general", "settings.general.sync", "settings.cache", "settings.media-controls"
    ];

    private static readonly IReadOnlyList<string> BaseActions =
    [
        "section.item.invoke", "section.action.invoke", "section.more", "section.page", "header.action.invoke", "tab.select", "list.item.invoke",
        "list.load_more", "search.submit", "dialog.action", "setting.set", "setting.action",
        "window.close_request", "app.quit", "search.scope.open", "search.scope.select",
        "search.history.open", "search.history.close", "search.history.select", "search.history.remove", "search.history.clear",
        "dropdown.open", "dropdown.select", "dropdown.close", "nonclient.refresh",
        "sync.profile.get", "sync.profile.save", "sync.server.setup", "sync.connect.resolve", "sync.connect.cancel",
        "sync.trigger", "sync.disconnect", "sync.password.change",
        "sync.users.list", "sync.users.create", "sync.users.update", "sync.users.delete",
        "sync.package.export", "sync.package.import", "sync.subdir.migrate",
        "sync.handoff.probe", "sync.music_cookies.get"
    ];

    public bool IsWindowReady => shell.IsLoaded && !shell.IsClosing && !shell.IsClosed;
    public IReadOnlyList<string> SupportedTargets
    {
        get
        {
            var seen = new HashSet<string>(StringComparer.Ordinal);
            var list = new List<string>();
            void Add(string value) { if (seen.Add(value)) list.Add(value); }
            foreach (var adapter in AllAdapters())
                foreach (var target in adapter.SupportedDebugTargets) Add(target);
            foreach (var target in ShellTargets) Add(target);
            return list;
        }
    }
    public IReadOnlyList<string> SupportedActions => BaseActions;

    private Task<T> OnUiAsync<T>(Func<Task<T>> action, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (shell.Dispatcher.HasThreadAccess) return action();
        return shell.Dispatcher.EnqueueAsync(action, DispatcherQueuePriority.Normal, cancellationToken);
    }

    private Task<T> OnUiAsync<T>(Func<T> action, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (shell.Dispatcher.HasThreadAccess) return Task.FromResult(action());
        return shell.Dispatcher.EnqueueAsync(action, DispatcherQueuePriority.Normal, cancellationToken);
    }

    private static IDebugModuleAdapter? AsAdapter(object? candidate) =>
        candidate is IDebugModuleAdapterSource source ? source.DebugAdapter : candidate as IDebugModuleAdapter;

    private IEnumerable<IDebugModuleAdapter> AllAdapters()
    {
        foreach (var session in shell.Modules.Sessions)
            if (AsAdapter(session.Module) is { } adapter) yield return adapter;
        foreach (var page in shell.Modules.Pages)
            if (AsAdapter(page.Page) is { } adapter) yield return adapter;
    }

    private IDebugModuleAdapter? FindAdapter(string moduleId) =>
        AllAdapters().FirstOrDefault(a => string.Equals(a.DebugModuleId, moduleId, StringComparison.OrdinalIgnoreCase));

    private ModuleSession? FindSession(string moduleId) =>
        shell.Modules.Sessions.FirstOrDefault(s => string.Equals(s.Module.Id, moduleId, StringComparison.OrdinalIgnoreCase));

    private IDebugModuleAdapter? ResolveForegroundOverlayAdapter(out string overlayTarget)
    {
        if (shell.Surfaces.Queue.IsOpen)
        {
            overlayTarget = "music.queue";
            return AsAdapter(shell.Surfaces.Queue.Session?.Module) ?? FindAdapter("music");
        }
        if (shell.Surfaces.Detail.IsOpen)
        {
            overlayTarget = "music.player";
            return AsAdapter(shell.Surfaces.Detail.Session?.Module) ?? FindAdapter("music");
        }
        overlayTarget = "";
        return null;
    }

    public Task<object> ProbeUiThreadAsync(CancellationToken cancellationToken)
    {
        var sw = Stopwatch.GetTimestamp();
        return OnUiAsync<object>(() =>
        {
            var latencyMs = Stopwatch.GetElapsedTime(sw).TotalMilliseconds;
            return new
            {
                responsive = true,
                dispatchLatencyMs = Math.Round(latencyMs, 3),
                managedThreadId = Environment.CurrentManagedThreadId,
                loaded = shell.IsLoaded,
                isClosing = shell.IsClosing,
                isBusy = shell.IsRequestBusy,
                stack = Environment.StackTrace
            };
        }, cancellationToken);
    }

    private sealed record PlaybackSnapshot(JsonElement? Music, JsonElement? Film, object Payload);

    private async Task<PlaybackSnapshot> GetPlaybackSnapshotOnUiAsync(CancellationToken cancellationToken)
    {
        object? music = FindAdapter("music") is { } m ? await m.GetDebugPlaybackStateAsync(cancellationToken) : null;
        object? film = FindAdapter("film") is { } f ? await f.GetDebugPlaybackStateAsync(cancellationToken) : null;
        JsonElement? musicJson = music is not null ? JsonSerializer.SerializeToElement(music) : null;
        JsonElement? filmJson = film is not null ? JsonSerializer.SerializeToElement(film) : null;
        string? activeOwner = shell.ActivePlaybackOwnerProvider?.Invoke();
        if (string.IsNullOrEmpty(activeOwner))
        {
            if (musicJson is { ValueKind: JsonValueKind.Object } mj && mj.TryGetProperty("state", out var ms) &&
                ms.GetString() is "playing" or "buffering")
                activeOwner = "music";
            else if (filmJson is { ValueKind: JsonValueKind.Object } fj && fj.TryGetProperty("state", out var fs) &&
                fs.GetString() is "playing" or "buffering")
                activeOwner = "film";
            else if (musicJson is { ValueKind: JsonValueKind.Object } mPaused && mPaused.TryGetProperty("state", out var mps) &&
                mps.GetString() is "paused" or "error" &&
                mPaused.TryGetProperty("track", out var mTrack) && mTrack.ValueKind == JsonValueKind.Object)
                activeOwner = "music";
            else if (filmJson is { ValueKind: JsonValueKind.Object } fPaused && fPaused.TryGetProperty("state", out var fps) &&
                fps.GetString() is "paused" or "error")
                activeOwner = "film";
        }
        return new PlaybackSnapshot(musicJson, filmJson, new { activeOwner, music = musicJson, film = filmJson });
    }

    public Task<object> GetPlaybackStateAsync(CancellationToken cancellationToken) =>
        OnUiAsync<object>(async () => (await GetPlaybackSnapshotOnUiAsync(cancellationToken)).Payload, cancellationToken);

    public Task<object> PlaybackCommandAsync(string domain, string command, JsonElement? parameters, CancellationToken cancellationToken) =>
        OnUiAsync<object>(async () =>
        {
            var normalized = domain.Trim().ToLowerInvariant();
            if (normalized is not ("music" or "film"))
                throw DebugApiException.InvalidArgument($"Invalid playback domain: '{domain}' (expected 'music' or 'film').");
            var adapter = FindAdapter(normalized) ?? throw DebugApiException.NotFound($"Module '{normalized}' not found.");
            var res = await adapter.TryDebugPlaybackCommandAsync(command.Trim().ToLowerInvariant(), parameters, cancellationToken)
                ?? throw DebugApiException.InvalidArgument($"Unsupported playback command '{command}' for '{normalized}'.");
            return new { domain = normalized, command, state = res };
        }, cancellationToken);

    public Task<object> NovelCommandAsync(string command, JsonElement? parameters, CancellationToken cancellationToken) =>
        OnUiAsync<object>(async () =>
        {
            var adapter = FindAdapter("novel") ?? throw DebugApiException.NotFound("Novel module not found.");
            var res = await adapter.TryDebugNovelCommandAsync(command.Trim().ToLowerInvariant(), parameters, cancellationToken)
                ?? throw DebugApiException.InvalidArgument($"Unsupported novel command '{command}'.");
            return new { command, result = res };
        }, cancellationToken);

    private static string? NullIfEmpty(string? value) => string.IsNullOrWhiteSpace(value) ? null : value;
    public Task<object> PerformActionAsync(string action, JsonElement? parameters, bool waitIdle, int timeoutMs, CancellationToken cancellationToken) =>
        OnUiAsync<object>(async () =>
        {
            var started = Stopwatch.GetTimestamp();
            var normalized = action.Trim().ToLowerInvariant();
            DebugLog.Info(DebugCategories.UiAction, normalized, "action.start", new { action = normalized, @params = parameters });

            object? outcome = null;
            if (normalized == "search.submit")
            {
                var query = DebugParams.GetString(parameters, "query");
                if (string.IsNullOrWhiteSpace(query))
                    throw DebugApiException.InvalidArgument("search.submit requires non-empty 'query'.");
                await OpenSearchTargetAsync(parameters, cancellationToken);
                outcome = new { submitted = true, query };
            }
            else if (normalized == "header.action.invoke")
            {
                outcome = await shell.PageHeaderHost.InvokeDebugActionAsync(DebugParams.GetString(parameters, "id"),
                    DebugParams.GetString(parameters, "label"), DebugParams.GetInt(parameters, "index"));
            }
            else if (normalized == "dialog.action")
            {
                outcome = await HandleDialogActionAsync(parameters);
            }
            else if (normalized is "window.close_request" or "app.quit")
            {
                bool forceExit = normalized == "app.quit" ||
                    DebugParams.GetBool(parameters, "exit") == true ||
                    DebugParams.GetBool(parameters, "force") == true;
                outcome = await shell.CloseCoordinator.HandleDebugCloseRequestAsync(forceExit);
            }
            else if (normalized == "search.scope.open")
            {
                outcome = HandleSearchScopeOpen();
            }
            else if (normalized == "search.scope.select")
            {
                outcome = HandleSearchScopeSelect(parameters, includeKind: false);
            }
            else if (normalized == "dropdown.open")
            {
                outcome = HandleDropdownOpen(parameters);
            }
            else if (normalized == "dropdown.select")
            {
                outcome = HandleDropdownSelect(parameters);
            }
            else if (normalized == "dropdown.close")
            {
                outcome = HandleDropdownClose();
            }
            else if (normalized == "search.history.open")
            {
                outcome = HandleSearchHistoryOpen();
            }
            else if (normalized == "search.history.close")
            {
                outcome = HandleSearchHistoryClose();
            }
            else if (normalized == "search.history.select")
            {
                outcome = HandleSearchHistorySelect(parameters);
            }
            else if (normalized == "search.history.remove")
            {
                outcome = await HandleSearchHistoryRemoveAsync(parameters);
            }
            else if (normalized == "search.history.clear")
            {
                outcome = await HandleSearchHistoryClearAsync();
            }
            else if (normalized == "nonclient.refresh")
            {
                shell.Caption?.RefreshImmediate();
                outcome = shell.Caption?.InspectDebugState() ?? new { refreshed = false };
            }
            else if (normalized == "tab.select" &&
                     !shell.Surfaces.Queue.IsOpen && !shell.Surfaces.Detail.IsOpen &&
                     string.Equals(DebugParams.GetString(parameters, "group"), "settings-section", StringComparison.OrdinalIgnoreCase) &&
                     shell.Modules.CurrentSession is { IsSettingsOpen: true } && shell.Modules.IsGeneralSettingsOpen &&
                     shell.Modules.GeneralSettingsHost.Content is GeneralSettingsView generalView)
            {
                var id = DebugParams.GetString(parameters, "id");
                if (string.IsNullOrWhiteSpace(id) && DebugParams.GetInt(parameters, "index") is { } idx)
                {
                    id = generalView.SelectAreaByIndex(idx)
                        ?? throw DebugApiException.InvalidArgument($"General settings tab index {idx} out of range.");
                    outcome = new { selected = id };
                }
                else
                {
                    if (string.IsNullOrWhiteSpace(id) || !generalView.SelectArea(id))
                        throw DebugApiException.NotFound($"Unable to select general settings tab '{id}'.");
                    outcome = new { selected = id };
                }
            }
            else if (normalized == "setting.set" &&
                     string.Equals(DebugParams.GetString(parameters, "domain"), "general", StringComparison.OrdinalIgnoreCase))
            {
                var key = DebugParams.GetString(parameters, "key") ?? throw DebugApiException.InvalidArgument("Missing 'key'.");
                if (parameters is not { ValueKind: JsonValueKind.Object } obj || !obj.TryGetProperty("value", out var val))
                    throw DebugApiException.InvalidArgument("Missing 'value'.");
                if (shell.Modules.GeneralSettingsHost.Content is not GeneralSettingsView gv || !await gv.TryDebugSetAsync(key, val))
                    throw DebugApiException.InvalidArgument($"Unsupported general setting '{key}'.");
                outcome = new { saved = true, domain = "general", key };
            }
            else if (normalized == "setting.action" &&
                     string.Equals(DebugParams.GetString(parameters, "domain"), "general", StringComparison.OrdinalIgnoreCase))
            {
                var cmd = DebugParams.GetString(parameters, "command") ?? throw DebugApiException.InvalidArgument("Missing 'command'.");
                if (string.Equals(cmd, "reset_user_data", StringComparison.OrdinalIgnoreCase))
                {
                    shell.ConfirmUserDataReset();
                    outcome = new { dialogOpened = true };
                }
                else if (string.Equals(cmd, "open_export_dialog", StringComparison.OrdinalIgnoreCase))
                {
                    if (shell.Modules.GeneralSettingsHost.Content is not GeneralSettingsView gv || !gv.OpenExportOptionsDialog())
                        throw DebugApiException.InvalidState("Export options dialog is unavailable.");
                    outcome = new { dialogOpened = true };
                }
                else if (string.Equals(cmd, "clear_artwork_cache", StringComparison.OrdinalIgnoreCase))
                {
                    var cachePrefs = shell.CachePreferences
                        ?? throw DebugApiException.InvalidState("Cache preferences are not attached.");
                    var loader = shell.ArtworkLoader
                        ?? throw DebugApiException.InvalidState("Global artwork loader is not attached.");
                    await cachePrefs.ClearImageCacheAsync(cancellationToken);
                    outcome = new { executed = true, command = cmd, stats = loader.GetStats() };
                }
                else if (string.Equals(cmd, "clear_film_video_cache", StringComparison.OrdinalIgnoreCase))
                {
                    var cachePrefs = shell.CachePreferences ?? throw DebugApiException.InvalidState("Cache preferences are not attached.");
                    await cachePrefs.ClearFilmVideoCacheAsync(cancellationToken);
                    outcome = new { executed = true, command = cmd };
                }
                else if (string.Equals(cmd, "export_settings", StringComparison.OrdinalIgnoreCase) ||
                         string.Equals(cmd, "import_settings", StringComparison.OrdinalIgnoreCase))
                {
                    var path = DebugParams.GetString(parameters, "path");
                    var url = DebugParams.GetString(parameters, "url");
                    if (string.IsNullOrWhiteSpace(path) && string.IsNullOrWhiteSpace(url))
                        throw DebugApiException.InvalidArgument($"'{cmd}' requires non-empty 'path' or 'url'.");
                    if (shell.Modules.GeneralSettingsHost.Content is not GeneralSettingsView gv || gv.DataManagement is not { } dm)
                        throw DebugApiException.InvalidState("Data management is not attached.");
                    if (string.Equals(cmd, "export_settings", StringComparison.OrdinalIgnoreCase))
                    {
                        if (string.IsNullOrWhiteSpace(path))
                            throw DebugApiException.InvalidArgument("'export_settings' requires non-empty 'path'.");
                        bool includePersonalData = DebugParams.GetBool(parameters, "includePersonalData") ?? true;
                        bool includeMusicAccounts = DebugParams.GetBool(parameters, "includeMusicAccounts") ?? false;
                        await dm.ExportToFileAsync(path, new SettingsExportOptions(includePersonalData, includeMusicAccounts), cancellationToken);
                        outcome = new { executed = true, command = cmd, path, url, includePersonalData, includeMusicAccounts };
                    }
                    else
                    {
                        var receipt = !string.IsNullOrWhiteSpace(url)
                            ? await dm.ImportFromUrlAsync(url, cancellationToken)
                            : await dm.ImportFromFileAsync(path!, cancellationToken);
                        outcome = new { executed = true, command = cmd, path, url, receipt = receipt.ToJsonObject() };
                    }
                }
                else throw DebugApiException.InvalidArgument($"Unsupported general settings command '{cmd}'.");
            }
            else if (normalized.StartsWith("sync.", StringComparison.Ordinal))
            {
                outcome = await HandleSyncDebugActionAsync(normalized, parameters, cancellationToken);
            }
            else if (normalized is not ("setting.set" or "setting.action") &&
                     ResolveForegroundOverlayAdapter(out var overlayTarget) is { } overlayAdapter)
            {
                outcome = await overlayAdapter.TryHandleDebugOverlayActionAsync(overlayTarget, normalized, parameters, cancellationToken)
                    ?? await overlayAdapter.TryHandleDebugActionAsync(normalized, parameters, settingsOpen: false, cancellationToken)
                    ?? throw DebugApiException.InvalidArgument($"Action '{normalized}' is not supported on foreground overlay '{overlayTarget}'.");
            }
            else
            {
                IDebugModuleAdapter? targetAdapter = null;
                bool settingsOpen = false;
                if (normalized is "setting.set" or "setting.action" && DebugParams.GetString(parameters, "domain") is { Length: > 0 } dom)
                {
                    targetAdapter = FindAdapter(dom);
                    settingsOpen = true;
                }
                else if (shell.Modules.CurrentPage is { } page && AsAdapter(page.Page) is { } pageAdapter)
                {
                    targetAdapter = pageAdapter;
                }
                else if (shell.Modules.CurrentSession is { } current && !(current.IsSettingsOpen && shell.Modules.IsGeneralSettingsOpen) &&
                         AsAdapter(current.Module) is { } modAdapter)
                {
                    targetAdapter = modAdapter;
                    settingsOpen = current.IsSettingsOpen;
                }
                if (targetAdapter is null)
                    throw DebugApiException.InvalidState($"No active module adapter can handle action '{normalized}'.");
                outcome = await targetAdapter.TryHandleDebugActionAsync(normalized, parameters, settingsOpen, cancellationToken)
                    ?? throw DebugApiException.InvalidArgument($"Action '{normalized}' is not supported on current surface '{targetAdapter.DebugModuleId}'.");
            }

            if (shell.IsClosed)
            {
                DebugLog.Info(DebugCategories.UiAction, normalized, "action.end",
                    new { action = normalized, outcome, shellReplaced = true },
                    durationMs: Stopwatch.GetElapsedTime(started).TotalMilliseconds);
                return new { action = normalized, result = outcome, state = (object?)null };
            }

            if (waitIdle)
                await WaitConditionOnUiAsync("idle", null, timeoutMs, cancellationToken);

            var state = BuildUiStateOnUi();
            DebugLog.Info(DebugCategories.UiAction, normalized, "action.end",
                new { action = normalized, outcome },
                durationMs: Stopwatch.GetElapsedTime(started).TotalMilliseconds);
            return new { action = normalized, result = outcome, state };
        }, cancellationToken);

    private object HandleSearchScopeOpen()
    {
        if (!DesktopVisual.IsVisible(shell.SearchTargetPicker) || !shell.SearchTargetPicker.IsEnabled)
            throw DebugApiException.InvalidState("Search scope picker is not visible or enabled.");
        shell.SearchTargetPicker.Open();
        return DropdownPlacement.DescribeSearchScope(shell.SearchTargetPicker, shell.Root);
    }

    private object HandleSearchScopeSelect(JsonElement? parameters, bool includeKind)
    {
        if (!DesktopVisual.IsVisible(shell.SearchTargetPicker) || !shell.SearchTargetPicker.IsEnabled)
            throw DebugApiException.InvalidState("Search scope picker is not visible or enabled.");
        var id = DebugParams.GetString(parameters, "id") ?? DebugParams.GetString(parameters, "value") ?? DebugParams.GetString(parameters, "target");
        var label = DebugParams.GetString(parameters, "label");
        var index = DebugParams.GetInt(parameters, "optionIndex") ?? DebugParams.GetInt(parameters, "itemIndex") ?? DebugParams.GetInt(parameters, "index");
        if (!shell.SearchTargetPicker.TrySelect(id, label, index))
            throw DebugApiException.NotFound("No matching search scope option found.");
        return includeKind
            ? new
            {
                kind = "search-scope",
                selectedValue = shell.SearchTargetPicker.SelectedValue,
                selectedLabel = shell.SearchTargetPicker.SelectedItem?.Label
            }
            : new
            {
                selectedValue = shell.SearchTargetPicker.SelectedValue,
                selectedLabel = shell.SearchTargetPicker.SelectedItem?.Label
            };
    }

    private object HandleDropdownOpen(JsonElement? parameters)
    {
        var kind = DebugParams.GetString(parameters, "kind")?.Trim().ToLowerInvariant();
        var name = DebugParams.GetString(parameters, "name");
        var automationName = DebugParams.GetString(parameters, "automationName");
        var index = DebugParams.GetInt(parameters, "index");

        if (kind == "search-scope" || string.Equals(name, "SearchTargetPicker", StringComparison.OrdinalIgnoreCase))
            return HandleSearchScopeOpen();

        var combo = FindVisibleComboBox(name, automationName, index)
            ?? throw DebugApiException.NotFound("No matching visible ComboBox found.");
        if (!combo.IsEnabled)
            throw DebugApiException.InvalidState("Target ComboBox is disabled.");
        combo.IsDropDownOpen = true;
        combo.UpdateLayout();
        return DropdownPlacement.DescribeComboBox(combo, shell.Root);
    }

    private object HandleDropdownSelect(JsonElement? parameters)
    {
        var kind = DebugParams.GetString(parameters, "kind")?.Trim().ToLowerInvariant();
        if (kind == "search-scope" || shell.SearchTargetPicker.IsDropDownOpen)
            return HandleSearchScopeSelect(parameters, includeKind: true);

        var name = DebugParams.GetString(parameters, "name");
        var automationName = DebugParams.GetString(parameters, "automationName");
        var comboIndex = DebugParams.GetInt(parameters, "comboIndex");
        var combo = DropdownPlacement.ActiveComboBox
            ?? FindVisibleComboBox(name, automationName, comboIndex)
            ?? throw DebugApiException.InvalidState("No active or matching ComboBox found.");
        if (!combo.IsEnabled)
            throw DebugApiException.InvalidState("Target ComboBox is disabled.");

        int? targetIndex = DebugParams.GetInt(parameters, "optionIndex") ?? DebugParams.GetInt(parameters, "itemIndex") ?? DebugParams.GetInt(parameters, "index");
        string? wantedValue = DebugParams.GetString(parameters, "value") ?? DebugParams.GetString(parameters, "id");
        string? wantedLabel = DebugParams.GetString(parameters, "label");

        int matchedIndex = -1;
        if (targetIndex is { } idx && idx >= 0 && idx < combo.Items.Count)
        {
            matchedIndex = idx;
        }
        else
        {
            for (int i = 0; i < combo.Items.Count; i++)
            {
                var item = combo.Items[i];
                var itemValue = DropdownPlacement.DescribeItemValue(combo, item);
                var itemLabel = DropdownPlacement.DescribeItemLabel(combo, item);
                if ((!string.IsNullOrWhiteSpace(wantedValue) && string.Equals(itemValue, wantedValue, StringComparison.OrdinalIgnoreCase)) ||
                    (!string.IsNullOrWhiteSpace(wantedLabel) && string.Equals(itemLabel, wantedLabel, StringComparison.OrdinalIgnoreCase)))
                {
                    matchedIndex = i;
                    break;
                }
            }
        }
        if (matchedIndex < 0)
            throw DebugApiException.NotFound("No matching dropdown option found.");

        combo.SelectedIndex = matchedIndex;
        combo.IsDropDownOpen = false;
        return new
        {
            kind = combo is EqualWidthComboBox ? "equal-width-combobox" : "combobox",
            selectedIndex = combo.SelectedIndex,
            selectedValue = DropdownPlacement.DescribeItemValue(combo, combo.SelectedItem),
            selectedLabel = DropdownPlacement.DescribeItemLabel(combo, combo.SelectedItem)
        };
    }

    private object HandleDropdownClose()
    {
        bool closedAny = false;
        if (shell.SearchCoordinator.IsHistoryOpen)
        {
            shell.SearchCoordinator.CloseHistory();
            closedAny = true;
        }
        if (shell.SearchTargetPicker.IsDropDownOpen)
        {
            shell.SearchTargetPicker.Close();
            closedAny = true;
        }
        if (DropdownPlacement.ActiveComboBox is { IsDropDownOpen: true } active)
        {
            active.IsDropDownOpen = false;
            closedAny = true;
        }
        foreach (var combo in CollectVisibleComboBoxes())
        {
            if (combo.IsDropDownOpen)
            {
                combo.IsDropDownOpen = false;
                closedAny = true;
            }
        }
        return new { closed = closedAny };
    }

    private object HandleSearchHistoryOpen()
    {
        shell.SearchCoordinator.OpenHistory();
        if (!shell.SearchCoordinator.IsHistoryOpen)
            throw DebugApiException.InvalidState("Search history could not be opened.");
        return DropdownPlacement.DescribeActiveDropdown(shell.Root)
            ?? throw DebugApiException.InvalidState("Search history surface is not registered.");
    }

    private object HandleSearchHistoryClose()
    {
        bool wasOpen = shell.SearchCoordinator.IsHistoryOpen;
        shell.SearchCoordinator.CloseHistory();
        return new { closed = wasOpen };
    }

    private string ResolveHistoryQuery(JsonElement? parameters)
    {
        var query = DebugParams.GetString(parameters, "query") ?? DebugParams.GetString(parameters, "value") ?? DebugParams.GetString(parameters, "text");
        if (string.IsNullOrWhiteSpace(query) && (DebugParams.GetInt(parameters, "index") ?? DebugParams.GetInt(parameters, "itemIndex")) is int index)
        {
            if (index < 0 || index >= shell.SearchCoordinator.HistoryRows.Count)
                throw DebugApiException.NotFound($"Search history row index {index} out of range.");
            query = shell.SearchCoordinator.HistoryRows[index].Query;
        }
        if (string.IsNullOrWhiteSpace(query))
            throw DebugApiException.InvalidArgument("Search history action requires 'query' or 'index'.");
        return shell.SearchCoordinator.HistoryRows.FirstOrDefault(row => string.Equals(row.Query, query, StringComparison.Ordinal))?.Query
            ?? throw DebugApiException.NotFound($"Search history query '{query}' not found.");
    }

    private object HandleSearchHistorySelect(JsonElement? parameters)
    {
        var query = ResolveHistoryQuery(parameters);
        shell.SearchCoordinator.SelectHistory(query);
        return new { selected = query };
    }

    private async Task<object> HandleSearchHistoryRemoveAsync(JsonElement? parameters)
    {
        var query = ResolveHistoryQuery(parameters);
        await shell.SearchCoordinator.RemoveHistoryAsync(query);
        return new { removed = query, count = shell.SearchCoordinator.HistoryRows.Count };
    }

    private async Task<object> HandleSearchHistoryClearAsync()
    {
        await shell.SearchCoordinator.ClearHistoryAsync();
        return new { cleared = true, count = shell.SearchCoordinator.HistoryRows.Count };
    }

    private ComboBox? FindVisibleComboBox(string? name, string? automationName, int? index)
    {
        var combos = CollectVisibleComboBoxes();
        if (!string.IsNullOrWhiteSpace(name))
            return combos.FirstOrDefault(c => string.Equals(c.Name, name, StringComparison.OrdinalIgnoreCase));
        if (!string.IsNullOrWhiteSpace(automationName))
            return combos.FirstOrDefault(c => string.Equals(AutomationProperties.GetName(c), automationName, StringComparison.OrdinalIgnoreCase));
        int targetIndex = index ?? 0;
        return targetIndex >= 0 && targetIndex < combos.Count ? combos[targetIndex] : null;
    }

    private List<ComboBox> CollectVisibleComboBoxes() =>
        DropdownPlacement.GetMountedComboBoxes(shell.Root)
            .Where(combo => combo.IsLoaded && DesktopVisual.IsVisible(combo))
            .ToList();

    private object? BuildActiveDialogStateOnUi()
    {
        if (shell.ActiveModalHost is not { ActiveContent: { } activePanel } host) return null;
        if (activePanel is IDesktopDebugModal modal)
        {
            var info = modal.DescribeDebugDialog();
            var explicitButtons = info.Buttons.Select((b, index) => (object)new
            {
                index,
                label = b.Label,
                automationName = b.AutomationName ?? b.Label,
                enabled = b.Enabled,
                kind = b.Action
            }).ToArray();
            return DescribeDialogSurface(
                id: info.Id,
                kind: info.Kind,
                fallbackTitle: info.FallbackTitle,
                message: info.Message,
                surface: info.Surface,
                explicitButtons: explicitButtons,
                stackDepth: host.StackDepth);
        }
        return DescribeDialogSurface(
            id: "channel-dialog",
            kind: "channel-dialog",
            fallbackTitle: NullIfEmpty(AutomationProperties.GetName(activePanel)) ?? "弹出层",
            message: "",
            surface: activePanel,
            explicitButtons: null,
            stackDepth: host.StackDepth);
    }

    private async Task<object> HandleDialogActionAsync(JsonElement? parameters)
    {
        var act = (DebugParams.GetString(parameters, "action") ?? "dismiss").Trim().ToLowerInvariant();
        var btnIndex = DebugParams.GetInt(parameters, "index");
        var btnLabel = DebugParams.GetString(parameters, "label")?.Trim();

        if (shell.ActiveModalHost is not { ActiveContent: { } activePanel } host)
            throw DebugApiException.InvalidState("No matching active dialog for dialog.action.");

        if (activePanel is IDesktopDebugModal modal)
        {
            if (act == "button")
            {
                var btns = modal.DescribeDebugDialog().Buttons;
                if (btnIndex is { } idx && idx >= 0 && idx < btns.Length)
                    act = btns[idx].Action;
                else if (!string.IsNullOrWhiteSpace(btnLabel) &&
                    btns.FirstOrDefault(b => string.Equals(b.Label, btnLabel, StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(b.AutomationName, btnLabel, StringComparison.OrdinalIgnoreCase)) is { Label: not null } matched)
                    act = matched.Action;
            }
            return await modal.HandleDebugActionAsync(act);
        }

        if (act is "cancel" or "dismiss" or "close")
        {
            host.RequestClose();
            return new { dialog = "channel-dialog", action = "dismiss" };
        }

        throw DebugApiException.InvalidArgument($"No matching button for action '{act}' on 'channel-dialog'.");
    }

    private object DescribeDialogSurface(
        string id,
        string kind,
        string fallbackTitle,
        string message,
        FrameworkElement surface,
        object[]? explicitButtons,
        int stackDepth)
    {
        object? bounds = null;
        object? windowCenterOffset = null;
        if (surface.IsLoaded && surface.XamlRoot is not null && shell.Root.XamlRoot is not null && surface.ActualWidth > 0 && surface.ActualHeight > 0)
        {
            try
            {
                var rect = surface.TransformToVisual(shell.Root).TransformBounds(new Rect(0, 0, surface.ActualWidth, surface.ActualHeight));
                bounds = new
                {
                    x = Math.Round(rect.X, 1),
                    y = Math.Round(rect.Y, 1),
                    w = Math.Round(rect.Width, 1),
                    h = Math.Round(rect.Height, 1)
                };
                if (shell.Root.ActualWidth > 0 && shell.Root.ActualHeight > 0)
                {
                    double centerX = rect.X + rect.Width / 2.0;
                    double centerY = rect.Y + rect.Height / 2.0;
                    windowCenterOffset = new
                    {
                        dx = Math.Round(centerX - shell.Root.ActualWidth / 2.0, 1),
                        dy = Math.Round(centerY - shell.Root.ActualHeight / 2.0, 1)
                    };
                }
            }
            catch (ArgumentException) { }
        }

        object[] buttons = explicitButtons ?? [new { index = 0, label = "关闭", automationName = "关闭", enabled = true, kind = "dismiss" }];

        return new
        {
            open = true,
            id,
            kind,
            title = fallbackTitle,
            message,
            visibleTitles = string.IsNullOrEmpty(fallbackTitle) ? Array.Empty<string>() : new[] { fallbackTitle },
            bounds,
            windowCenterOffset,
            stackDepth,
            buttons
        };
    }


    public Task<object> OpenTargetAsync(string target, JsonElement? parameters, bool waitIdle, int timeoutMs, CancellationToken cancellationToken) =>
        OnUiAsync<object>(async () =>
        {
            var started = Stopwatch.GetTimestamp();
            var normalized = target.Trim().ToLowerInvariant();
            DebugLog.Info(DebugCategories.UiNav, "debug.open", "nav.open.start",
                new { target = normalized, @params = parameters });

            if (normalized is "music.player" or "music.player.detail" or "music.queue")
            {
                var musicSession = FindSession("music") ?? throw DebugApiException.NotFound("Music module unavailable.");
                if (!musicSession.Initialized) await shell.Modules.RunRequestAsync(new(musicSession));
                if (!shell.Surfaces.CanPresent(musicSession) &&
                    musicSession.Module.Navigation.FirstOrDefault()?.Route is { Length: > 0 } homeRoute)
                    await shell.Modules.NavigateFromUiAsync(musicSession, homeRoute);
                if (musicSession.Module is IDesktopGlobalSurfaceSource globalSource)
                {
                    if (normalized is "music.player" or "music.player.detail")
                    {
                        bool wantOpen = DebugParams.GetBool(parameters, "expanded") ?? true;
                        if (wantOpen && shell.Surfaces.Queue.IsOpen) await shell.Surfaces.CloseQueueAsync();
                        if (wantOpen && !shell.Surfaces.Detail.IsOpen) await shell.Surfaces.OpenPlayerDetailAsync(musicSession, globalSource);
                        else if (!wantOpen && shell.Surfaces.Detail.IsOpen) await shell.Surfaces.ClosePlayerDetailAsync();
                    }
                    else
                    {
                        bool wantOpen = DebugParams.GetBool(parameters, "open") ?? true;
                        if (wantOpen && !shell.Surfaces.Queue.IsOpen) await shell.Surfaces.OpenQueueAsync(musicSession, globalSource);
                        else if (!wantOpen && shell.Surfaces.Queue.IsOpen) await shell.Surfaces.CloseQueueAsync();
                    }
                }
            }
            else if (normalized == "search")
            {
                await OpenSearchTargetAsync(parameters, cancellationToken);
            }
            else if (FindPageSessionByTarget(normalized) is { } matchedPage)
            {
                await OpenPageTargetAsync(matchedPage, normalized, parameters, cancellationToken);
            }
            else if (normalized is "settings.general" or "settings.general.sync" or "settings.cache" or "settings.media-controls")
            {
                string section = normalized == "settings.cache" ? "cache"
                    : normalized == "settings.media-controls" ? "shortcuts"
                    : normalized == "settings.general.sync" ? "sync"
                    : DebugParams.GetString(parameters, "section") ?? "appearance";
                await OpenSettingsDomainAsync("general", section, cancellationToken);
            }
            else if (normalized.StartsWith("settings.", StringComparison.Ordinal))
            {
                var domain = normalized["settings.".Length..];
                var section = DebugParams.GetString(parameters, "section");
                await OpenSettingsDomainAsync(domain, section, cancellationToken);
            }
            else if (normalized.IndexOf('.') is int dot && dot > 0 &&
                     FindSession(normalized[..dot]) is { } matchedSession)
            {
                await OpenModuleTargetAsync(matchedSession.Module.Id, normalized, parameters, cancellationToken);
            }
            else
            {
                throw DebugApiException.NotFound($"Unknown navigation target: '{target}'.");
            }

            if (waitIdle)
                await WaitConditionOnUiAsync("idle", null, timeoutMs, cancellationToken);

            var state = BuildUiStateOnUi();
            DebugLog.Info(DebugCategories.UiNav, "debug.open", "nav.open.end",
                new { target = normalized, state },
                durationMs: Stopwatch.GetElapsedTime(started).TotalMilliseconds);
            return state;
        }, cancellationToken);

    private async Task OpenSearchTargetAsync(JsonElement? parameters, CancellationToken cancellationToken)
    {
        var searchPage = shell.SearchCoordinator.SearchPage;
        if (searchPage is null)
            throw DebugApiException.NotFound("Search page is not registered.");
        shell.SearchCoordinator.CloseHistory();
        if (shell.Surfaces.Detail.IsOpen) await shell.Surfaces.ClosePlayerDetailAsync();
        if (shell.Surfaces.Queue.IsOpen) await shell.Surfaces.CloseQueueAsync();
        if (shell.Modules.CurrentSession is { IsSettingsOpen: true }) await shell.Modules.GoBackAsync();

        var pageSession = shell.Modules.Pages.Single(p => ReferenceEquals(p.Page, searchPage));
        var query = DebugParams.GetString(parameters, "query");
        var domain = DebugParams.GetString(parameters, "target") ?? DebugParams.GetString(parameters, "domain") ?? "music";
        var tab = DebugParams.GetString(parameters, "tab");

        if (!string.IsNullOrWhiteSpace(query))
        {
            shell.SearchTargetPicker.SelectedValue = domain;
            shell.SearchCoordinator.SetBoxText(query);
            pageSession.SearchDraft = query;
            shell.SearchCoordinator.RecordHistory(query.Trim());
            await shell.Modules.ActivatePageAsync(pageSession, token => searchPage.SubmitAsync(query.Trim(), domain, token));
        }
        else if (!ReferenceEquals(shell.Modules.CurrentPage, pageSession))
        {
            await shell.Modules.ActivatePageAsync(pageSession);
        }
        if (!string.IsNullOrWhiteSpace(tab) && AsAdapter(searchPage) is { } searchAdapter)
            await searchAdapter.TryOpenDebugTargetAsync("search:" + tab, parameters, cancellationToken);
    }

    private ShellPageSession? FindPageSessionByTarget(string target)
    {
        foreach (var page in shell.Modules.Pages)
        {
            if (page.Page is IDesktopSearchPage) continue;
            if (string.Equals(page.Page.Id, target, StringComparison.OrdinalIgnoreCase)) return page;
            if (AsAdapter(page.Page) is { } adapter &&
                adapter.SupportedDebugTargets.Any(t => string.Equals(t, target, StringComparison.OrdinalIgnoreCase)))
                return page;
        }
        return null;
    }

    private async Task OpenPageTargetAsync(ShellPageSession pageSession, string target, JsonElement? parameters, CancellationToken cancellationToken)
    {
        if (shell.Surfaces.Detail.IsOpen) await shell.Surfaces.ClosePlayerDetailAsync();
        if (shell.Surfaces.Queue.IsOpen) await shell.Surfaces.CloseQueueAsync();
        if (shell.Modules.CurrentSession is { IsSettingsOpen: true }) await shell.Modules.GoBackAsync();

        if (!ReferenceEquals(shell.Modules.CurrentPage, pageSession))
            await shell.Modules.ActivatePageAsync(pageSession);

        if (AsAdapter(pageSession.Page) is { } adapter)
        {
            bool handled = await adapter.TryOpenDebugTargetAsync(target, parameters, cancellationToken);
            if (!handled) throw DebugApiException.NotFound($"Unsupported target '{target}' for page '{pageSession.Page.Id}'.");
        }
    }

    private async Task OpenSettingsDomainAsync(string domain, string? section, CancellationToken cancellationToken)
    {
        if (shell.Surfaces.Detail.IsOpen) await shell.Surfaces.ClosePlayerDetailAsync();
        if (shell.Surfaces.Queue.IsOpen) await shell.Surfaces.CloseQueueAsync();
        if (domain is "music" or "film" && string.Equals(section, "cache", StringComparison.OrdinalIgnoreCase))
        {
            domain = "general";
            section = "cache";
        }
        if (domain == "general")
        {
            shell.Modules.EnterGeneralSettings();
            if (!string.IsNullOrWhiteSpace(section) && shell.Modules.GeneralSettingsHost.Content is GeneralSettingsView general)
            {
                if (!general.SelectArea(section))
                    throw DebugApiException.NotFound($"Unknown general settings section: '{section}'.");
            }
            return;
        }

        var targetSession = FindSession(domain)
            ?? throw DebugApiException.NotFound($"Settings domain not found: '{domain}'.");
        await shell.Modules.EnterModuleSettingsAsync(targetSession);
        if (!string.IsNullOrWhiteSpace(section) && AsAdapter(targetSession.Module) is { } adapter)
        {
            bool ok = await adapter.TryOpenDebugSettingsSectionAsync(section, cancellationToken);
            if (!ok) throw DebugApiException.NotFound($"Unknown settings section '{section}' in '{domain}'.");
        }
    }

    private async Task OpenModuleTargetAsync(string moduleId, string target, JsonElement? parameters, CancellationToken cancellationToken)
    {
        var session = FindSession(moduleId) ?? throw DebugApiException.NotFound($"Module not found: '{moduleId}'.");
        if (shell.Surfaces.Detail.IsOpen) await shell.Surfaces.ClosePlayerDetailAsync();
        if (shell.Surfaces.Queue.IsOpen) await shell.Surfaces.CloseQueueAsync();
        await shell.Modules.PrepareModuleTargetAsync(session);
        if (AsAdapter(session.Module) is { } adapter)
        {
            bool handled = await adapter.TryOpenDebugTargetAsync(target, parameters, cancellationToken);
            if (!handled) throw DebugApiException.NotFound($"Unsupported target '{target}' for module '{moduleId}'.");
            shell.Modules.CommitDebugDestination(session);
        }
        else
        {
            throw DebugApiException.NotFound($"Module '{moduleId}' does not expose debug navigation.");
        }
    }

    public Task<object> NavigateBackAsync(CancellationToken cancellationToken) =>
        OnUiAsync<object>(async () =>
        {
            DebugLog.Info(DebugCategories.UiNav, "debug.back", "nav.back");
            await shell.Modules.GoBackAsync();
            return BuildUiStateOnUi();
        }, cancellationToken);

    public Task<object> NavigateForwardAsync(CancellationToken cancellationToken) =>
        OnUiAsync<object>(async () =>
        {
            DebugLog.Info(DebugCategories.UiNav, "debug.forward", "nav.forward");
            await shell.Modules.GoForwardAsync();
            return BuildUiStateOnUi();
        }, cancellationToken);

    public Task<object> RefreshAsync(CancellationToken cancellationToken) =>
        OnUiAsync<object>(async () =>
        {
            DebugLog.Info(DebugCategories.UiNav, "debug.refresh", "nav.refresh");
            if (ResolveForegroundOverlayAdapter(out var overlayTarget) is { } overlayAdapter)
            {
                var overlayHandled = await overlayAdapter.TryHandleDebugOverlayActionAsync(overlayTarget, "refresh", null, cancellationToken);
                if (overlayHandled is not null) return new { refreshed = true, result = overlayHandled, state = BuildUiStateOnUi() };
            }
            if (shell.Modules.CurrentPage is { } page && AsAdapter(page.Page) is { } pageAdapter)
            {
                var pageHandled = await pageAdapter.TryHandleDebugActionAsync("refresh", null, false, cancellationToken);
                if (pageHandled is not null) return new { refreshed = true, result = pageHandled, state = BuildUiStateOnUi() };
            }
            if (shell.Modules.CurrentSession is { } current && !(current.IsSettingsOpen && shell.Modules.IsGeneralSettingsOpen) &&
                AsAdapter(current.Module) is { } adapter)
            {
                var handled = await adapter.TryHandleDebugActionAsync("refresh", null, current.IsSettingsOpen, cancellationToken);
                if (handled is not null) return new { refreshed = true, result = handled, state = BuildUiStateOnUi() };
            }
            if (shell.Modules.CurrentSession is { IsSettingsOpen: false, Current: { } dest } active)
                await shell.Modules.RunRequestAsync(new(active, dest));
            return new { refreshed = true, state = BuildUiStateOnUi() };
        }, cancellationToken);

}


public static class DesktopDebugTabs
{
    public static IReadOnlyList<object> FromRadioButtons(IEnumerable<Microsoft.UI.Xaml.Controls.RadioButton> buttons,
        string? selectedId = null, string group = "settings-section") =>
        buttons.Select((button, index) => (object)new DebugTab(group, index, button.Tag as string ?? "",
            button.Content?.ToString() ?? "", selectedId is null ? button.IsChecked == true :
                string.Equals(button.Tag as string, selectedId, StringComparison.Ordinal), button.IsEnabled)).ToArray();

    public static IReadOnlyList<object> FromDefinitions(IReadOnlyList<(string Id, string Title)> definitions,
        string? selectedId, string group = "tab") =>
        definitions.Select((definition, index) => (object)new DebugTab(group, index, definition.Id,
            definition.Title, string.Equals(definition.Id, selectedId, StringComparison.Ordinal))).ToArray();

    public static string ResolveKey(IReadOnlyList<(string Id, string Title)> definitions,
        JsonElement? parameters, string label = "Tab") =>
        DebugLookup.ResolveTab(definitions, parameters, label, (tab, key) =>
            string.Equals(tab.Id, key, StringComparison.OrdinalIgnoreCase) ||
            string.Equals(tab.Title, key, StringComparison.OrdinalIgnoreCase)).Id;
}

public static class DesktopDebugCatalog
{
    public static DebugSectionItem ProjectCard(int index, string id, string kind, string title,
        string? subtitle, string? badge, string? coverUrl, IReadOnlyList<string>? actions = null, object? meta = null) =>
        new(index, id, kind, title, subtitle, badge, coverUrl, actions, meta);

    public static DebugSection ProjectSection<TItem>(int index, string id, string title, string kind,
        string layout, bool hasMore, IReadOnlyList<TItem> items, ref int remainingBudget,
        Func<TItem, int, object> projectItem)
    {
        var projected = items.Take(Math.Max(0, remainingBudget)).Select(projectItem).ToArray();
        remainingBudget -= projected.Length;
        return new(index, id, title, kind, layout, hasMore, items.Count, projected);
    }

    public static TItem ResolveCard<TItem>(IReadOnlyList<TItem> items, JsonElement? parameters, string label,
        Func<TItem, string> getId, Func<TItem, string> getTitle, bool sectionItemKeys = true)
    {
        bool Matches(TItem item, string key) => string.Equals(getId(item), key, StringComparison.OrdinalIgnoreCase) ||
            string.Equals(getTitle(item), key, StringComparison.OrdinalIgnoreCase);
        return sectionItemKeys ? DebugLookup.ResolveSectionItem(items, parameters, label, Matches) :
            DebugLookup.ResolveListItem(items, parameters, label, Matches);
    }
}
