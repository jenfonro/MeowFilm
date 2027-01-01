using Windows.System;
using System.ComponentModel;
using System.Text.Json;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Automation;
using MeowFilm.Capabilities.Film.Rules;
using MeowFilm.Desktop;
using MeowFilm.Threading;
using System.Collections.ObjectModel;
using Microsoft.UI.Xaml.Controls.Primitives;

namespace MeowFilm.Capabilities;

public partial class FilmSettingsView : UserControl, IDesktopHeaderSource, INotifyPropertyChanged
{
    private readonly FilmRuleService rules;
    private readonly FilmSourceService sources;
    private readonly FilmMetadataService? metadata;
    private readonly PanAccounts panAccounts;
    private readonly FilmPlaybackSettings? businessSettings;
    private readonly FilmPlaybackSettingsView? playbackSettings;
    internal FilmPlaybackSettingsView? DebugPlaybackSettings => playbackSettings;
    private string section = "rules";
    internal string CurrentDebugSection => section;
    private bool initialized;
    private IDisposable? visibility;
    private readonly HashSet<string> materializedSections = [];
    private FilmMetadataSettings? preloadedMetadata;
    private FilmDoubanSettings? preloadedDouban;
    private readonly OwnerDispatcher dispatcher;
    private CancellationTokenSource? popupLifetime;

    internal FilmSettingsView(FilmRuleService rules, FilmSourceService sources, PanAccounts panAccounts,
        FilmPlaybackSettings? business, Func<string?> targetId,
        FilmMetadataService? metadata = null)
    {
        this.rules = rules ?? throw new ArgumentNullException(nameof(rules));
        this.sources = sources ?? throw new ArgumentNullException(nameof(sources));
        this.metadata = metadata;
        businessSettings = business;
        this.panAccounts = panAccounts;
        dispatcher = panAccounts.Dispatcher;
        InitializeComponent();
        EnsureSectionMaterialized("rules");
        if (business is not null)
        {
            DanmakuHost.Content = new FilmPlayerPreferencesView(business.Player);
            playbackSettings = new(business, targetId, dispatcher, "preferences");
            if (BusinessNavigation is not null) BusinessNavigation.Visibility = Visibility.Visible;
        }
        foreach (var editor in RuleEditors)
        {
            editor.ActionRequested += Rule_ActionRequested;
            editor.DraftChanged += (_, _) => InvalidateRuleResults();
        }
        initialized = true;
    }

    private void EnsureSectionMaterialized(string key)
    {
        if (!materializedSections.Add(key)) return;
        switch (key)
        {
            case "cats":
                FindName("CatsPage");
                if (CatsList is not null)
                {
                    CatNameBox.Style = CatUrlBox.Style = (Style)DesktopVisual.Resource(this, "Settings.TextBox");
                    CatTypeBox.Style = (Style)DesktopVisual.Resource(this, "MeowFilm.SettingsComboBox");
                    CatTypeBox.HorizontalAlignment = HorizontalAlignment.Stretch;
                    CatFileButton.Style = (Style)DesktopVisual.Resource(this, "Settings.Button");
                    ConfigureCatsList();
                    if (sourcesLoaded) SynchronizeSources();
                }
                break;
            case "videos":
                FindName("VideosPage");
                if (VideosList is not null)
                {
                    ConfigureVideosList();
                    if (sourcesLoaded) SynchronizeSources();
                }
                break;
            case "metadata":
                FindName("MetadataPage");
                if (preloadedMetadata is not null && preloadedDouban is not null)
                {
                    ReplaceMetadata(preloadedMetadata); ReplaceDouban(preloadedDouban);
                    metadataLoaded = true; MetadataStateChanged();
                    preloadedMetadata = null; preloadedDouban = null;
                }
                break;
            case "pan": FindName("PanPage"); if (PanPage is not null) PanPage.DataContext = panAccounts; break;
            case "pan-routing": FindName("PanInterceptionPage"); break;
            case "preferences": FindName("BusinessPage"); if (BusinessPage is not null) BusinessPage.Content = playbackSettings; break;
        }
    }

