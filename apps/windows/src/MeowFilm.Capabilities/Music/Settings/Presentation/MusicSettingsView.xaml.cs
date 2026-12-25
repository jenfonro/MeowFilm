using System.Globalization;
using Windows.Foundation;
using Windows.System;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace MeowFilm.Capabilities;

public sealed partial class MusicSettingsView : UserControl
{
    public MusicSettingsPageController Settings { get; }
    public MusicAccountsController Accounts { get; }
    private readonly RadioButton[] anchors;
    private bool active;
    private bool preloadFailed;
    public bool PreloadFailed => preloadFailed;
    private string advancedKind = "songs";
    private static readonly (string Id, string Label)[] SectionKeys = [("accounts", "账号与平台"), ("search", "搜索"), ("quality", "播放音质"), ("metadata", "歌词与封面"), ("sources", "音源")];
    internal string CurrentSectionKey { get; private set; } = "accounts";
    internal object[] DescribeDebugTabs() => DesktopDebugTabs.FromDefinitions(SectionKeys, TabKey(CurrentSectionKey), "settings-section").ToArray();

    public MusicSettingsView(MusicSettingsPageController settings, MusicAccountsController accounts)
    {
        Settings = settings; Accounts = accounts;
        InitializeComponent();
        anchors = SettingsNavigation.Children.OfType<RadioButton>().ToArray();
        AccountsPanel.Bind(accounts);
        Unloaded += (_, _) => { if (!IsLoaded) CloseTransientModals(); };
    }

