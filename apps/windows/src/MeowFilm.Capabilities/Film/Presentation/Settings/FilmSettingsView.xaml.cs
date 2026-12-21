using Windows.System;
using System.ComponentModel;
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
    private readonly FilmPlaybackSettingsView? siteCleanSettings;
    private readonly FilmPlaybackSettingsView? playbackSettings;
    private string section = "rules";
    internal string CurrentDebugSection => section;
    private bool initialized;
    private IDisposable? visibility;
    private readonly OwnerDispatcher dispatcher;
    private CancellationTokenSource? popupLifetime;

    internal FilmSettingsView(FilmRuleService rules, FilmSourceService sources, PanAccounts panAccounts,
        FilmPlaybackSettings? business, Func<string?> targetId,
        FilmMetadataService? metadata = null)
    {
        this.rules = rules ?? throw new ArgumentNullException(nameof(rules));
        this.sources = sources ?? throw new ArgumentNullException(nameof(sources));
        this.metadata = metadata;
        this.panAccounts = panAccounts;
        dispatcher = panAccounts.Dispatcher;
        InitializeComponent();
        PanPage.DataContext = panAccounts;
        CatNameBox.Style = CatUrlBox.Style = (Style)DesktopVisual.Resource(this, "Settings.TextBox");
        CatTypeBox.Style = (Style)DesktopVisual.Resource(this, "MeowFilm.SettingsComboBox");
        CatTypeBox.HorizontalAlignment = HorizontalAlignment.Stretch;
        CatFileButton.Style = (Style)DesktopVisual.Resource(this, "Settings.Button");
        if (business is not null)
        {
            siteCleanSettings = new(business, targetId, dispatcher, "clean");
            SiteCleanHost.Content = siteCleanSettings;
            playbackSettings = new(business, targetId, dispatcher, "preferences");
            BusinessPage.Content = playbackSettings;
            BusinessNavigation.Visibility = Visibility.Visible;
        }
        foreach (var editor in RuleEditors)
        {
            editor.ActionRequested += Rule_ActionRequested;
            editor.DraftChanged += (_, _) => InvalidateRuleResults();
        }
        ConfigureSourceLists();
        initialized = true;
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
        rulesLoaded = false;
        metadataLoaded = false;
        sourcesLoaded = false;
        panInterception = null;
        playbackSettings?.InvalidateCache();
        siteCleanSettings?.InvalidateCache();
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
        siteCleanSettings?.Deactivate();
        playbackSettings?.Deactivate();
        ClosePopup();
    }
    internal Task PreparePlaybackSettingsShutdownAsync() => Task.WhenAll(
        siteCleanSettings?.PrepareShutdownAsync() ?? Task.CompletedTask,
        playbackSettings?.PrepareShutdownAsync() ?? Task.CompletedTask,
        panAccounts.PrepareShutdownAsync());

    internal void HydratePreloaded()
    {
        if (rules.TryGetSavedSnapshot() is { } savedRules) { ReplaceRules(savedRules); rulesLoaded = true; RulesStateChanged(); }
        if (metadata?.Settings is { } tmdb && metadata.DoubanSettings is { } douban) { ReplaceMetadata(tmdb); ReplaceDouban(douban); metadataLoaded = true; MetadataStateChanged(); }
        if (sources.IsLoaded) { sourcesLoaded = true; SynchronizeSources(); }
        if (sources.CachedPanInterception is { } panMap) ReplacePanInterception(panMap);
        playbackSettings?.HydrateLocalPreferences(); siteCleanSettings?.HydrateLocalPreferences();
    }

    private async Task ActivateCurrentAsync()
    {
        if (!Active) return;
        if (section == "pan-routing") { if (panInterception is null && !SourcesBusy && !SourcesFailed) await LoadPanInterceptionAsync(); }
        else if (section == "rules")
        {
            var rulesLoad = (!RulesLoaded || rulesReloadPending) && !RulesBusy && !RulesFailed
                ? LoadRulesAsync() : Task.CompletedTask;
            await Task.WhenAll(rulesLoad, PresentPlaybackSettingsAsync("clean"));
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
        var view = area == "clean" ? siteCleanSettings : playbackSettings;
        if (view is null) return;
        await view.ShowAsync(area);
    }

    private void ApplySectionVisibility(string key)
    {
        RulesPage.Visibility = key == "rules" ? Visibility.Visible : Visibility.Collapsed;
        CatsPage.Visibility = key == "cats" ? Visibility.Visible : Visibility.Collapsed;
        VideosPage.Visibility = key == "videos" ? Visibility.Visible : Visibility.Collapsed;
        MetadataPage.Visibility = key == "metadata" ? Visibility.Visible : Visibility.Collapsed;
        PanPage.Visibility = key == "pan" ? Visibility.Visible : Visibility.Collapsed;
        PanInterceptionPage.Visibility = key == "pan-routing" ? Visibility.Visible : Visibility.Collapsed;
        BusinessPage.Visibility = key is "rules" or "cats" or "videos" or "metadata" or "pan" or "pan-routing"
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
            _ => ""
        };
        if (normalized.Length == 0) return false;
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
        return await PanPage.DebugAccountLoginAsync(platform, close, mode, cancellationToken);
    }

    internal async Task<object> DebugPanAccountLogoutAsync(string? platform, bool close, bool confirm, CancellationToken cancellationToken)
    {
        if (section != "pan") await SelectDebugSectionAsync("pan");
        await panAccounts.ActivateAsync();
        return await PanPage.DebugAccountLogoutAsync(platform, close, confirm, cancellationToken);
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
        }
    };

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
                catch (Exception error) { Notify("操作失败：" + error.Message); return false; }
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

    private FilmDoubanSettings? savedDouban;
    private bool metadataLoaded, metadataBusy, metadataFailed;
    private string? metadataProvider;
    public bool HasMetadataSettings => metadata is not null;
    public bool MetadataLoaded => metadataLoaded;
    public bool MetadataBusy => metadataBusy;
    public bool MetadataIdle => !metadataBusy;
    public bool MetadataFailed => metadataFailed;
    public bool TmdbSaving => metadataBusy && metadataProvider == "tmdb";
    public bool DoubanSaving => metadataBusy && metadataProvider == "douban";
    public sealed record MetadataRoute(string Id, string Label, string Base, string Proxy = "");
    public IReadOnlyList<MetadataRoute> DoubanDataRoutes => FilmSettingsLogic.DoubanDataRoutes;
    public IReadOnlyList<MetadataRoute> DoubanImageRoutes => FilmSettingsLogic.DoubanImageRoutes;
    private void MetadataStateChanged()
    {
        foreach (string name in new[] { nameof(MetadataLoaded), nameof(MetadataBusy), nameof(MetadataIdle),
            nameof(MetadataFailed), nameof(TmdbSaving), nameof(DoubanSaving) }) Changed(name);
    }
    private void ReplaceMetadata(FilmMetadataSettings value)
    {
        MetadataApiBase.Text = value.ApiBase == FilmMetadataSettingsStore.TmdbDefaults.ApiBase ? "" : value.ApiBase;
        MetadataImageBase.Text = value.ImageBase == FilmMetadataSettingsStore.TmdbDefaults.ImageBase ? "" : value.ImageBase;
        MetadataApiToken.Text = value.ApiToken;
        MetadataLanguage.Text = value.Language;
        MetadataRegion.Text = value.Region;
        MetadataIncludeAdult.IsChecked = value.IncludeAdult;
    }
    private void ReplaceDouban(FilmDoubanSettings value)
    {
        savedDouban = value;
        DoubanDataProxy.SelectedValue = FilmSettingsLogic.ResolveDoubanDataRouteId(value);
        DoubanImageProxy.SelectedValue = FilmSettingsLogic.ResolveDoubanImageRouteId(value);
        DoubanDataAddress.Text = value.ApiProxy;
        DoubanImageAddress.Text = value.ImageProxy;
        DoubanCookie.Text = value.Cookie;
    }
    private void DoubanRoute_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (DoubanDataAddressField is null || DoubanImageAddressField is null) return;
        DoubanDataAddressField.Visibility = Equals(DoubanDataProxy.SelectedValue, "custom") ? Visibility.Visible : Visibility.Collapsed;
        DoubanImageAddressField.Visibility = Equals(DoubanImageProxy.SelectedValue, "custom") ? Visibility.Visible : Visibility.Collapsed;
    }
    private Task LoadMetadataAsync() => RunMetadataAsync(null);
    private async Task RunMetadataAsync(string? provider)
    {
        if (!Active || metadata is null || MetadataBusy || provider is not null && !MetadataLoaded) return;
        using var operation = new CancellationTokenSource();
        metadataBusy = true; metadataProvider = provider; metadataFailed = false;
        MetadataStateChanged();
        try
        {
            if (provider == "tmdb")
            {
                var patch = FilmSettingsLogic.BuildTmdbPatch(
                    MetadataApiBase.Text, MetadataImageBase.Text, MetadataApiToken.Text,
                    MetadataLanguage.Text, MetadataRegion.Text, MetadataIncludeAdult.IsChecked == true);
                var saved = await metadata.SaveSettingsAsync(patch, operation.Token);
                if (Active) ReplaceMetadata(saved);
                else metadataLoaded = false;
            }
            else if (provider == "douban")
            {
                var patch = FilmSettingsLogic.BuildDoubanPatch(
                    savedDouban,
                    DoubanDataProxy.SelectedItem as MetadataRoute, DoubanDataAddress.Text,
                    DoubanImageProxy.SelectedItem as MetadataRoute, DoubanImageAddress.Text,
                    DoubanCookie.Text);
                var saved = await metadata.SaveDoubanSettingsAsync(patch, operation.Token);
                if (Active) ReplaceDouban(saved);
                else metadataLoaded = false;
            }
            else
            {
                var tmdbRead = metadata.GetSettingsAsync(operation.Token);
                var doubanRead = metadata.GetDoubanSettingsAsync(operation.Token);
                await Task.WhenAll(tmdbRead, doubanRead);
                if (Active)
                {
                    ReplaceMetadata(await tmdbRead); ReplaceDouban(await doubanRead);
                    metadataLoaded = true;
                }
            }
            if (Active && provider is not null) Notify("设置已保存");
        }
        catch (OperationCanceledException) when (operation.IsCancellationRequested) { }
        catch
        {
            if (Active)
            {
                metadataFailed = !metadataLoaded;
                Notify("数据源设置操作失败");
            }
        }
        finally
        {
            metadataBusy = false; metadataProvider = null; MetadataStateChanged();
        }
    }
    private async void MetadataSave_Click(object sender, RoutedEventArgs e)
    { if (sender is Button { Tag: string provider }) await RunMetadataAsync(provider); }
    private async void MetadataRetry_Click(object sender, RoutedEventArgs e) => await LoadMetadataAsync();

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
                Notify("规则操作失败：" + error.Message);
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

    private bool sourcesLoaded, sourcesBusy, sourcesFailed;
    private bool detectingSelectedVideos;
    private IReadOnlyDictionary<string, bool>? panInterception;
    public bool CanEditPanInterception => panInterception is not null && !sourcesBusy;
    public bool DetectingSelectedVideos => detectingSelectedVideos;
    public ObservableCollection<FilmSettingsCatRow> CatRows { get; } = [];
    public ObservableCollection<FilmSettingsVideoRow> VideoRows { get; } = [];
    public bool SourcesLoaded => sourcesLoaded;
    public bool SourcesBusy => sourcesBusy;
    public bool SourcesIdle => !sourcesBusy;
    public bool SourcesFailed => sourcesFailed;
    public bool CanEditSources => sourcesLoaded && !sourcesBusy;
    public bool CanDeleteCats => CanEditSources && CatRows.Any(row => row.Selected);
    public bool CanDeleteVideos => CanEditSources && VideoRows.Any(row => row.Selected && !row.IsBuiltin);
    public bool CanDetectVideos => sourcesLoaded && VideoRows.Any(row => row.Selected && !row.IsBuiltin) &&
        VideoRows.Where(row => row.Selected && !row.IsBuiltin).All(row => row.CanDetect) && (!sourcesBusy || detectingSelectedVideos);

    private void SourceStateChanged()
    {
        foreach (string name in new[] { nameof(SourcesLoaded), nameof(SourcesBusy), nameof(SourcesIdle),
            nameof(SourcesFailed), nameof(CanEditSources),
            nameof(CanDeleteCats), nameof(CanDeleteVideos), nameof(CanDetectVideos),
            nameof(CanEditPanInterception), nameof(DetectingSelectedVideos) }) Changed(name);
    }

    public IReadOnlyList<FilmPanRoute> PanRoutes { get; } = [new("baidu", "百度网盘"), new("quark", "夸克网盘"), new("uc", "UC 网盘"), new("tianyi", "天翼云盘"), new("yidong", "移动云盘")];

    private void ReplacePanInterception(IReadOnlyDictionary<string, bool> saved)
    {
        panInterception = saved;
        foreach (var route in PanRoutes) route.SetEnabled(saved[route.Id]);
    }

    private Task LoadPanInterceptionAsync() => RunSourcesAsync(async token =>
    {
        var saved = await sources.ReadPanInterceptionAsync(token);
        ReplacePanInterception(saved);
    });

    private async void PanInterception_Click(object sender, RoutedEventArgs e)
    {
        if (!Active || section != "pan-routing" || !CanEditPanInterception || sender is not CheckBox { Tag: string provider } control) return;
        bool enabled = control.IsChecked == true;
        var previous = panInterception is not null && panInterception.TryGetValue(provider, out var value) && value;
        try { await RunSourcesAsync(async token => ReplacePanInterception(await sources.SavePanInterceptionAsync(provider, enabled, token))); }
        finally { if (panInterception is not null) ReplacePanInterception(panInterception); else control.IsChecked = previous; }
    }

    private Task LoadSourcesAsync() => RunSourcesAsync(async token =>
    {
        await sources.InitializeAsync(token);
        sourcesLoaded = true;
    });

    private async Task RunSourcesAsync(Func<CancellationToken, Task> work, string? success = null)
    {
        if (!Active || SourcesBusy) return;
        using var operation = new CancellationTokenSource();
        bool loading = !sourcesLoaded;
        sourcesBusy = true; sourcesFailed = false;
        SourceStateChanged();
        try
        {
            await work(operation.Token);
            if (!operation.IsCancellationRequested && Active && success is not null) Notify(success);
        }
        catch (OperationCanceledException) when (operation.IsCancellationRequested) { }
        catch (OperationCanceledException)
        {
            if (Active) Notify("来源状态已变化，操作已取消");
        }
        catch (Exception error)
        {
            if (Active)
            {
                if (loading && !sourcesLoaded) sourcesFailed = true;
                Notify("来源操作失败：" + error.Message);
            }
        }
        finally
        {
            sourcesBusy = false;
            if (Active && sourcesLoaded) SynchronizeSources();
            else SourceStateChanged();
        }
    }

    private void Sources_Changed(object? sender, EventArgs e)
    {
        _ = dispatcher.EnqueueAsync(() =>
        {
            if (Active && sourcesLoaded && !SourcesBusy) SynchronizeSources();
        });
    }

    private void SynchronizeSources()
    {
        var cats = sources.Cats;
        var videos = sources.Videos;
        Synchronize(CatRows, cats, row => row.Source.InstallationId, value => value.InstallationId,
            value => new(value), (row, value) => row.Update(value));
        bool Detectable(FilmVideoSource video) => cats.Any(cat => cat.InstallationId == video.Key.InstallationId && cat.CanDetect);
        Synchronize(VideoRows, videos.OrderBy(value => value.Order).ToArray(), row => row.Source.Key, value => value.Key,
            value => new(value, Detectable(value)), (row, value) => row.Update(value, Detectable(value)));
        RenderSourceLists();
        SourceStateChanged();
    }

    private static void Synchronize<TRow, TValue, TKey>(ObservableCollection<TRow> rows, IReadOnlyList<TValue> values,
        Func<TRow, TKey> rowKey, Func<TValue, TKey> valueKey, Func<TValue, TRow> create, Action<TRow, TValue> update)
        where TRow : FilmSettingsSourceRow where TKey : notnull
    {
        var remaining = values.Select(valueKey).ToHashSet();
        foreach (var row in rows.Where(row => !remaining.Contains(rowKey(row))).ToArray())
            rows.Remove(row);
        var byKey = rows.ToDictionary(rowKey);
        for (int index = 0; index < values.Count; index++)
        {
            var value = values[index];
            if (byKey.TryGetValue(valueKey(value), out var row))
            {
                update(row, value);
                int oldIndex = rows.IndexOf(row);
                if (oldIndex != index) rows.Move(oldIndex, index);
            }
            else
            {
                rows.Insert(index, create(value));
            }
        }
    }

    private static readonly ManagementColumn[] CatColumns = [
        new("名称", new(1, GridUnitType.Star), 88, Alignment: HorizontalAlignment.Left),
        new("类型", new(1, GridUnitType.Star), 64),
        new("启用", new(1, GridUnitType.Star), 52),
        new("状态", new(1, GridUnitType.Star), 76),
        new("修改时间", new(1, GridUnitType.Star), 128),
        new("更新状态", new(1, GridUnitType.Star), 76),
        new("操作", new(1, GridUnitType.Star), 196)];
    private static readonly ManagementColumn[] VideoColumns = [
        new("站源名称", new(1, GridUnitType.Star), 80, Alignment: HorizontalAlignment.Left),
        new("检测状态", new(1, GridUnitType.Star), 76),
        new("启用", new(1, GridUnitType.Star), 52),
        new("首页显示", new(1, GridUnitType.Star), 68),
        new("搜索启用", new(1, GridUnitType.Star), 68),
        new("操作", new(1, GridUnitType.Star), 148)];

    private readonly HashSet<Grid> catRowGrids = [];
    private readonly HashSet<Grid> videoRowGrids = [];
    private void CatRow_Loaded(object sender, RoutedEventArgs e) { if (sender is Grid grid) { grid.Unloaded -= CatRow_Unloaded; grid.Unloaded += CatRow_Unloaded; catRowGrids.Add(grid); SyncRow(grid, CatsList, CatColumns); } }
    private void VideoRow_Loaded(object sender, RoutedEventArgs e) { if (sender is Grid grid) { grid.Unloaded -= VideoRow_Unloaded; grid.Unloaded += VideoRow_Unloaded; videoRowGrids.Add(grid); SyncRow(grid, VideosList, VideoColumns); } }
    private void CatRow_Unloaded(object sender, RoutedEventArgs e) { if (sender is Grid grid && !grid.IsLoaded) catRowGrids.Remove(grid); }
    private void VideoRow_Unloaded(object sender, RoutedEventArgs e) { if (sender is Grid grid && !grid.IsLoaded) videoRowGrids.Remove(grid); }
    private bool? catsWide, videosWide;
    private void SourceList_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        var list = (ManagementList)sender;
        var definitions = list == CatsList ? CatColumns : VideoColumns;
        var grids = list == CatsList ? catRowGrids : videoRowGrids;
        bool wide = e.NewSize.Width >= 720;
        ref bool? previousWide = ref (list == CatsList ? ref catsWide : ref videosWide);
        if (previousWide != wide)
        {
            previousWide = wide;
            list.SetColumns(wide ? definitions : definitions.Select(column => column with
            {
                Width = new GridLength(1, GridUnitType.Star), MinWidth = 0
            }).ToArray());
        }
        foreach (var grid in grids.ToArray()) SyncRow(grid, list, definitions);
    }
    private static void SyncRow(Grid grid, ManagementList list, ManagementColumn[] definitions)
    {
        bool wide = list.ActualWidth >= 720;
        for (int i = 0; i < grid.ColumnDefinitions.Count; i++)
        {
            var column = grid.ColumnDefinitions[i];
            column.Width = wide ? definitions[i].Width : new GridLength(1, GridUnitType.Star);
            column.MinWidth = wide ? definitions[i].MinWidth : 0;
        }
    }

    private void ConfigureSourceLists()
    {
        CatsList.ShowToolbar = VideosList.ShowToolbar = false;
        CatsList.ShowBulkActions = VideosList.ShowBulkActions = false;
        CatsList.HorizontalAlignment = VideosList.HorizontalAlignment = HorizontalAlignment.Stretch;
        CatsList.SetColumns(CatColumns);
        VideosList.SetColumns(VideoColumns);
        CatsList.SelectionChanged += () =>
        {
            foreach (var row in CatRows) row.Selected = CatsList.Selected.Contains(row.Source.InstallationId);
            SourceStateChanged();
        };
        VideosList.SelectionChanged += () =>
        {
            foreach (var row in VideoRows) row.Selected = VideosList.Selected.Contains(VideoId(row));
            SourceStateChanged();
        };
        VideosList.EnableRowDrag = true;
        VideosList.OrderChanged += async order =>
        {
            if (!Active || section != "videos" || !CanEditSources) return;
            var byId = VideoRows.ToDictionary(VideoId, row => row.Source.Key);
            if (!FilmSettingsLogic.TryResolveVideoOrder(order, byId, out var keys)) return;
            try { await SaveVideoOrderAsync(keys); }
            catch (OperationCanceledException) { }
            catch (ObjectDisposedException) { }
            catch (Exception error) { if (Active) Notify("排序保存失败：" + error.Message); }
        };
    }

    private static string VideoId(FilmSettingsVideoRow row) => System.Text.Json.JsonSerializer.Serialize(row.Source.Key);
    private void RenderSourceLists()
    {
        var cats = CatRows.Select(row => new ManagementRow(row.Source.InstallationId, row.Name, "", row.Enabled,
            () => { }, _ => { }, Item: row)).ToArray();
        var videos = VideoRows.Select(row => new ManagementRow(VideoId(row), row.Name, "", row.Enabled,
            () => { }, _ => { }, Item: row)).ToArray();
        CatsList.SetRows(cats, cats.Length, cats.Select(row => row.Id), "暂无猫源");
        VideosList.SetRows(videos, videos.Length, videos.Select(row => row.Id), "暂无视频源");
        foreach (var row in CatRows) row.Selected = CatsList.Selected.Contains(row.Source.InstallationId);
        foreach (var row in VideoRows) row.Selected = VideosList.Selected.Contains(VideoId(row));
    }

    private async void VideoAggregate_Click(object sender, RoutedEventArgs e)
    {
        if (sender is ToggleMenuFlyoutItem item && item.Tag is FilmSourceKey key && VideoRows.FirstOrDefault(row => row.Source.Key == key) is { } row)
        {
            await SetAggregateImagesAsync(row);
            item.IsChecked = VideoRows.FirstOrDefault(r => r.Source.Key == key)?.AggregateImages ?? row.AggregateImages;
        }
    }

    private bool CurrentCat(FrameworkElement element, FilmSettingsCatRow row) =>
        Active && section == "cats" && CanEditSources && DesktopVisual.IsVisible(element) && element is Control { IsEnabled: true } &&
        ReferenceEquals(element.DataContext, row) && CatRows.Contains(row);
    private bool CurrentVideo(FrameworkElement element, FilmSettingsVideoRow row) =>
        Active && section == "videos" && CanEditSources && DesktopVisual.IsVisible(element) && element is Control { IsEnabled: true } &&
        ReferenceEquals(element.DataContext, row) && VideoRows.Contains(row);

    private async void SourcesRetry_Click(object sender, RoutedEventArgs e)
    {
        if (section == "pan-routing") await LoadPanInterceptionAsync();
        else await LoadSourcesAsync();
    }

    private void ImportLocal_Click(object sender, RoutedEventArgs e)
    {
        if (!Active || !CanEditSources || sender is not Button anchor) return;
        OpenPopup(anchor, "添加本地文件", "", "添加", () =>
        {
            string name = CatNameBox.Text, path = catFilePath!;
            return RunSourcesAsync(async token =>
                await sources.ImportLocalAsync(name, path, cancellationToken: token), "猫源已添加");
        }, edit: true, importType: "local");
    }

    private void ImportNetwork_Click(object sender, RoutedEventArgs e)
    {
        if (!Active || !CanEditSources || sender is not Button anchor) return;
        OpenPopup(anchor, "添加网络源", "", "添加", () =>
        {
            string name = CatNameBox.Text, url = CatUrlBox.Text;
            return RunSourcesAsync(async token =>
                await sources.ImportNetworkAsync(name, url, cancellationToken: token), "猫源已添加");
        }, edit: true, importType: "network");
    }

    private void EditCat_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: FilmSettingsCatRow row } anchor || !CurrentCat(anchor, row)) return;
        string id = row.Source.InstallationId;
        OpenPopup(anchor, "编辑猫源", "", "保存", () =>
        {
            string name = CatNameBox.Text, type = CatInputType, url = CatUrlBox.Text;
            string? path = catFilePath;
            return RunSourcesAsync(async token =>
                await sources.EditCatAsync(id, name, type, type == "network" ? url : null,
                    type == "local" ? path : null, token), "猫源已保存");
        }, edit: true, cat: row.Source);
    }

    private async void CatEnabled_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not CheckBox { DataContext: FilmSettingsCatRow row } box) return;
        bool enabled = box.IsChecked == true;
        if (CurrentCat(box, row))
            await RunSourcesAsync(async token =>
                await sources.EnableCatAsync(row.Source.InstallationId, enabled, token), enabled ? "猫源已启用" : "猫源已停用");
        box.IsChecked = row.Enabled;
    }

    private async void UpdateCat_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: FilmSettingsCatRow row } anchor || !CurrentCat(anchor, row)) return;
        string? path = null;
        if (row.Source.SourceType == "local")
        {
            try { path = await CapabilityFilePicker.OpenAsync(this, "更新猫源", ".js"); }
            catch (OperationCanceledException) { return; }
            catch (Exception) { if (Active) Notify("选择文件失败"); return; }
            if (path is null || !Active || section != "cats" || !CanEditSources || !CatRows.Contains(row))
                return;
        }
        row.SetUpdating(true);
        try
        {
            await RunSourcesAsync(async token =>
            {
                await sources.UpdateCatAsync(row.Source.InstallationId, path, token);
            }, "猫源更新完成");
        }
        finally { row.SetUpdating(false); }
    }

    private async void RestartCat_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: FilmSettingsCatRow row } anchor || !CurrentCat(anchor, row) || !row.CanRestart) return;
        row.SetRestarting(true);
        try
        {
            await RunSourcesAsync(async token =>
                await sources.RestartCatAsync(row.Source.InstallationId, token), "猫源已重启");
        }
        finally { row.SetRestarting(false); }
    }

    private void DeleteCat_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: FilmSettingsCatRow row } anchor && CurrentCat(anchor, row))
            ConfirmDeleteCats(anchor, [row]);
    }
    private void DeleteSelectedCats_Click(object sender, RoutedEventArgs e)
    {
        if (CanDeleteCats && sender is Button anchor) ConfirmDeleteCats(anchor, CatRows.Where(row => row.Selected).ToArray());
    }
    private void ConfirmDeleteCats(FrameworkElement anchor, FilmSettingsCatRow[] rows)
    {
        var ids = rows.Select(row => row.Source.InstallationId).ToArray();
        string names = string.Join("、", rows.Select(row => row.Name));
        OpenPopup(anchor, "删除猫源", $"删除“{names}”及其对应的视频源？", "删除", () =>
            RunSourcesAsync(async token =>
            {
                foreach (string id in ids)
                {
                    if (!Active || section != "cats") break;
                    await sources.DeleteCatAsync(id, token);
                }
            }, "猫源已删除"));
    }

    private async void VideoOption_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not CheckBox { DataContext: FilmSettingsVideoRow row, Tag: string option } box) return;
        bool enabled = box.IsChecked == true;
        if (CurrentVideo(box, row))
        {
            var options = FilmSettingsLogic.ApplyVideoOption(row.Source.Options, option, enabled);
            await RunSourcesAsync(token =>
                sources.SaveVideoOptionsAsync(row.Source.Key, options, cancellationToken: token), "视频源设置已保存");
        }
        box.IsChecked = option switch { "enabled" => row.Enabled, "home" => row.HomeVisible, _ => row.SearchEnabled };
    }

    private async Task SetAggregateImagesAsync(FilmSettingsVideoRow row)
    {
        if (!Active || section != "videos" || !CanEditSources || !VideoRows.Contains(row) || row.AggregateImages) return;
        await RunSourcesAsync(token => sources.SaveVideoOptionsAsync(
            row.Source.Key, row.Source.Options with { AggregateImages = true }, cancellationToken: token), "聚合图片来源已保存");
    }

    private Task SaveVideoOrderAsync(IReadOnlyList<FilmSourceKey> order) =>
        RunSourcesAsync(token => sources.ReorderVideosAsync(order, token), "排序已保存");

    private void VideoStatus_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: FilmSettingsVideoRow row } anchor ||
            !CurrentVideo(anchor, row) || !row.HasDiagnostics) return;
        OpenPopup(anchor, row.Name + "：检测详情", row.Diagnostics);
    }

    private async void DetectVideo_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: FilmSettingsVideoRow row } anchor && CurrentVideo(anchor, row) && row.CanDetect)
            await DetectVideosAsync([row]);
    }
    private async void DetectSelectedVideos_Click(object sender, RoutedEventArgs e)
    {
        if (detectingSelectedVideos || !CanDetectVideos) return;
        detectingSelectedVideos = true; SourceStateChanged();
        try { await DetectVideosAsync(VideoRows.Where(row => row.Selected && !row.IsBuiltin).ToArray()); }
        finally { detectingSelectedVideos = false; SourceStateChanged(); }
    }
    private Task DetectVideosAsync(FilmSettingsVideoRow[] rows)
    {
        var keys = rows.Select(row => row.Source.Key).ToArray();
        return RunSourcesAsync(async token =>
        {
            foreach (var row in rows) row.SetDetecting(true);
            try
            {
                foreach (var key in keys)
                {
                    if (!Active || section != "videos") break;
                    await sources.DetectAsync(key, token);
                }
            }
            finally
            {
                foreach (var row in rows) row.SetDetecting(false);
            }
        }, "视频源检测完成");
    }
    private void DeleteVideo_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: FilmSettingsVideoRow row } anchor && CurrentVideo(anchor, row))
            ConfirmDeleteVideos(anchor, [row]);
    }
    private void DeleteSelectedVideos_Click(object sender, RoutedEventArgs e)
    {
        if (CanDeleteVideos && sender is Button anchor) ConfirmDeleteVideos(anchor, VideoRows.Where(row => row.Selected && !row.IsBuiltin).ToArray());
    }
    private void ConfirmDeleteVideos(FrameworkElement anchor, FilmSettingsVideoRow[] rows)
    {
        var keys = rows.Select(row => row.Source.Key).ToArray();
        OpenPopup(anchor, "删除视频源", $"删除“{string.Join("、", rows.Select(row => row.Name))}”？", "删除", () =>
            RunSourcesAsync(async token =>
            {
                foreach (var key in keys)
                {
                    if (!Active || section != "videos") break;
                    await sources.DeleteVideoAsync(key, token);
                }
            }, "视频源已删除"));
    }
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