    public DesktopHeaderContribution Header => new("设置", SearchVisible: false, SearchEnabled: false);
    public event EventHandler? HeaderChanged { add { } remove { } }
    public event PropertyChangedEventHandler? PropertyChanged;
    private bool Active => initialized && IsLoaded && DesktopVisual.IsVisible(this);
    private void Changed([CallerMemberName] string? name = null) => PropertyChanged?.Invoke(this, new(name));
    private void Notify(string message) => NoticeOutlet.Post(this, message);

    private async Task ActivateCurrentGuardedAsync()
    {
        try { await ActivateCurrentAsync(); }
        catch (OperationCanceledException) { }
        catch (ObjectDisposedException) { }
    }

    internal async Task RefreshAfterExternalImportAsync()
    {
        // BUG-03: always hop onto the UI DispatcherQueue before touching FrameworkElement.IsLoaded / UI controls.
        if (!dispatcher.HasThreadAccess)
        {
            if (dispatcher.IsClosing) return;
            await dispatcher.EnqueueAsync(() => RefreshAfterExternalImportAsync()).ConfigureAwait(false);
            return;
        }
        rulesLoaded = false;
        metadataLoaded = false;
        sourcesLoaded = false;
        panInterception = null;
        playbackSettings?.InvalidateCache();
        if (Active)
        {
            if (section == "pan") await panAccounts.ReloadAsync();
            else await ActivateCurrentGuardedAsync();
        }
    }

    private void View_Loaded(object sender, RoutedEventArgs e)
    {
        if (visibility is not null) return;
        sources.Changed += Sources_Changed;
        visibility = DesktopVisual.ObserveVisibility(this, visible =>
        {
            if (visible) _ = ActivateCurrentGuardedAsync();
        });
    }

    private void View_Unloaded(object sender, RoutedEventArgs e)
    {
        if (IsLoaded) return;
        visibility?.Dispose(); visibility = null;
        sources.Changed -= Sources_Changed;
        Deactivate();
    }

    private void Deactivate()
    {
        playbackSettings?.Deactivate();
        ClosePopup();
    }
    internal Task PreparePlaybackSettingsShutdownAsync() => Task.WhenAll(
        playbackSettings?.PrepareShutdownAsync() ?? Task.CompletedTask,
        panAccounts.PrepareShutdownAsync());

    internal void HydratePreloaded()
    {
        if (rules.TryGetSavedSnapshot() is { } savedRules) { ReplaceRules(savedRules); rulesLoaded = true; RulesStateChanged(); }
        if (metadata?.Settings is { } tmdb && metadata.DoubanSettings is { } douban)
        { preloadedMetadata = tmdb; preloadedDouban = douban; }
        if (sources.IsLoaded) { sourcesLoaded = true; }
        if (sources.CachedPanInterception is { } panMap) ReplacePanInterception(panMap);
        playbackSettings?.HydrateLocalPreferences();
    }

    private async Task ActivateCurrentAsync()
    {
        if (!Active) return;
        EnsureSectionMaterialized(section);
        if (section == "danmaku") return;
        if (section == "pan-routing") { if (panInterception is null && !SourcesBusy && !SourcesFailed) await LoadPanInterceptionAsync(); }
        else if (section == "rules")
        {
            var rulesLoad = (!RulesLoaded || rulesReloadPending) && !RulesBusy && !RulesFailed
                ? LoadRulesAsync() : Task.CompletedTask;
            await Task.WhenAll(rulesLoad, PresentSiteCleanAsync());
        }
        else if (section == "metadata")
        {
            if (!MetadataLoaded && !MetadataBusy && !MetadataFailed) await LoadMetadataAsync();
        }
        else if (section is not ("cats" or "videos" or "pan"))
        {
            await PresentPlaybackSettingsAsync("preferences");
        }
        else if (!SourcesBusy && !SourcesFailed)
        {
            if (!SourcesLoaded)
                await LoadSourcesAsync();
            else SynchronizeSources();
        }
    }
    private async Task PresentPlaybackSettingsAsync(string area)
    {
        if (playbackSettings is null) return;
        await playbackSettings.ShowAsync(area);
    }

