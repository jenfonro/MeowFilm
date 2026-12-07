using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

public partial class FilmSettingsView
{
    private bool sourcesLoaded, sourcesBusy, sourcesFailed;
    private IReadOnlyDictionary<string, bool>? panInterception;
    public bool CanEditPanInterception => panInterception is not null && !sourcesBusy;
    public ObservableCollection<FilmSettingsCatRow> CatRows { get; } = [];
    public ObservableCollection<FilmSettingsVideoRow> VideoRows { get; } = [];
    public bool SourcesLoaded => sourcesLoaded;
    public bool SourcesBusy => sourcesBusy;
    public bool SourcesIdle => !sourcesBusy;
    public bool SourcesFailed => sourcesFailed;
    public bool CanEditSources => sourcesLoaded && !sourcesBusy;
    public bool CanDeleteCats => CanEditSources && CatRows.Any(row => row.Selected);
    public bool CanDeleteVideos => CanEditSources && VideoRows.Any(row => row.Selected);
    public bool CanDetectVideos => CanEditSources && VideoRows.Any(row => row.Selected) &&
        VideoRows.Where(row => row.Selected).All(row => row.CanDetect);

    private void SourceStateChanged()
    {
        foreach (string name in new[] { nameof(SourcesLoaded), nameof(SourcesBusy), nameof(SourcesIdle),
            nameof(SourcesFailed), nameof(CanEditSources),
            nameof(CanDeleteCats), nameof(CanDeleteVideos), nameof(CanDetectVideos),
            nameof(CanEditPanInterception) }) Changed(name);
    }

    private CheckBox[] PanInterceptionSwitches =>
        [BaiduInterception, QuarkInterception, UcInterception, TianyiInterception, YidongInterception];

    private void ReplacePanInterception(IReadOnlyDictionary<string, bool> saved)
    {
        panInterception = saved;
        foreach (var control in PanInterceptionSwitches) control.IsChecked = saved[(string)control.Tag];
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
        await RunSourcesAsync(async token =>
            ReplacePanInterception(await sources.SavePanInterceptionAsync(provider, enabled, token)));
        if (panInterception is not null) ReplacePanInterception(panInterception);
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
                sourcesFailed = true;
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

    private void ConfigureSourceLists()
    {
        CatsList.ShowToolbar = VideosList.ShowToolbar = false;
        CatsList.ShowBulkActions = VideosList.ShowBulkActions = false;
        CatsList.HorizontalAlignment = VideosList.HorizontalAlignment = HorizontalAlignment.Stretch;
        CatsList.SetColumns([
            new("名称", new(1, GridUnitType.Star), 88, Alignment: HorizontalAlignment.Left),
            new("类型", new(1, GridUnitType.Star), 64),
            new("启用", new(1, GridUnitType.Star), 52),
            new("状态", new(1, GridUnitType.Star), 76),
            new("修改时间", new(1, GridUnitType.Star), 128),
            new("更新状态", new(1, GridUnitType.Star), 76),
            new("操作", new(1, GridUnitType.Star), 196)]);
        VideosList.SetColumns([
            new("站源名称", new(1, GridUnitType.Star), 80, Alignment: HorizontalAlignment.Left),
            new("检测状态", new(1, GridUnitType.Star), 76),
            new("启用", new(1, GridUnitType.Star), 52),
            new("首页显示", new(1, GridUnitType.Star), 68),
            new("搜索启用", new(1, GridUnitType.Star), 68),
            new("操作", new(1, GridUnitType.Star), 148)]);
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
            () => { }, _ => { }, Cells: () => CatCells(row), CellsIdentity: row)).ToArray();
        var videos = VideoRows.Select(row => new ManagementRow(VideoId(row), row.Name, "", row.Enabled,
            () => { }, _ => { }, Cells: () => VideoCells(row), CellsIdentity: row)).ToArray();
        CatsList.SetRows(cats, cats.Length, cats.Select(row => row.Id), "暂无猫源");
        VideosList.SetRows(videos, videos.Length, videos.Select(row => row.Id), "暂无视频源");
        foreach (var row in CatRows) row.Selected = CatsList.Selected.Contains(row.Source.InstallationId);
        foreach (var row in VideoRows) row.Selected = VideosList.Selected.Contains(VideoId(row));
    }

    private static readonly string[] CatCellKeys =
    [
        "FilmSettings.Cat.Name", "FilmSettings.Cat.Type", "FilmSettings.Cat.Enabled",
        "FilmSettings.Cat.State", "FilmSettings.Cat.Modified", "FilmSettings.Cat.Update",
        "FilmSettings.Cat.Actions"
    ];
    private static readonly string[] VideoCellKeys =
    [
        "FilmSettings.Video.Name", "FilmSettings.Video.State", "FilmSettings.Video.Enabled",
        "FilmSettings.Video.Home", "FilmSettings.Video.Search", "FilmSettings.Video.Actions"
    ];

    private IReadOnlyList<FrameworkElement> LoadCellTemplates(string[] keys, FilmSettingsSourceRow row) =>
        keys.Select(key =>
        {
            var cell = (FrameworkElement)((DataTemplate)DesktopVisual.Resource(this, key)).LoadContent();
            cell.DataContext = row;
            return cell;
        }).ToArray();

    private IReadOnlyList<FrameworkElement> CatCells(FilmSettingsCatRow row) => LoadCellTemplates(CatCellKeys, row);
    private IReadOnlyList<FrameworkElement> VideoCells(FilmSettingsVideoRow row) => LoadCellTemplates(VideoCellKeys, row);

    private async void VideoAggregate_Click(object sender, RoutedEventArgs e)
    {
        if (sender is ToggleMenuFlyoutItem { Tag: FilmSourceKey key } && VideoRows.FirstOrDefault(row => row.Source.Key == key) is { } row)
            await SetAggregateImagesAsync(row);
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
        await RunSourcesAsync(async token =>
        {
            await sources.UpdateCatAsync(row.Source.InstallationId, path, token);
        }, "猫源更新完成");
    }

    private async void RestartCat_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: FilmSettingsCatRow row } anchor || !CurrentCat(anchor, row) || !row.CanRestart) return;
        await RunSourcesAsync(async token =>
            await sources.RestartCatAsync(row.Source.InstallationId, token), "猫源已重启");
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
        OpenPopup(anchor, row.Name + "：检测详情", row.Diagnostics, "关闭", () => Task.CompletedTask);
    }

    private async void DetectVideo_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: FilmSettingsVideoRow row } anchor && CurrentVideo(anchor, row) && row.CanDetect)
            await DetectVideosAsync([row]);
    }
    private async void DetectSelectedVideos_Click(object sender, RoutedEventArgs e)
    {
        if (CanDetectVideos) await DetectVideosAsync(VideoRows.Where(row => row.Selected).ToArray());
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
        if (CanDeleteVideos && sender is Button anchor) ConfirmDeleteVideos(anchor, VideoRows.Where(row => row.Selected).ToArray());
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
