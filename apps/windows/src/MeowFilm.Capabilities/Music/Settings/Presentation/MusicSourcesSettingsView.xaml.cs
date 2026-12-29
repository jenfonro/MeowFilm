using System.Collections.Specialized;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class MusicSourcesSettingsView : UserControl
{
    private readonly HashSet<FrameworkElement> compactLists = [];
    private bool compact;
    private bool narrow;
    private readonly HashSet<Grid> rowGrids = [];
    private MusicSourceRow? editing;
    private bool savingNetwork, savingEdit;
    public MusicSourcesSettingsController Settings { get; private set; } = null!;
    public MusicSourcesSettingsView()
    {
        InitializeComponent(); ModalStash.Children.Clear();
        SourceList.SelectionChanged += () => Settings.SetSelectedSources(SourceList.Selected.ToArray());
        SetColumns();
    }
    internal void Bind(MusicSourcesSettingsController settings)
    {
        if (Settings is not null) Settings.Items.CollectionChanged -= Changed;
        Settings = settings; settings.Items.CollectionChanged += Changed; Bindings.Update(); Render();
    }
    private void Changed(object? sender, NotifyCollectionChangedEventArgs e) => Render();
    internal void RefreshRows() => Render();
    private void Render()
    {
        var rows = Settings.Items.Select(row => new ManagementRow(row.Key, row.Name, "", row.Enabled, Item: row)).ToArray();
        SourceList.SetRows(rows, rows.Length, rows.Select(row => row.Id), "");
    }
    private ManagementColumn[] columns = [];
    private void SetColumns()
    {
        var star = new GridLength(1, GridUnitType.Star);
        columns = [
            new("启用", narrow ? new(56) : new(64)),
            new("名称", star, 120, Alignment: HorizontalAlignment.Left),
            new("类型", new(64)),
            new("状态", new(100)),
            new("平台", compact ? new(0) : new(304)),
            new("操作", new(208))
        ];
        SourceList.SetColumns(columns);
    }
    private void View_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        bool next = e.NewSize.Width < 1000, nextNarrow = e.NewSize.Width < 720;
        if (compact == next && narrow == nextNarrow) return; compact = next; narrow = nextNarrow; SetColumns();
        foreach (var grid in rowGrids) UpdateRowColumns(grid);
        foreach (var list in compactLists) list.Visibility = compact && (list.DataContext as MusicSourceRow)?.HasPlatforms == true ? Visibility.Visible : Visibility.Collapsed;
    }
    private void CompactPlatforms_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement element) return;
        element.Unloaded -= CompactPlatforms_Unloaded; element.Unloaded += CompactPlatforms_Unloaded;
        element.DataContextChanged -= CompactPlatforms_DataContextChanged; element.DataContextChanged += CompactPlatforms_DataContextChanged;
        compactLists.Add(element);
        element.Visibility = compact && (element.DataContext as MusicSourceRow)?.HasPlatforms == true ? Visibility.Visible : Visibility.Collapsed;
    }
    private void CompactPlatforms_Unloaded(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement element || element.IsLoaded) return;
        element.DataContextChanged -= CompactPlatforms_DataContextChanged;
        compactLists.Remove(element);
    }
    private void CompactPlatforms_DataContextChanged(FrameworkElement sender, DataContextChangedEventArgs args) =>
        sender.Visibility = compact && args.NewValue is MusicSourceRow { HasPlatforms: true } ? Visibility.Visible : Visibility.Collapsed;
    private void SourceRow_Loaded(object sender, RoutedEventArgs e) { if (sender is Grid grid) { grid.Unloaded -= SourceRow_Unloaded; grid.Unloaded += SourceRow_Unloaded; rowGrids.Add(grid); UpdateRowColumns(grid); } }
    private void SourceRow_Unloaded(object sender, RoutedEventArgs e) { if (sender is Grid grid && !grid.IsLoaded) rowGrids.Remove(grid); }
    private void UpdateRowColumns(Grid grid)
    {
        SourceList.ApplyRowColumns(grid, columns);
        if (grid.Children.OfType<FrameworkElement>().FirstOrDefault(item => Grid.GetColumn(item) == 4) is { } platforms)
            platforms.Visibility = compact ? Visibility.Collapsed : Visibility.Visible;
    }
    private async Task SaveAsync(string key, Func<Task> work)
    {
        var windowRoot = XamlRoot?.Content as UIElement;
        try { await work(); NoticeOutlet.Clear(windowRoot, key); }
        catch (OperationCanceledException) { throw; }
        catch (Exception error)
        {
            string? code = MusicErrors.ErrorCode(error);
            string text = code == "CORRUPT_STORAGE" ? "存储损坏" : MusicErrors.ErrorText(error);
            if (!IsLoaded || !DesktopVisual.IsVisible(this) || code == "COMMIT_UNKNOWN") NoticeOutlet.PostPersistent(windowRoot, text, key);
            else NoticeOutlet.Post(this, text, key);
            throw;
        }
    }
    private async Task<bool> RunAsync(string key, Func<Task> action) { try { await SaveAsync(key, action); return true; } catch (OperationCanceledException) { return false; } catch { return false; } }
    private async void SourceEnabled_Click(object sender, RoutedEventArgs e)
    { if (sender is CheckBox box && (box.Tag as MusicSourceRow ?? box.DataContext as MusicSourceRow) is { } row) { await RunAsync("music.sources", () => Settings.SetEnabledAsync(row, box.IsChecked == true)); box.IsChecked = Settings.Items.FirstOrDefault(item => item.Key == row.Key)?.Enabled ?? row.Enabled; } }
    private async void Check_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicSourceRow row }) await RunAsync("music.sources", () => Settings.CheckAsync(row)); }
    private async void RecoverRuntime_Click(object sender, RoutedEventArgs e) => await RunAsync("music.sources", Settings.RecoverRuntimeAsync);
    private async void CheckSelected_Click(object sender, RoutedEventArgs e) => await RunAsync("music.sources", Settings.CheckSelectedAsync);
    private async void RemoveSelected_Click(object sender, RoutedEventArgs e) => await RunAsync("music.sources", Settings.RemoveSelectedAsync);
    private async void Remove_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicSourceRow row }) await RunAsync("music.sources", () => Settings.RemoveAsync(row)); }
    private async void Update_Click(object sender, RoutedEventArgs e)
    { if (sender is Button { Tag: MusicSourceRow row }) await RunAsync("music.sources", async () => { if (row.Kind == MusicSourceKind.Local) { string? path = await CapabilityFilePicker.OpenAsync(this, "更新音源", ".js"); if (path is not null) await Settings.AddFileAsync(path, row.InstallationId); } else await Settings.UpdateAsync(row); }); }
    private async void ImportLocal_Click(object sender, RoutedEventArgs e)
    {
        await RunAsync("music.sources", async () =>
        {
            var paths = await CapabilityFilePicker.OpenMultipleAsync(this, "添加音源", ".js");
            if (paths is null) return;
            foreach (string path in paths) await Settings.AddFileAsync(path);
        });
    }
    private async void ImportNetwork_Click(object sender, RoutedEventArgs e) { NetworkName.Text = NetworkAddress.Text = ""; await DesktopModalHost.ShowSurfaceAsync(this, NetworkPopupSurface, onOpened: () => NetworkName.Focus(FocusState.Programmatic)); }
    private void NetworkCancel_Click(object sender, RoutedEventArgs e) => DesktopModalHost.CloseFor(this, NetworkPopupSurface);
    private async void Download_Click(object sender, RoutedEventArgs e)
    {
        if (savingNetwork) return;
        savingNetwork = true; DesktopButton.SetIsBusy(NetworkAddButton, true);
        try
        {
            if (await RunAsync("music.sources", () => Settings.AddNetworkAsync(NetworkName.Text, NetworkAddress.Text)))
                DesktopModalHost.CloseFor(this, NetworkPopupSurface);
        }
        finally { savingNetwork = false; DesktopButton.SetIsBusy(NetworkAddButton, false); }
    }
    private async void Edit_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: MusicSourceRow row }) return;
        editing = row; EditName.Text = row.Name; EditAddress.Text = ""; EditSave.IsEnabled = EditName.Text.Trim().Length > 0; if (row.Kind == MusicSourceKind.Network && !await RunAsync("music.sources", async () => EditAddress.Text = await Settings.ReadAddressAsync(row) ?? "")) return;
        EditAddressPanel.Visibility = row.Kind == MusicSourceKind.Network ? Visibility.Visible : Visibility.Collapsed;
        EditRollback.IsEnabled = row.RollbackAvailable; await DesktopModalHost.ShowSurfaceAsync(this, EditPopupSurface, onOpened: () => EditName.Focus(FocusState.Programmatic));
    }
    private void EditName_TextChanged(object sender, TextChangedEventArgs e) => EditSave.IsEnabled = EditName.Text.Trim().Length > 0;
    private async void EditSave_Click(object sender, RoutedEventArgs e)
    {
        if (savingEdit) return;
        var row = editing;
        savingEdit = true; DesktopButton.SetIsBusy(EditSave, true);
        try
        {
            if (row is not null && await RunAsync("music.sources", () => Settings.EditAsync(row, EditName.Text, EditAddress.Text)))
                DesktopModalHost.CloseFor(this, EditPopupSurface);
        }
        finally { savingEdit = false; DesktopButton.SetIsBusy(EditSave, false); }
    }
    private async void EditRollback_Click(object sender, RoutedEventArgs e)
    { var row = editing; DesktopModalHost.CloseFor(this, EditPopupSurface); if (row is not null) await RunAsync("music.sources", () => Settings.RollbackAsync(row)); }
    private void EditCancel_Click(object sender, RoutedEventArgs e) => DesktopModalHost.CloseFor(this, EditPopupSurface);
    internal void CloseTransientModals() { DesktopModalHost.CloseFor(this, NetworkPopupSurface); DesktopModalHost.CloseFor(this, EditPopupSurface); }
    private void View_Loaded(object sender, RoutedEventArgs e) => Bindings.Update();
    private void View_Unloaded(object sender, RoutedEventArgs e) { if (!IsLoaded) CloseTransientModals(); }
}