    private void ApplySectionVisibility(string key)
    {
        EnsureSectionMaterialized(key);
        RulesPage.Visibility = key == "rules" ? Visibility.Visible : Visibility.Collapsed;
        if (CatsPage is not null) CatsPage.Visibility = key == "cats" ? Visibility.Visible : Visibility.Collapsed;
        if (VideosPage is not null) VideosPage.Visibility = key == "videos" ? Visibility.Visible : Visibility.Collapsed;
        if (MetadataPage is not null) MetadataPage.Visibility = key == "metadata" ? Visibility.Visible : Visibility.Collapsed;
        if (PanPage is not null) PanPage.Visibility = key == "pan" ? Visibility.Visible : Visibility.Collapsed;
        if (PanInterceptionPage is not null) PanInterceptionPage.Visibility = key == "pan-routing" ? Visibility.Visible : Visibility.Collapsed;
        DanmakuPage.Visibility = key == "danmaku" ? Visibility.Visible : Visibility.Collapsed;
        if (BusinessPage is not null) BusinessPage.Visibility = key is "danmaku" or "rules" or "cats" or "videos" or "metadata" or "pan" or "pan-routing"
            ? Visibility.Collapsed : Visibility.Visible;
    }

    private async void Section_Checked(object sender, RoutedEventArgs e)
    {
        if (!initialized || sender is not RadioButton { Tag: string key } anchor || key == section) return;
        Deactivate();
        section = key;
        ApplySectionVisibility(key);
        anchor.Focus(FocusState.Programmatic); anchor.StartBringIntoView();
        await ActivateCurrentGuardedAsync();
    }

    internal async Task<bool> SelectDebugSectionAsync(string key)
    {
        var normalized = key.Trim().ToLowerInvariant() switch
        {
            "rules" or "search-rules" or "matching" => "rules",
            "cats" => "cats",
            "videos" => "videos",
            "metadata" or "datasources" => "metadata",
            "pan" => "pan",
            "pan-routing" or "paninterception" => "pan-routing",
            "preferences" or "player" => "preferences",
            "danmaku" => "danmaku",
            _ => ""
        };
        if (normalized.Length == 0) return false;
        if (normalized == "metadata" && !HasMetadataSettings) return false;
        var radio = SettingsNavigation.Children.OfType<RadioButton>()
            .FirstOrDefault(r => string.Equals(r.Tag as string, normalized, StringComparison.OrdinalIgnoreCase));
        if (radio is null) return false;
        Deactivate();
        section = normalized;
        radio.IsChecked = true;
        ApplySectionVisibility(normalized);
        if (normalized == "pan") await panAccounts.ActivateAsync();
        await ActivateCurrentAsync();
        return true;
    }

    internal async Task<bool> TryDebugSetPanInterceptionAsync(string provider, bool enabled, CancellationToken cancellationToken)
    {
        var p = provider.Trim().ToLowerInvariant();
        if (p is not ("baidu" or "quark" or "uc" or "tianyi" or "yidong")) return false;
        var saved = await sources.SavePanInterceptionAsync(p, enabled, cancellationToken);
        ReplacePanInterception(saved);
        return true;
    }

    internal PanAccounts DebugPanAccounts => panAccounts;

    internal void SyncDebugSources()
    {
        sourcesLoaded = true;
        if (Active) SynchronizeSources();
    }

    internal void SyncDebugMetadata(FilmMetadataSettings value)
    {
        if (Active && metadataLoaded) ReplaceMetadata(value);
    }

    internal void SyncDebugDouban(FilmDoubanSettings value)
    {
        if (Active && metadataLoaded) ReplaceDouban(value);
    }

    internal async Task<object> DebugPanAccountLoginAsync(string? platform, bool close, string? mode, CancellationToken cancellationToken)
    {
        if (section != "pan") await SelectDebugSectionAsync("pan");
        await panAccounts.ActivateAsync();
        EnsureSectionMaterialized("pan");
        return PanPage is null ? throw new InvalidOperationException("Pan settings are unavailable") : await PanPage.DebugAccountLoginAsync(platform, close, mode, cancellationToken);
    }

    internal async Task<object> DebugPanAccountLogoutAsync(string? platform, bool close, bool confirm, CancellationToken cancellationToken)
    {
        if (section != "pan") await SelectDebugSectionAsync("pan");
        await panAccounts.ActivateAsync();
        EnsureSectionMaterialized("pan");
        return PanPage is null ? throw new InvalidOperationException("Pan settings are unavailable") : await PanPage.DebugAccountLogoutAsync(platform, close, confirm, cancellationToken);
    }

