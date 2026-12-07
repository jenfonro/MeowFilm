using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class MusicSettingsView : UserControl
{
    public MusicSettingsPageController Settings { get; }
    public MusicAccountsController Accounts { get; }
    private bool active;
    private CancellationTokenSource? activation;
    internal string CurrentSectionKey { get; private set; } = "accounts";
    private static readonly string[] SectionKeys = ["accounts", "sources", "quality", "search", "appearance", "exclusions"];
    internal object[] DescribeDebugTabs() => SectionKeys.Select((key, index) => (object)new { index, id = key, group = "settings-section", selected = CurrentSectionKey == key }).ToArray();
    internal bool SelectDebugSection(string key)
    {
        key = key switch { "home-source" or "playback" => "quality", "metadata" => "search", _ => key };
        if (!SectionKeys.Contains(key)) return false;
        CurrentSectionKey = key;
        FrameworkElement section = key switch { "accounts" => AccountsSection, "sources" => SourcesSection, "quality" => QualitySection, "search" => SearchSection, "appearance" => AppearanceSection, _ => ExclusionsSection };
        section.StartBringIntoView();
        return true;
    }
    public MusicSettingsView(MusicSettingsPageController settings, MusicAccountsController accounts)
    {
        Settings = settings; Accounts = accounts;
        InitializeComponent(); AccountsPanel.Bind(accounts); SourcesPanel.Bind(settings.Sources);
        PlayerPalette.Presets = MusicAppearancePalette.Options.Select(p => new ColorPreset(p.Key, p.Name, p.Color)).ToArray();
        Loaded += async (_, _) => await SetActiveAsync(true);
        Unloaded += async (_, _) => { if (!IsLoaded) await SetActiveAsync(false); };
    }
    public async Task SetActiveAsync(bool value)
    {
        if (active == value) return;
        active = value;
        if (value)
        {
            var source = new CancellationTokenSource();
            activation = source;
            var token = source.Token;
            await SaveAsync("music.settings.load", async () =>
            {
                try
                {
                    await Settings.ActivateSettingsAsync();
                    token.ThrowIfCancellationRequested();
                    await Accounts.ActivatePlatformSettingsAsync(token);
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested) { }
            });
        }
        else
        {
            await SaveAsync("music.settings.deactivate", async () =>
            {
                var source = activation; activation = null;
                source?.Cancel(); source?.Dispose();
                DesktopModalHost.CloseFor(AccountsPanel);
                await Accounts.DeactivateAsync(); await Settings.DeactivateSettingsAsync();
            });
        }
    }
    private async Task SaveAsync(string settingKey, Func<Task> save)
    {
        var windowRoot = XamlRoot?.Content as UIElement;
        try { await save(); NoticeOutlet.Clear(windowRoot, settingKey); }
        catch (Exception error)
        {
            if (!active || !IsLoaded || !DesktopVisual.IsVisible(this) || MusicErrors.ErrorCode(error) == "COMMIT_UNKNOWN") NoticeOutlet.PostPersistent(windowRoot, MusicErrors.ErrorText(error), settingKey);
            else NoticeOutlet.Post(this, MusicErrors.ErrorText(error), settingKey);
        }
    }
    private void Section_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not RadioButton { Tag: string key }) return;
        CurrentSectionKey = key;
        FrameworkElement section = key switch { "accounts" => AccountsSection, "sources" => SourcesSection, "quality" => QualitySection, "search" => SearchSection, "appearance" => AppearanceSection, _ => ExclusionsSection };
        section.StartBringIntoView();
    }
    private async void Import_Click(object sender, RoutedEventArgs e) => await SaveAsync("accounts.import", Accounts.ImportAccountsFileAsync);
    private async void Export_Click(object sender, RoutedEventArgs e) => await SaveAsync("accounts.export", Accounts.ExportAccountsFileAsync);
    private async void Choice_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (!active || !Settings.CanEdit || sender is not ComboBox { Tag: string key } box) return;
        string? value = box.SelectedValue as string ?? box.SelectedItem as string;
        if (value is null) return;
        await SaveAsync("music." + key, () => key switch
        {
            "catalog" => Settings.CatalogSourcePlatform == value ? Task.CompletedTask : Settings.SetCatalogSourceAsync(value),
            "quality" => Settings.PlaybackQualityRequest == value ? Task.CompletedTask : Settings.SetPlaybackQualityRequestAsync(value),
            "layout" => Settings.DesktopLyricLayout == value ? Task.CompletedTask : Settings.SetDesktopLyricsAsync(key, value),
            "colorMode" => Settings.AppearanceColorMode == value ? Task.CompletedTask : Settings.SetAppearanceAsync(key, value),
            "playlistView" => Settings.AppearancePlaylistView == value ? Task.CompletedTask : Settings.SetAppearanceAsync(key, value),
            _ => Task.CompletedTask
        });
    }
    private async void Color_Committed(object? sender, ColorSelectionEventArgs e)
    {
        if (sender is not FrameworkElement { Tag: string key }) return;
        await SaveAsync("music." + key, () => key == "colorPalette" ? Settings.SetAppearanceAsync(key, e.Value) : Settings.SetDesktopLyricsAsync(key, e.Value));
    }
    private async void OnlineLyrics_Toggled(object sender, RoutedEventArgs e)
    {
        if (!active || !Settings.CanEdit || sender is not ToggleSwitch box || box.IsOn == Settings.OnlineLyricsEnabled) return;
        await SaveAsync("music.onlineLyrics", () => Settings.SetOnlineLyricsAsync(box.IsOn));
    }
    private static string Key(object row) => row switch { MusicPlatformPriorityRow platform => platform.Platform, MusicQualityRow quality => quality.Key, _ => throw new InvalidOperationException() };
    private async void Priority_Move(object? sender, SettingsPriorityMoveEventArgs e)
    {
        if (sender is FrameworkElement { Tag: string section }) await SaveAsync("music.priority." + section, () => Settings.ChangePriorityAsync(section, Key(e.Source), Key(e.Target)));
    }
    private async void Priority_Toggle(object? sender, SettingsPriorityToggleEventArgs e)
    {
        if (sender is FrameworkElement { Tag: string section }) await SaveAsync("music.priority." + section, () => Settings.ChangePriorityAsync(section, Key(e.Item), enabled: e.Enabled));
    }
    private async void Advanced_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string kind }) return;
        var current = kind == "songs" ? Settings.SongSearch : Settings.PlaylistSearch;
        var pages = new NumberBox { Header = "单次请求页数", Value = current.Pages, Minimum = 1 };
        var concurrency = new NumberBox { Header = "平台并发数", Value = current.Concurrency, Minimum = 1 };
        var cache = new NumberBox { Header = "缓存时长（分钟）", Value = current.CacheMinutes, Minimum = 1, Maximum = 1440 };
        var content = new StackPanel { Spacing = 12 }; content.Children.Add(pages); content.Children.Add(concurrency); content.Children.Add(cache);
        await DesktopModalHost.ShowDialogAsync(this, new DesktopDialogRequest
        {
            Title = "高级设置", Content = content, PrimaryButtonText = "保存", CloseButtonText = "取消",
            OnPrimaryAsync = async () => { bool saved = false; await SaveAsync("music.search." + kind, async () => { await Settings.SaveSearchAdvancedAsync(kind, checked((int)pages.Value), checked((int)concurrency.Value), checked((int)cache.Value)); saved = true; }); return saved; }
        });
    }
    private async void ClearHistory_Click(object sender, RoutedEventArgs e) => await SaveAsync("music.searchHistory", Settings.ClearSearchHistoryAsync);
    private async void ClearCache_Click(object sender, RoutedEventArgs e) => await SaveAsync("music.cache", Settings.ClearPlaybackCacheAsync);
    private async void AddExclusion_Click(object sender, RoutedEventArgs e)
    {
        if (ExclusionSong.SelectedItem is MusicExclusionOption song && ExclusionProvider.SelectedItem is MusicExclusionOption provider && ExclusionPlatform.SelectedItem is MusicExclusionOption platform)
            await SaveAsync("music.exclusions", () => Settings.AddExclusionAsync(song, provider, platform));
    }
    private async void RestoreExclusion_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: MusicSourceExclusionRow row }) await SaveAsync("music.exclusions", () => Settings.RestoreExclusionAsync(row));
    }
}
