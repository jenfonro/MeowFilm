using System.Globalization;
using Windows.Foundation;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class MusicSettingsView : UserControl
{
    public MusicSettingsPageController Settings { get; }
    public MusicAccountsController Accounts { get; }
    private bool active;
    private string advancedKind = "songs";
    private static readonly (string Id, string Label)[] SectionKeys = [("accounts", "账号与平台"), ("search", "搜索"), ("quality", "音质"), ("metadata", "歌词与封面"), ("sources", "音源")];
    internal string CurrentSectionKey { get; private set; } = "accounts";
    internal object[] DescribeDebugTabs() => DesktopDebugTabs.FromDefinitions(SectionKeys, CurrentSectionKey, "settings-section").ToArray();

    public MusicSettingsView(MusicSettingsPageController settings, MusicAccountsController accounts)
    {
        Settings = settings; Accounts = accounts;
        InitializeComponent();
        ModalStash.Children.Clear();
        AccountsPanel.Bind(accounts);
        SourcesPage.Bind(settings.Sources);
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
    private void SelectSection(string key)
    {
        CurrentSectionKey = key;
        foreach (var button in SettingsNavigation.Children.OfType<RadioButton>()) button.IsChecked = (button.Tag as string) == (key == "exclusions" ? "quality" : key);
        bool sources = key == "sources";
        SettingsScroller.Visibility = sources ? Visibility.Collapsed : Visibility.Visible;
        SourcesPage.Visibility = sources ? Visibility.Visible : Visibility.Collapsed;
        if (sources) { DesktopModalHost.CloseFor(this); return; }
        var section = key switch { "accounts" => AccountsSection, "search" => SearchSection, "quality" => QualitySection, "exclusions" => ExclusionSection, _ => MetadataSection };
        UpdateLayoutMetrics();
        SettingsScroller.UpdateLayout();
        double offset = section.TransformToVisual((UIElement)SettingsScroller.Content).TransformPoint(new Point()).Y;
        if (key == "exclusions") offset = ExclusionSection.TransformToVisual((UIElement)SettingsScroller.Content).TransformPoint(new Point()).Y;
        SettingsScroller.ChangeView(null, Math.Max(0, offset), null, true);
    }
    private void UpdateLayoutMetrics() { double width = Math.Min(1248, Math.Max(0, SettingsScroller.ViewportWidth)); if (width > 0 && (double.IsNaN(SectionsStack.Width) || Math.Abs(SectionsStack.Width - width) > 0.5)) SectionsStack.Width = width; EndSpace.Height = Math.Max(0, SettingsScroller.ViewportHeight - MetadataSection.ActualHeight); }
    private void View_Loaded(object sender, RoutedEventArgs e) => UpdateLayoutMetrics();
    private void View_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateLayoutMetrics();
    private void Settings_ViewportChanged(object sender, SizeChangedEventArgs e) => UpdateLayoutMetrics();
    public async Task SetActiveAsync(bool value)
    {
        if (active == value) return;
        active = value;
        if (!value) { CloseTransientModals(); await Accounts.DeactivateAsync(); await Settings.DeactivateSettingsAsync(); return; }
        try { await Settings.ActivateSettingsAsync(); if (active) await Accounts.ActivatePlatformSettingsAsync(); }
        catch (Exception error) { NoticeOutlet.Post(this, MusicErrors.ErrorText(error), "music.settings"); }
    }
    private void CloseTransientModals()
    {
        DesktopModalHost.CloseFor(this); DesktopModalHost.CloseFor(AccountsPanel); SourcesPage.CloseTransientModals();
    }
    private async Task SaveAsync(string key, Func<Task> work)
    {
        var windowRoot = XamlRoot?.Content as UIElement;
        try { await work(); NoticeOutlet.Clear(windowRoot, key); }
        catch (Exception error) { if (!IsLoaded || !DesktopVisual.IsVisible(this) || MusicErrors.ErrorCode(error) == "COMMIT_UNKNOWN") NoticeOutlet.PostPersistent(windowRoot, MusicErrors.ErrorText(error), key); else NoticeOutlet.Post(this, MusicErrors.ErrorText(error), key); }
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
            _ => Task.CompletedTask
        });
    }
    private async void Color_Committed(object? sender, ColorSelectionEventArgs e)
    { if (sender is FrameworkElement { Tag: string key }) await SaveAsync("music." + key, () => Settings.SetDesktopLyricsAsync(key, e.Value)); }
    private async void OnlineLyrics_Click(object sender, RoutedEventArgs e)
    { if (sender is CheckBox box && box.IsChecked == true != Settings.OnlineLyricsEnabled) await SaveAsync("music.onlineLyrics", () => Settings.SetOnlineLyricsAsync(box.IsChecked == true)); }
    private static string Key(object row) => row switch { MusicPlatformPriorityRow platform => platform.Platform, MusicQualityRow quality => quality.Key, _ => throw new InvalidOperationException() };
    private async void Priority_Move(object? sender, SettingsPriorityMoveEventArgs e)
    { if (sender is FrameworkElement { Tag: string section }) await SaveAsync("music.priority." + section, () => Settings.ChangePriorityAsync(section, Key(e.Source), Key(e.Target))); }
    private async void Priority_Toggle(object? sender, SettingsPriorityToggleEventArgs e)
    { if (sender is FrameworkElement { Tag: string section }) await SaveAsync("music.priority." + section, () => Settings.ChangePriorityAsync(section, Key(e.Item), enabled: e.Enabled)); }
    private void Advanced_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string kind }) return;
        advancedKind = kind;
        var current = kind == "songs" ? Settings.SongSearch : Settings.PlaylistSearch;
        SearchPages.Text = current.Pages.ToString(CultureInfo.InvariantCulture); SearchConcurrency.Text = current.Concurrency.ToString(CultureInfo.InvariantCulture); SearchCache.Text = current.CacheMinutes.ToString(CultureInfo.InvariantCulture);
        _ = DesktopModalHost.ShowSurfaceAsync(this, SearchAdvancedSurface);
    }
    private async void SearchAdvancedSave_Click(object sender, RoutedEventArgs e)
    {
        var current = advancedKind == "songs" ? Settings.SongSearch : Settings.PlaylistSearch;
        int pages = int.TryParse(SearchPages.Text, NumberStyles.None, CultureInfo.InvariantCulture, out var p) ? p : current.Pages;
        int concurrency = int.TryParse(SearchConcurrency.Text, NumberStyles.None, CultureInfo.InvariantCulture, out var c) ? c : current.Concurrency;
        int cache = int.TryParse(SearchCache.Text, NumberStyles.None, CultureInfo.InvariantCulture, out var m) ? m : current.CacheMinutes;
        DesktopModalHost.CloseFor(this, SearchAdvancedSurface);
        await SaveAsync("music.search." + advancedKind, () => Settings.SaveSearchAdvancedAsync(advancedKind, pages, concurrency, cache));
    }
    private void SearchAdvancedCancel_Click(object sender, RoutedEventArgs e) => DesktopModalHost.CloseFor(this, SearchAdvancedSurface);
    private void ExclusionCancel_Click(object sender, RoutedEventArgs e) => DesktopModalHost.CloseFor(this, ExclusionPopupSurface);
    private async void ClearHistory_Click(object sender, RoutedEventArgs e) => await SaveAsync("music.searchHistory", Settings.ClearSearchHistoryAsync);
    private async void AddExclusion_Click(object sender, RoutedEventArgs e) => await DesktopModalHost.ShowSurfaceAsync(this, ExclusionPopupSurface);
    private async void AddExclusionConfirm_Click(object sender, RoutedEventArgs e)
    {
        if (ExclusionSong.SelectedItem is MusicExclusionOption song && ExclusionProvider.SelectedItem is MusicExclusionOption provider && ExclusionPlatform.SelectedItem is MusicExclusionOption platform)
        { DesktopModalHost.CloseFor(this, ExclusionPopupSurface); await SaveAsync("music.exclusions", () => Settings.AddExclusionAsync(song, provider, platform)); }
    }
    private async void RestoreExclusion_Click(object sender, RoutedEventArgs e)
    { if (sender is Button { Tag: MusicSourceExclusionRow row }) await SaveAsync("music.exclusions", () => Settings.RestoreExclusionAsync(row)); }
}