    private RadioButton[] VisibleSectionAnchors() => SettingsNavigation.Children.OfType<RadioButton>()
        .Where(r => r.Visibility == Visibility.Visible)
        .ToArray();

    internal IReadOnlyList<string> GetDebugTabIds() => VisibleSectionAnchors()
        .Select(r => r.Tag as string ?? "")
        .ToArray();

    internal IReadOnlyList<object> DescribeDebugTabs() => DesktopDebugTabs.FromRadioButtons(VisibleSectionAnchors(), section);

    internal object BuildDebugSnapshot() => new
    {
        domain = "film",
        defaultRate = businessSettings?.Player.DefaultRate, danmaku = businessSettings?.Player.Current,
        historyFastStart = businessSettings?.CachedPreferences?.HistoryFastStart ?? false,
        section,
        tabs = DescribeDebugTabs(),
        rulesLoaded = RulesLoaded,
        rulesBusy = RulesBusy,
        rulesFailed = RulesFailed,
        rules = DebugDescribeRules(),
        sourcesBusy = SourcesBusy,
        sourcesFailed = SourcesFailed,
        catsCount = sources.Cats.Count,
        videosCount = sources.Videos.Count,
        cats = sources.Cats.Select(c => new
        {
            installationId = c.InstallationId,
            name = c.Name,
            sourceType = c.SourceType,
            enabled = c.Enabled,
            state = c.State,
            generation = c.Generation,
            error = c.Error,
            sitesCount = c.Sites.Count
        }).ToArray(),
        hasMetadataSettings = HasMetadataSettings,
        metadataLoaded = MetadataLoaded,
        panLoginOpen = panAccounts.LoginOpen,
        panAccounts = panAccounts.Rows.Select(r => new
        {
            provider = r.Provider,
            name = r.Name,
            status = r.Status,
            statusText = r.StatusText,
            canLogin = r.CanLogin,
            loginTitle = r.LoginText,
            canRefresh = r.CanRefresh,
            canLogout = r.CanLogout
        }).ToArray(),
        panInterception = new
        {
            baidu = PanRoutes.Single(route => route.Id == "baidu").Enabled,
            quark = PanRoutes.Single(route => route.Id == "quark").Enabled,
            uc = PanRoutes.Single(route => route.Id == "uc").Enabled,
            tianyi = PanRoutes.Single(route => route.Id == "tianyi").Enabled,
            yidong = PanRoutes.Single(route => route.Id == "yidong").Enabled
        },
        playbackSettings = section == "preferences" ? playbackSettings?.BuildDebugSnapshot() : null
    };

    internal async Task<object?> TryDebugPlaybackSettingsActionAsync(string command, JsonElement? parameters, CancellationToken token)
    {
        if (section != "preferences") await SelectDebugSectionAsync("preferences");
        return playbackSettings is null ? null : await playbackSettings.TryDebugPlaybackSettingsActionAsync(command, parameters, token);
    }