    internal bool SelectDebugSection(string key)
    {
        key = key switch { "home-source" or "playback" => "quality", _ => key };
        if (key != "exclusions" && !SectionKeys.Any(item => item.Id == key)) return false;
        SelectSection(key);
        return true;
    }
    private void Section_Click(object sender, RoutedEventArgs e)
    { if (sender is RadioButton { Tag: string key }) SelectSection(key); }
    private static string TabKey(string key) => key == "exclusions" ? "quality" : key;
    private void HighlightSection(string key)
    {
        CurrentSectionKey = key;
        var anchor = anchors.First(button => (string)button.Tag == TabKey(key));
        anchor.IsChecked = true;
        anchor.StartBringIntoView();
    }
    private void Anchor_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (sender is not RadioButton anchor) return;
        int index = Array.IndexOf(anchors, anchor);
        int next = e.Key switch
        {
            VirtualKey.Left => (index + anchors.Length - 1) % anchors.Length,
            VirtualKey.Right => (index + 1) % anchors.Length,
            VirtualKey.Home => 0,
            VirtualKey.End => anchors.Length - 1,
            _ => -1
        };
        if (next < 0) return;
        e.Handled = true;
        SelectSection((string)anchors[next].Tag);
        anchors[next].Focus(FocusState.Keyboard);
    }
    private double SectionTop(Border section) => section.TransformToVisual(SectionsStack).TransformPoint(new Point()).Y;
    private void Settings_ViewChanged(object? sender, ScrollViewerViewChangedEventArgs e)
    {
        if (SettingsScroller.Visibility != Visibility.Visible) return;
        double offset = SettingsScroller.VerticalOffset + 1;
        string key = SectionTop(MetadataSection) <= offset ? "metadata" :
            SectionTop(ExclusionSection) <= offset ? "exclusions" :
            SectionTop(QualitySection) <= offset ? "quality" :
            SectionTop(SearchSection) <= offset ? "search" : "accounts";
        if (CurrentSectionKey != key) HighlightSection(key);
    }
    private void SelectSection(string key)
    {
        HighlightSection(key);
        bool sources = key == "sources";
        SettingsScroller.Visibility = sources ? Visibility.Collapsed : Visibility.Visible;
        if (sources)
        {
            var sourcesPage = SourcesPage ?? FindName("SourcesPage") as MusicSourcesSettingsView;
            if (sourcesPage is not null)
            {
                sourcesPage.Visibility = Visibility.Visible;
                sourcesPage.Bind(Settings.Sources);
            }
            DesktopModalHost.CloseFor(this);
            _ = SaveSourcesAsync();
            return;
        }
        if (SourcesPage is not null) SourcesPage.Visibility = Visibility.Collapsed;
        var section = key switch { "accounts" => AccountsSection, "search" => SearchSection, "quality" => QualitySection, "exclusions" => ExclusionSection, _ => MetadataSection };
        SettingsScroller.UpdateLayout();
        UpdateLayoutMetrics();
        SettingsScroller.ChangeView(null, Math.Max(0, SectionTop(section)), null, true);
    }
    private async Task SaveSourcesAsync()
    {
        try
        {
            await Settings.Sources.EnsureLoadedAsync();
            SourcesPage?.RefreshRows();
        }
        catch (Exception error)
        {
            NoticeOutlet.Post(this, MusicErrors.ErrorText(error), "music.sources");
        }
    }
    private void UpdateLayoutMetrics() { double next = Math.Max(0, SettingsScroller.ViewportHeight - MetadataSection.ActualHeight); if (Math.Abs(EndSpace.Height - next) >= 0.5) EndSpace.Height = next; }
    private void View_Loaded(object sender, RoutedEventArgs e) => UpdateLayoutMetrics();
    private void Settings_ViewportChanged(object sender, SizeChangedEventArgs e) => UpdateLayoutMetrics();
    public async Task SetActiveAsync(bool value)
    {
        if (active == value) return;
        active = value;
        if (!value) { CloseTransientModals(); await Accounts.DeactivateAsync(); await Settings.DeactivateSettingsAsync(); return; }
        try { await Settings.ActivateSettingsAsync(); preloadFailed = false; Bindings.Update(); if (active) await Accounts.ActivatePlatformSettingsAsync(); }
        catch (Exception error) { preloadFailed = true; Bindings.Update(); NoticeOutlet.Post(this, MusicErrors.ErrorText(error), "music.settings"); }
    }
    private void CloseTransientModals()
    {
        DesktopModalHost.CloseFor(this); DesktopModalHost.CloseFor(AccountsPanel); SourcesPage?.CloseTransientModals();
    }
    private async Task<bool> SaveAsync(string key, Func<Task> work)
    {
        var windowRoot = XamlRoot?.Content as UIElement;
        try { await work(); NoticeOutlet.Clear(windowRoot, key); return true; }
        catch (OperationCanceledException) { return false; }
        catch (Exception error) { if (!IsLoaded || !DesktopVisual.IsVisible(this) || MusicErrors.ErrorCode(error) == "COMMIT_UNKNOWN") NoticeOutlet.PostPersistent(windowRoot, MusicErrors.ErrorText(error), key); else NoticeOutlet.Post(this, MusicErrors.ErrorText(error), key, level: "error"); }
        return false;
    }
    private async void RetryPreload_Click(object sender, RoutedEventArgs e)
    {
        try { await Settings.PreloadLocalAsync(); preloadFailed = false; Bindings.Update(); NoticeOutlet.Clear(XamlRoot?.Content as UIElement, "music.settings"); }
        catch (Exception error) { preloadFailed = true; Bindings.Update(); NoticeOutlet.Post(this, MusicErrors.ErrorText(error), "music.settings"); }
    }
    private async void Import_Click(object sender, RoutedEventArgs e) => await SaveAsync("accounts.import", Accounts.ImportAccountsFileAsync);
    private async void Export_Click(object sender, RoutedEventArgs e) => await SaveAsync("accounts.export", Accounts.ExportAccountsFileAsync);
    private async void Choice_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (!active || !Settings.CanEdit || sender is not ComboBox { Tag: string key } box) return;
        string? value = box.SelectedValue as string ?? box.SelectedItem as string;
        if (value is null) return;
        string? previous = key switch { "catalog" => Settings.CatalogSourcePlatform, "quality" => Settings.PlaybackQualityRequest, _ => null };
        bool saved = await SaveAsync("music." + key, () => key switch
        {
            "catalog" => Settings.CatalogSourcePlatform == value ? Task.CompletedTask : Settings.SetCatalogSourceAsync(value),
            "quality" => Settings.PlaybackQualityRequest == value ? Task.CompletedTask : Settings.SetPlaybackQualityRequestAsync(value),
            _ => Task.CompletedTask
        });
        if (!saved && previous is not null) box.SelectedValue = previous;
    }
    private static string Key(object row) => row switch { MusicPlatformPriorityRow platform => platform.Platform, MusicQualityRow quality => quality.Key, _ => throw new InvalidOperationException() };
    private async void Priority_Move(object? sender, SettingsPriorityMoveEventArgs e)
    { if (sender is FrameworkElement { Tag: string section }) await SaveAsync("music.priority." + section, () => Settings.ChangePriorityAsync(section, Key(e.Source), Key(e.Target))); }
    private async void Priority_Toggle(object? sender, SettingsPriorityToggleEventArgs e)
    { if (sender is FrameworkElement { Tag: string section }) await SaveAsync("music.priority." + section, () => Settings.ChangePriorityAsync(section, Key(e.Item), enabled: e.Enabled)); }
    private void Advanced_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string kind }) return;
        advancedKind = kind;
        EnsureModalMaterialized(); DetachModalChrome(SearchAdvancedSurface);
        var current = kind == "songs" ? Settings.SongSearch : Settings.PlaylistSearch;
        SearchPages.Text = current.Pages.ToString(CultureInfo.InvariantCulture); SearchConcurrency.Text = current.Concurrency.ToString(CultureInfo.InvariantCulture); SearchCache.Text = current.CacheMinutes.ToString(CultureInfo.InvariantCulture);
        _ = DesktopModalHost.ShowSurfaceAsync(this, SearchAdvancedSurface, onOpened: () =>
        {
            SearchPages.Focus(FocusState.Programmatic);
            SearchPages.SelectAll();
        });
    }
    private async void SearchAdvanced_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Escape)
        {
            e.Handled = true;
            DesktopModalHost.CloseFor(this, SearchAdvancedSurface);
        }
        else if (e.Key == VirtualKey.Enter && e.OriginalSource is not Button)
        {
            e.Handled = true;
            await SaveSearchAdvancedAsync();
        }
    }
    private async void SearchAdvancedSave_Click(object sender, RoutedEventArgs e) => await SaveSearchAdvancedAsync();
    private async Task SaveSearchAdvancedAsync()
    {
        if (!int.TryParse(SearchPages.Text.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out int pages) || pages < 1 ||
            !int.TryParse(SearchConcurrency.Text.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out int concurrency) || concurrency < 1)
        {
            NoticeOutlet.Post(this, "单次请求页数和平台并发数须为正整数");
            return;
        }
        if (!int.TryParse(SearchCache.Text.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out int cache) || cache is < 1 or > 1440)
        {
            NoticeOutlet.Post(this, "缓存时长须为 1 到 1440 之间的整数（分钟）");
            return;
        }
        DesktopModalHost.CloseFor(this, SearchAdvancedSurface);
        await SaveAsync("music.search." + advancedKind, () => Settings.SaveSearchAdvancedAsync(advancedKind, pages, concurrency, cache));
    }
    private void EnsureModalMaterialized()
    {
        if (ModalStash is not null) return;
        FindName("ModalStash");
        Bindings.Update();
    }
    private void DetachModalChrome(FrameworkElement surface) => ModalStash.Children.Remove(surface);
    private void SearchAdvancedCancel_Click(object sender, RoutedEventArgs e) => DesktopModalHost.CloseFor(this, SearchAdvancedSurface);
    private void SearchAdvancedChrome_CloseRequested(object? sender, EventArgs e) => DesktopModalHost.CloseFor(this, SearchAdvancedSurface);
    private void ExclusionCancel_Click(object sender, RoutedEventArgs e) => DesktopModalHost.CloseFor(this, ExclusionPopupSurface);
    private void ExclusionChrome_CloseRequested(object? sender, EventArgs e) => DesktopModalHost.CloseFor(this, ExclusionPopupSurface);
    private async void AddExclusion_Click(object sender, RoutedEventArgs e)
    {
        EnsureModalMaterialized(); DetachModalChrome(ExclusionPopupSurface);
        ExclusionSong.SelectedItem = ExclusionProvider.SelectedItem = ExclusionPlatform.SelectedItem = null;
        await SaveAsync("music.exclusions.form", async () =>
        {
            await Settings.RefreshExclusionOptionsAsync();
            if (active && DesktopVisual.IsVisible(ExclusionAddButton))
                await DesktopModalHost.ShowSurfaceAsync(this, ExclusionPopupSurface, onOpened: () => ExclusionSong.Focus(FocusState.Programmatic));
        });
    }
    private async void AddExclusionConfirm_Click(object sender, RoutedEventArgs e)
    {
        if (ExclusionSong.SelectedItem is not MusicExclusionOption song || ExclusionProvider.SelectedItem is not MusicExclusionOption provider || ExclusionPlatform.SelectedItem is not MusicExclusionOption platform)
        {
            NoticeOutlet.Post(ExclusionPopupSurface, "请选择歌曲、音源和平台");
            return;
        }
        DesktopModalHost.CloseFor(this, ExclusionPopupSurface);
        await SaveAsync("music.exclusions", () => Settings.AddExclusionAsync(song, provider, platform));
    }
    private async void RestoreExclusion_Click(object sender, RoutedEventArgs e)
    { if (sender is Button { Tag: MusicSourceExclusionRow row }) await SaveAsync("music.exclusions", () => Settings.RestoreExclusionAsync(row)); }
}
