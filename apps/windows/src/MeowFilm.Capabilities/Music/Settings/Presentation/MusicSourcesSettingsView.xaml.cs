using System.Collections.Specialized;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class MusicSourcesSettingsView : UserControl
{
    public MusicSourcesSettingsController Settings { get; private set; } = null!;
    public MusicSourcesSettingsView() => InitializeComponent();
    public void Bind(MusicSourcesSettingsController settings)
    {
        if (Settings is not null) Settings.Items.CollectionChanged -= Changed;
        Settings = settings; settings.Items.CollectionChanged += Changed; Render();
    }
    private void Changed(object? sender, NotifyCollectionChangedEventArgs e) => Render();
    private void Render()
    {
        var rows = Settings.Items.Select(row => new ManagementRow(row.Key, row.Name, "", row.Enabled, Item: row)).ToArray();
        SourceList.SetRows(rows, rows.Length, rows.Select(row => row.Id), "");
    }
    private async Task SaveAsync(string key, Func<Task> work)
    {
        var windowRoot = XamlRoot?.Content as UIElement;
        try { await work(); NoticeOutlet.Clear(windowRoot, key); }
        catch (Exception error)
        {
            if (!IsLoaded || !DesktopVisual.IsVisible(this) || MusicErrors.ErrorCode(error) == "COMMIT_UNKNOWN") NoticeOutlet.PostPersistent(windowRoot, MusicErrors.ErrorText(error), key);
            else NoticeOutlet.Post(this, MusicErrors.ErrorText(error), key);
            throw;
        }
    }
    private async Task RunAsync(string key, Func<Task> work)
    {
        try { await SaveAsync(key, work); }
        catch (Exception) { /* SaveAsync owns the user-visible receipt. */ }
    }
    private async void Enabled_Click(object sender, RoutedEventArgs e) { if (sender is CheckBox { Tag: MusicSourceRow row } box) await RunAsync("music.source." + row.Key, () => Settings.SetEnabledAsync(row, box.IsChecked == true)); }
    private async void Check_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicSourceRow row }) await RunAsync("music.source.check", () => Settings.CheckAsync(row)); }
    private async void Remove_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicSourceRow row }) await RunAsync("music.source." + row.Key, () => Settings.RemoveAsync(row)); }
    private async void Update_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: MusicSourceRow row }) return;
        if (row.Kind == MusicSourceKind.Local)
        {
            string? path = await CapabilityFilePicker.OpenAsync(this, "更新音源", ".js");
            if (path is not null) await RunAsync("music.source." + row.Key, () => Settings.AddFileAsync(path, row.InstallationId));
        }
        else await RunAsync("music.source." + row.Key, () => Settings.UpdateAsync(row));
    }
    private async void Local_Click(object sender, RoutedEventArgs e)
    {
        string? path = await CapabilityFilePicker.OpenAsync(this, "添加音源", ".js");
        if (path is not null) await RunAsync("music.source.add", () => Settings.AddFileAsync(path));
    }
    private async void Network_Click(object sender, RoutedEventArgs e)
    {
        await RunAsync("music.source.add", async () => { await NetworkSourceDialogView.ShowAsync(this, "添加网络源", "", "", "添加", (name, address) => SaveAsync("music.source.add", () => Settings.AddNetworkAsync(name, address))); });
    }
    private async void Edit_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: MusicSourceRow row }) return;
        await RunAsync("music.source." + row.Key, async () =>
        {
            var view = new NetworkSourceDialogView { SourceName = row.Name, SourceAddress = row.Kind == MusicSourceKind.Network ? await Settings.ReadAddressAsync(row) ?? "" : "" };
            var result = await DesktopModalHost.ShowDialogAsync(this, new DesktopDialogRequest { Title = "编辑音源", Content = view, PrimaryButtonText = "保存", SecondaryButtonText = row.RollbackAvailable ? "回退" : "", CloseButtonText = "取消", OnPrimaryAsync = async () => { await SaveAsync("music.source." + row.Key, () => Settings.EditAsync(row, view.SourceName, view.SourceAddress)); return true; } });
            if (result == DesktopDialogResult.Secondary) await SaveAsync("music.source." + row.Key, () => Settings.RollbackAsync(row));
        });
    }
}
