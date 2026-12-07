using Windows.System;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using MeowFilm.Capabilities.Film.Rules;
using MeowFilm.Desktop;
using MeowFilm.Threading;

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
    private bool initialized, observingSources;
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
        if (business is not null)
        {
            siteCleanSettings = new(business, targetId, dispatcher, "clean");
            SiteCleanHost.Content = siteCleanSettings;
            playbackSettings = new(business, targetId, dispatcher, "preferences");
            BusinessPage.Children.Add(playbackSettings);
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
        if (Active)
        {
            if (section == "pan") await panAccounts.ReloadAsync();
            else await ActivateCurrentGuardedAsync();
        }
    }

    private async void View_Loaded(object sender, RoutedEventArgs e)
    {
        if (!observingSources) { sources.Changed += Sources_Changed; observingSources = true; }
        await ActivateCurrentGuardedAsync();
    }

    private void View_Unloaded(object sender, RoutedEventArgs e)
    {
        if (IsLoaded) return;
        Deactivate();
        if (observingSources) { sources.Changed -= Sources_Changed; observingSources = false; }
    }

    private void Deactivate()
    {
        _ = panAccounts.DeactivateAsync();
        siteCleanSettings?.Deactivate();
        playbackSettings?.Deactivate();
        ClosePopup();
    }
    internal Task PreparePlaybackSettingsShutdownAsync() => Task.WhenAll(
        siteCleanSettings?.PrepareShutdownAsync() ?? Task.CompletedTask,
        playbackSettings?.PrepareShutdownAsync() ?? Task.CompletedTask,
        panAccounts.PrepareShutdownAsync());

    private async Task ActivateCurrentAsync()
    {
        if (!Active) return;
        if (section == "pan") await panAccounts.ActivateAsync();
        else if (section == "pan-routing") await LoadPanInterceptionAsync();
        else if (section == "rules")
        {
            if ((!RulesLoaded || rulesReloadPending) && !RulesBusy && !RulesFailed) await LoadRulesAsync();
            if (Active && section == "rules") await PresentPlaybackSettingsAsync("clean");
        }
        else if (section == "metadata")
        {
            if (!MetadataLoaded && !MetadataBusy && !MetadataFailed) await LoadMetadataAsync();
        }
        else if (section is not ("cats" or "videos"))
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
            .Concat(BusinessNavigation.Children.OfType<RadioButton>())
            .FirstOrDefault(r => string.Equals(r.Tag as string, normalized, StringComparison.OrdinalIgnoreCase));
        if (radio is null) return false;
        Deactivate();
        section = normalized;
        radio.IsChecked = true;
        ApplySectionVisibility(normalized);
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
        .Concat(BusinessNavigation.Visibility == Visibility.Visible
            ? BusinessNavigation.Children.OfType<RadioButton>()
            : Array.Empty<RadioButton>())
        .Where(r => r.Visibility == Visibility.Visible)
        .ToArray();

    internal IReadOnlyList<string> GetDebugTabIds() => VisibleSectionAnchors()
        .Select(r => r.Tag as string ?? "")
        .ToArray();

    internal object[] DescribeDebugTabs() => VisibleSectionAnchors()
        .Select((r, idx) => new
        {
            group = "settings-section",
            index = idx,
            id = r.Tag as string ?? "",
            title = r.Content?.ToString() ?? "",
            selected = string.Equals(r.Tag as string, section, StringComparison.OrdinalIgnoreCase),
            enabled = r.IsEnabled
        }).ToArray();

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
            baidu = BaiduInterception.IsChecked == true,
            quark = QuarkInterception.IsChecked == true,
            uc = UcInterception.IsChecked == true,
            tianyi = TianyiInterception.IsChecked == true,
            yidong = YidongInterception.IsChecked == true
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
            .Concat(BusinessNavigation.Children.OfType<RadioButton>())
            .Where(anchor => DesktopVisual.IsVisible(anchor)).ToArray();
        int index = Array.IndexOf(anchors, current);
        if (index < 0) return false;
        int next = key switch { VirtualKey.Home => 0, VirtualKey.End => anchors.Length - 1,
            VirtualKey.Left => (index + anchors.Length - 1) % anchors.Length, _ => (index + 1) % anchors.Length };
        anchors[next].IsChecked = true; anchors[next].Focus(FocusState.Programmatic); anchors[next].StartBringIntoView();
        return true;
    }

    private readonly TextBox CatNameBox = new() { Header = "名称" };
    private readonly TextBox CatUrlBox = new() { Header = "地址" };
    private readonly ComboBox CatTypeBox = new() { Header = "类型", SelectedValuePath = "Tag" };
    private readonly Button CatFileButton = new() { Content = "选择文件" };
    private readonly StackPanel CatUrlField = new();
    private readonly StackPanel CatFileField = new();
    private string? catFilePath, originalCatType;
    private string CatInputType => CatTypeBox.SelectedValue as string ?? "network";

    private async void OpenPopup(FrameworkElement anchor, string title, string message, string accept,
        Func<Task> execute, bool edit = false, FilmCatSource? cat = null, string? importType = null)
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
            CatUrlField.Children.Add(CatUrlBox);
            CatFileField.Children.Add(CatFileButton);
            fields = new StackPanel { Spacing = 12 };
            fields.Children.Add(CatNameBox); fields.Children.Add(CatTypeBox);
            fields.Children.Add(CatUrlField); fields.Children.Add(CatFileField);
            UpdateCatInput();
        }
        var request = new DesktopDialogRequest
        {
            Title = title, Message = message.Length == 0 ? null : message, Content = fields,
            PrimaryButtonText = accept, CloseButtonText = "取消", MinWidth = 320, MaxWidth = 420,
            OnPrimaryAsync = async () =>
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
}
