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
    private void Render()
    {
        var rows = Settings.Items.Select(row => new ManagementRow(row.Key, row.Name, "", row.Enabled, Item: row)).ToArray();
        SourceList.SetRows(rows, rows.Length, rows.Select(row => row.Id), "");
    }
    private void SetColumns() => SourceList.SetColumns([
        new("启用", new(1, GridUnitType.Star), narrow ? 0 : 52), new("名称", new(1, GridUnitType.Star), narrow ? 0 : 96, Alignment: HorizontalAlignment.Left),
        new("类型", new(1, GridUnitType.Star), narrow ? 0 : 56), new("状态", new(1, GridUnitType.Star), narrow ? 0 : 76),
        new("平台", compact ? new(0) : new(1, GridUnitType.Star), compact ? 0 : narrow ? 0 : 312, MaxWidth: compact ? 0 : double.PositiveInfinity), new("操作", new(1, GridUnitType.Star), narrow ? 0 : 204)
    ]);
    private void View_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        bool next = e.NewSize.Width < 1000, nextNarrow = e.NewSize.Width < 720;
        if (compact == next && narrow == nextNarrow) return; compact = next; narrow = nextNarrow; SetColumns();
        foreach (var grid in rowGrids) UpdateRowColumns(grid, compact, narrow);
        foreach (var list in compactLists) list.Visibility = compact ? Visibility.Visible : Visibility.Collapsed;
    }
    private void CompactPlatforms_Loaded(object sender, RoutedEventArgs e)
    { if (sender is FrameworkElement element) { element.Unloaded -= CompactPlatforms_Unloaded; element.Unloaded += CompactPlatforms_Unloaded; compactLists.Add(element); element.Visibility = compact ? Visibility.Visible : Visibility.Collapsed; } }
    private void CompactPlatforms_Unloaded(object sender, RoutedEventArgs e) { if (sender is FrameworkElement element && !element.IsLoaded) compactLists.Remove(element); }
    private void SourceRow_Loaded(object sender, RoutedEventArgs e) { if (sender is Grid grid) { grid.Unloaded -= SourceRow_Unloaded; grid.Unloaded += SourceRow_Unloaded; rowGrids.Add(grid); UpdateRowColumns(grid, compact, narrow); } }
    private void SourceRow_Unloaded(object sender, RoutedEventArgs e) { if (sender is Grid grid && !grid.IsLoaded) rowGrids.Remove(grid); }
    private void UpdateRowColumns(Grid grid, bool isCompact, bool isNarrow)
    { for (int i = 0; i < grid.ColumnDefinitions.Count; i++) { var column = grid.ColumnDefinitions[i]; column.MinWidth = isCompact && i == 4 || isNarrow ? 0 : new[] {52d,96d,56d,76d,312d,204d}[i]; column.Width = isCompact && i == 4 ? new(0) : new(1, GridUnitType.Star); column.MaxWidth = isCompact && i == 4 ? 0 : double.PositiveInfinity; } if (grid.Children.OfType<ContentPresenter>().FirstOrDefault(item => Grid.GetColumn(item) == 4) is { } platforms) platforms.Visibility = isCompact ? Visibility.Collapsed : Visibility.Visible; }
    private async Task SaveAsync(string key, Func<Task> work)
    { var windowRoot = XamlRoot?.Content as UIElement; try { await work(); NoticeOutlet.Clear(windowRoot, key); } catch (Exception error) { if (!IsLoaded || !DesktopVisual.IsVisible(this) || MusicErrors.ErrorCode(error) == "COMMIT_UNKNOWN") NoticeOutlet.PostPersistent(windowRoot, MusicErrors.ErrorText(error), key); else NoticeOutlet.Post(this, MusicErrors.ErrorText(error), key); throw; } }
    private async Task<bool> RunAsync(string key, Func<Task> action) { try { await SaveAsync(key, action); return true; } catch { return false; } }
    private async void SourceEnabled_Click(object sender, RoutedEventArgs e)
    { if (sender is CheckBox box && (box.Tag as MusicSourceRow ?? box.DataContext as MusicSourceRow) is { } row) { await RunAsync("music.sources", () => Settings.SetEnabledAsync(row, box.IsChecked == true)); box.IsChecked = Settings.Items.FirstOrDefault(item => item.Key == row.Key)?.Enabled ?? row.Enabled; } }
    private async void Check_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicSourceRow row }) await RunAsync("music.sources", () => Settings.CheckAsync(row)); }
    private async void CheckSelected_Click(object sender, RoutedEventArgs e) => await RunAsync("music.sources", Settings.CheckSelectedAsync);
    private async void RemoveSelected_Click(object sender, RoutedEventArgs e) => await RunAsync("music.sources", Settings.RemoveSelectedAsync);
    private async void Remove_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: MusicSourceRow row }) await RunAsync("music.sources", () => Settings.RemoveAsync(row)); }
    private async void Update_Click(object sender, RoutedEventArgs e)
    { if (sender is Button { Tag: MusicSourceRow row }) { if (row.Kind == MusicSourceKind.Local) { string? path = await CapabilityFilePicker.OpenAsync(this, "更新音源", ".js"); if (path is not null) await RunAsync("music.sources", () => Settings.AddFileAsync(path, row.InstallationId)); } else await RunAsync("music.sources", () => Settings.UpdateAsync(row)); } }
    private async void ImportLocal_Click(object sender, RoutedEventArgs e)
    { string? path = await CapabilityFilePicker.OpenAsync(this, "添加音源", ".js"); if (path is not null) await RunAsync("music.sources", () => Settings.AddFileAsync(path)); }
    private async void ImportNetwork_Click(object sender, RoutedEventArgs e) { NetworkName.Text = NetworkAddress.Text = ""; await DesktopModalHost.ShowSurfaceAsync(this, NetworkPopupSurface); }
    private void NetworkCancel_Click(object sender, RoutedEventArgs e) => DesktopModalHost.CloseFor(this, NetworkPopupSurface);
    private async void Download_Click(object sender, RoutedEventArgs e)
    { if (await RunAsync("music.sources", () => Settings.AddNetworkAsync(NetworkName.Text, NetworkAddress.Text))) DesktopModalHost.CloseFor(this, NetworkPopupSurface); }
    private async void Edit_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: MusicSourceRow row }) return;
        editing = row; EditName.Text = row.Name; EditAddress.Text = ""; EditSave.IsEnabled = EditName.Text.Trim().Length > 0; if (row.Kind == MusicSourceKind.Network && !await RunAsync("music.sources", async () => EditAddress.Text = await Settings.ReadAddressAsync(row) ?? "")) return;
        EditAddressPanel.Visibility = row.Kind == MusicSourceKind.Network ? Visibility.Visible : Visibility.Collapsed;
        EditRollback.IsEnabled = row.RollbackAvailable; await DesktopModalHost.ShowSurfaceAsync(this, EditPopupSurface);
    }
    private void EditName_TextChanged(object sender, TextChangedEventArgs e) => EditSave.IsEnabled = EditName.Text.Trim().Length > 0;
    private async void EditSave_Click(object sender, RoutedEventArgs e)
    { var row = editing; DesktopModalHost.CloseFor(this, EditPopupSurface); if (row is not null) await RunAsync("music.sources", () => Settings.EditAsync(row, EditName.Text, EditAddress.Text)); }
    private async void EditRollback_Click(object sender, RoutedEventArgs e)
    { var row = editing; DesktopModalHost.CloseFor(this, EditPopupSurface); if (row is not null) await RunAsync("music.sources", () => Settings.RollbackAsync(row)); }
    private void EditCancel_Click(object sender, RoutedEventArgs e) => DesktopModalHost.CloseFor(this, EditPopupSurface);
    internal void CloseTransientModals() { DesktopModalHost.CloseFor(this, NetworkPopupSurface); DesktopModalHost.CloseFor(this, EditPopupSurface); }
    private void View_Loaded(object sender, RoutedEventArgs e) => Bindings.Update();
    private void View_Unloaded(object sender, RoutedEventArgs e) { if (!IsLoaded) CloseTransientModals(); }
}