    private void Section_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (sender is RadioButton current && NavigateSection(current, e.Key)) e.Handled = true;
    }
    internal bool NavigateSection(RadioButton current, VirtualKey key)
    {
        if (key is not (VirtualKey.Home or VirtualKey.End or VirtualKey.Left or VirtualKey.Right)) return false;
        var anchors = SettingsNavigation.Children.OfType<RadioButton>()
            .Where(anchor => DesktopVisual.IsVisible(anchor)).ToArray();
        int index = Array.IndexOf(anchors, current);
        if (index < 0) return false;
        int next = key switch { VirtualKey.Home => 0, VirtualKey.End => anchors.Length - 1,
            VirtualKey.Left => (index + anchors.Length - 1) % anchors.Length, _ => (index + 1) % anchors.Length };
        anchors[next].IsChecked = true; anchors[next].Focus(FocusState.Programmatic); anchors[next].StartBringIntoView();
        return true;
    }

    private readonly TextBox CatNameBox = new();
    private readonly TextBox CatUrlBox = new();
    private readonly ComboBox CatTypeBox = new() { SelectedValuePath = "Tag" };
    private readonly Button CatFileButton = new() { Content = "选择文件" };
    private readonly StackPanel CatUrlField = new();
    private readonly StackPanel CatFileField = new();
    private string? catFilePath, originalCatType;
    private string CatInputType => CatTypeBox.SelectedValue as string ?? "network";

    private async void OpenPopup(FrameworkElement anchor, string title, string message, string? accept = null,
        Func<Task>? execute = null, bool edit = false, FilmCatSource? cat = null, string? importType = null)
    {
        if (!Active || popupLifetime is not null) return;
        using var lifetime = new CancellationTokenSource();
        popupLifetime = lifetime;
        StackPanel? fields = null;
        if (edit)
        {
            CatNameBox.Text = cat?.Name ?? "";
            CatUrlBox.Text = cat?.SourceUrl ?? "";
            catFilePath = null;
            originalCatType = cat?.SourceType;
            CatFileButton.Content = cat?.LocalPath is { Length: > 0 } path ? System.IO.Path.GetFileName(path) : "选择文件";
            CatTypeBox.Items.Clear();
            CatTypeBox.Items.Add(new ComboBoxItem { Content = "本地源", Tag = "local" });
            CatTypeBox.Items.Add(new ComboBoxItem { Content = "网络源", Tag = "network" });
            CatTypeBox.SelectedValue = importType ?? cat?.SourceType ?? "network";
            CatTypeBox.Visibility = cat is null ? Visibility.Collapsed : Visibility.Visible;
            CatTypeBox.SelectionChanged += CatType_Changed;
            CatFileButton.Click += CatFile_Click;
            CatUrlField.Children.Add(new TextBlock { Text = "地址" }); CatUrlBox.SetValue(AutomationProperties.NameProperty, "地址"); CatUrlField.Children.Add(CatUrlBox);
            CatFileField.Children.Add(new TextBlock { Text = "文件", Margin = new(0, 0, 0, 8) });
            CatFileField.Children.Add(CatFileButton);
            fields = new StackPanel { Spacing = 12 };
            fields.Children.Add(new TextBlock { Text = "名称" }); CatNameBox.SetValue(AutomationProperties.NameProperty, "名称"); fields.Children.Add(CatNameBox);
            if (cat is not null) { fields.Children.Add(new TextBlock { Text = "类型" }); CatTypeBox.SetValue(AutomationProperties.NameProperty, "类型"); fields.Children.Add(CatTypeBox); }
            fields.Children.Add(CatUrlField); fields.Children.Add(CatFileField);
            UpdateCatInput();
        }
        var request = new DesktopDialogRequest
        {
            Title = title, Message = message.Length == 0 ? null : message, Content = fields,
            PrimaryButtonText = accept, CloseButtonText = accept is null ? "关闭" : "取消", MinWidth = 320, MaxWidth = 420,
            DefaultButton = DesktopDialogDefaultButton.Close,
            OnPrimaryAsync = execute is null ? null : async () =>
            {
                if (!Active || !ReferenceEquals(popupLifetime, lifetime)) return false;
                if (edit && (string.IsNullOrWhiteSpace(CatNameBox.Text) ||
                    CatInputType == "local" && catFilePath is null && originalCatType != "local" ||
                    CatInputType == "network" && string.IsNullOrWhiteSpace(CatUrlBox.Text)))
                { Notify("请填写猫源名称与来源"); return false; }
                try { await execute(); return true; }
                catch (Exception error)
                {
                    if (!FilmPlaybackError.IsCancelled(error))
                        Notify(FilmPlaybackError.Message(error, "操作失败"));
                    return false;
                }
            }
        };
        try { await DesktopModalHost.ShowDialogAsync(this, request, lifetime.Token); }
        catch (OperationCanceledException) { }
        finally
        {
            if (ReferenceEquals(popupLifetime, lifetime)) { popupLifetime = null; }
            CatTypeBox.SelectionChanged -= CatType_Changed;
            CatFileButton.Click -= CatFile_Click;
            fields?.Children.Clear(); CatUrlField.Children.Clear(); CatFileField.Children.Clear();
        }
    }
    private void CatType_Changed(object sender, SelectionChangedEventArgs e) => UpdateCatInput();
    private void UpdateCatInput()
    {
        bool local = CatInputType == "local";
        CatUrlField.Visibility = local ? Visibility.Collapsed : Visibility.Visible;
        CatFileField.Visibility = local ? Visibility.Visible : Visibility.Collapsed;
    }
    private async void CatFile_Click(object sender, RoutedEventArgs e)
    {
        var current = popupLifetime;
        if (!Active || current is null) return;
        try
        {
            string? path = await CapabilityFilePicker.OpenAsync(this, "选择猫源文件", ".js");
            if (path is not null && Active && ReferenceEquals(popupLifetime, current)) SelectCatFile(path);
        }
        catch (Exception) { if (Active) Notify("选择文件失败"); }
    }
    internal void SelectCatFile(string path)
    {
        catFilePath = path;
        CatFileButton.Content = System.IO.Path.GetFileName(path);
        if (string.IsNullOrWhiteSpace(CatNameBox.Text)) CatNameBox.Text = System.IO.Path.GetFileNameWithoutExtension(path);
    }
    private void ClosePopup() => popupLifetime?.Cancel();


    private FilmSettingsRuleEditor[]? ruleEditors;
    private bool rulesLoaded, rulesBusy, rulesFailed, replacingRules, rulesReloadPending;
    public bool RulesLoaded => rulesLoaded;
    public bool RulesBusy => rulesBusy;
    public bool RulesIdle => !rulesBusy;
    public bool RulesFailed => rulesFailed;
    public bool CanEditRules => rulesLoaded && !rulesBusy;
    private FilmSettingsRuleEditor[] RuleEditors => ruleEditors ??= [EpisodeCleanEditor, EpisodeEditor, MovieEditor, SearchEditor, SeasonEditor];

    private void RulesStateChanged()
    {
        foreach (string name in new[] { nameof(RulesLoaded), nameof(RulesBusy), nameof(RulesIdle),
            nameof(RulesFailed), nameof(CanEditRules) }) Changed(name);
    }

    private Task LoadRulesAsync() => RunRulesAsync(async token =>
    {
        await rules.InitializeAsync(token);
        var snapshot = rules.GetSavedSnapshot();
        return () => { ReplaceRules(snapshot); rulesLoaded = true; rulesReloadPending = false; };
    });

    private async Task RunRulesAsync(Func<CancellationToken, Task<Action>> work, string? success = null,
        bool changesSavedRules = false)
    {
        if (!Active || RulesBusy) return;
        using var operation = new CancellationTokenSource();
        rulesBusy = true; rulesFailed = false;
        RulesStateChanged();
        try
        {
            var publish = await work(operation.Token);
            if (!operation.IsCancellationRequested || changesSavedRules)
            {
                publish();
                if (Active && success is not null) Notify(success);
            }
            else if (changesSavedRules) rulesReloadPending = true;
        }
        catch (OperationCanceledException) when (operation.IsCancellationRequested)
        {
            if (Active) rulesFailed = !rulesLoaded;
        }
        catch (Exception error)
        {
            if (Active)
            {
                rulesFailed = !rulesLoaded;
                if (!FilmPlaybackError.IsCancelled(error))
                    Notify(FilmPlaybackError.Message(error, "规则操作失败"));
            }
        }
        finally
        {
            rulesBusy = false;
            RulesStateChanged();
        }
    }

    private FilmRuleSet ReadDraft() => new()
    {
        EpisodeCleanRegexRules = EpisodeCleanEditor.Rows.Select(row => row.Pattern).ToArray(),
        EpisodeRules = EpisodeEditor.Rows.Select(Match).ToArray(),
        MovieRules = MovieEditor.Rows.Select(Match).ToArray(),
        AggregateRegexRules = SearchEditor.Rows.Select(row => row.Pattern).ToArray(),
        SeasonRules = SeasonEditor.Rows.Select(Match).ToArray()
    };
    private static FilmMatchRule Match(FilmSettingsRuleRow row) => new(row.Pattern, row.Replace, row.Flags);

    internal object DebugDescribeRules() => new
    {
        loaded = RulesLoaded,
        busy = RulesBusy,
        episodeClean = EpisodeCleanEditor.Rows.Select(r => r.Pattern).ToArray(),
        episode = EpisodeEditor.Rows.Select(r => new { pattern = r.Pattern, replace = r.Replace, flags = r.Flags }).ToArray(),
        movie = MovieEditor.Rows.Select(r => new { pattern = r.Pattern, replace = r.Replace, flags = r.Flags }).ToArray(),
        search = SearchEditor.Rows.Select(r => r.Pattern).ToArray(),
        season = SeasonEditor.Rows.Select(r => new { pattern = r.Pattern, replace = r.Replace, flags = r.Flags }).ToArray()
    };

    internal void DebugFocusRuleGroup(string groupTag)
    {
        var editor = RuleEditors.FirstOrDefault(e => string.Equals(e.Tag as string, groupTag, StringComparison.OrdinalIgnoreCase))
            ?? throw new ArgumentException($"Unknown rule group '{groupTag}'.", nameof(groupTag));
        editor.StartBringIntoView(new BringIntoViewOptions { VerticalAlignmentRatio = 0.15, AnimationDesired = false });
        UpdateLayout();
    }

    internal async Task<FilmRuleSet> DebugAddRuleAsync(string groupTag, string pattern, string replace, string flags,
        CancellationToken cancellationToken)
    {
        await rules.InitializeAsync(cancellationToken);
        if (!rulesLoaded)
        {
            ReplaceRules(rules.GetSavedSnapshot());
            rulesLoaded = true;
        }
        var editor = RuleEditors.FirstOrDefault(e => string.Equals(e.Tag as string, groupTag, StringComparison.OrdinalIgnoreCase))
            ?? throw new ArgumentException($"Unknown rule group '{groupTag}'.", nameof(groupTag));
        var next = FilmRuleEditorLogic.ApplyGroupEdit(ReadDraft(), editor.Tag as string ?? groupTag,
            FilmSettingsRuleAction.Add, -1, editor.HasReplacement, pattern, replace, flags);
        var saved = await rules.SaveAsync(next, cancellationToken);
        ReplaceRules(saved);
        editor.StartBringIntoView(new BringIntoViewOptions { VerticalAlignmentRatio = 0.15, AnimationDesired = false });
        UpdateLayout();
        return saved;
    }

    internal async Task<FilmRuleSet> DebugRestoreRulesAsync(FilmRuleSection target, CancellationToken cancellationToken)
    {
        await rules.InitializeAsync(cancellationToken);
        if (!rulesLoaded)
        {
            ReplaceRules(rules.GetSavedSnapshot());
            rulesLoaded = true;
        }
        var saved = await rules.RestoreDefaultsAsync(target, ReadDraft(), cancellationToken);
        ReplaceRules(saved);
        return saved;
    }

    private void ReplaceRules(FilmRuleSet snapshot)
    {
        replacingRules = true;
        try
        {
            SetRows(EpisodeCleanEditor, snapshot.EpisodeCleanRegexRules.Select(pattern => new FilmMatchRule(pattern)));
            SetRows(EpisodeEditor, snapshot.EpisodeRules);
            SetRows(MovieEditor, snapshot.MovieRules);
            SetRows(SearchEditor, snapshot.AggregateRegexRules.Select(pattern => new FilmMatchRule(pattern)));
            SetRows(SeasonEditor, snapshot.SeasonRules);
        }
        finally { replacingRules = false; }
        InvalidateRuleResults();
    }

    private static void SetRows(FilmSettingsRuleEditor editor, IEnumerable<FilmMatchRule> values)
    {
        var list = values as IList<FilmMatchRule> ?? values.ToList();
        for (int index = 0; index < list.Count; index++)
        {
            var value = list[index];
            if (index < editor.Rows.Count)
                editor.Rows[index].Update(index + 1, value.Pattern, value.Replace, value.Flags);
            else
                editor.Rows.Add(new(editor.Title, index + 1, value.Pattern, value.Replace, value.Flags, editor.HasReplacement));
        }
        while (editor.Rows.Count > list.Count)
            editor.Rows.RemoveAt(editor.Rows.Count - 1);
    }

    private async void Rule_ActionRequested(object? sender, FilmSettingsRuleActionEventArgs e)
    {
        if (!Active || !CanEditRules || sender is not FilmSettingsRuleEditor editor) return;
        if (e.Action == FilmSettingsRuleAction.Restore) { RestoreRules(editor, e.Anchor); return; }
        if (e.Action == FilmSettingsRuleAction.Test) { await TestRulesAsync(editor); return; }
        if (e.Action != FilmSettingsRuleAction.Add && (e.Row is null || !editor.Rows.Contains(e.Row))) return;
        if (e.Action == FilmSettingsRuleAction.Delete)
        {
            OpenPopup(e.Anchor, "删除规则", $"删除“{editor.Title}”的这条规则？", "删除", () =>
            {
                if (!editor.Rows.Contains(e.Row!) || !CanEditRules) return Task.CompletedTask;
                return SaveRuleChangeAsync(editor, e.Action, e.Row);
            });
        }
        else await SaveRuleChangeAsync(editor, e.Action, e.Row);
    }

    private Task SaveRuleChangeAsync(FilmSettingsRuleEditor editor, FilmSettingsRuleAction action, FilmSettingsRuleRow? row)
    {
        var draft = ReadDraft();
        string pattern = editor.NewPatternText, replace = editor.NewReplaceText, flags = editor.NewFlagsText;
        string groupTag = editor.Tag as string ?? "";
        bool hasReplacement = editor.HasReplacement;
        int index = row is null ? -1 : editor.Rows.IndexOf(row);
        return RunRulesAsync(async token =>
        {
            var next = FilmRuleEditorLogic.ApplyGroupEdit(draft, groupTag, action, index, hasReplacement, pattern, replace, flags);
            var saved = await rules.SaveAsync(next, token);
            return () =>
            {
                ReplaceRules(saved);
                if (action == FilmSettingsRuleAction.Add) editor.ClearNewRule();
            };
        }, "规则已保存", changesSavedRules: true);
    }

    private void RestoreRules(FilmSettingsRuleEditor editor, Button anchor)
    {
        if (!CanEditRules || !Enum.TryParse<FilmRuleSection>(editor.Section, out var target)) return;
        OpenPopup(anchor, "恢复默认规则", $"恢复“{FilmRuleEditorLogic.SectionTitle(target)}”的默认规则？", "恢复", () =>
        {
            var draft = ReadDraft();
            return RunRulesAsync(async token =>
            {
                var saved = await rules.RestoreDefaultsAsync(target, draft, token);
                return () => ReplaceRules(saved);
            }, "默认规则已恢复", changesSavedRules: true);
        });
    }

    private async Task TestRulesAsync(FilmSettingsRuleEditor editor)
    {
        if (!CanEditRules || !Enum.TryParse<FilmRuleSection>(editor.Section, out var target)) return;
        var request = new FilmRuleRequest(target, editor.InputText, editor.QueryText);
        var draft = ReadDraft();
        await RunRulesAsync(async token =>
        {
            var result = await rules.ProcessAsync(request, draft, token);
            return () => ShowRuleResult(result);
        });
    }

    private void ShowRuleResult(FilmRuleResult result)
    {
        var lines = result.Section switch
        {
            FilmRuleSection.Episode => EpisodeEditor.Results,
            FilmRuleSection.Movie => MovieEditor.Results,
            FilmRuleSection.Season => SeasonEditor.Results,
            _ => SearchEditor.Results
        };
        lines.Clear();
        foreach (var line in FilmRuleEditorLogic.BuildResultLines(result)) lines.Add(line);
        var editor = result.Section switch { FilmRuleSection.Episode => EpisodeCleanEditor, FilmRuleSection.Search => SearchEditor, _ => null };
        if (editor is not null)
            for (int i = 0; i < editor.Rows.Count; i++)
                editor.Rows[i].Preview = i < result.Previews.Count ? $"净化后：{result.Previews[i]}" : "";
    }

    private void InvalidateRuleResults()
    {
        if (!initialized || replacingRules) return;
        foreach (var group in RuleEditors) group.Results.Clear();
        foreach (var editor in RuleEditors)
            foreach (var row in editor.Rows) row.Preview = "";
    }
    private async void RulesRetry_Click(object sender, RoutedEventArgs e) => await LoadRulesAsync();

}

public sealed class FilmPanRoute(string id, string title) : INotifyPropertyChanged
{
    public string Id { get; } = id;
    public string Title { get; } = title;
    public string AccessibleName => Title + "内置接管";
    public bool Enabled { get; private set; }
    public event PropertyChangedEventHandler? PropertyChanged;
    internal void SetEnabled(bool value)
    {
        if (Enabled == value) return;
        Enabled = value; PropertyChanged?.Invoke(this, new(nameof(Enabled)));
    }
}
