using System.Collections.ObjectModel;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

public partial class FilmSettingsView
{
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
            catch (OperationCanceledException) { }
            catch (Exception error)
            {
                if (Active)
                {
                    if (loading && !sourcesLoaded) sourcesFailed = true;
                    if (!FilmPlaybackError.IsCancelled(error))
                        Notify(FilmPlaybackError.Message(error, "来源操作失败"));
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
            new("操作", new(1, GridUnitType.Star), 232)];
        private static readonly ManagementColumn[] VideoColumns = [
            new("站源名称", new(1.4, GridUnitType.Star), 100, Alignment: HorizontalAlignment.Left),
            new("检测状态", new(1.6, GridUnitType.Star), 184),
            new("启用", new(64, GridUnitType.Pixel), 60),
            new("首页显示", new(76, GridUnitType.Pixel), 72),
            new("搜索启用", new(76, GridUnitType.Pixel), 72),
            new("操作", new(172, GridUnitType.Pixel), 168)];

        private readonly HashSet<Grid> catRowGrids = [];
        private readonly HashSet<Grid> videoRowGrids = [];
        private async void ConfigureCat_Click(object sender, RoutedEventArgs e)
        {
            if (!Active || section != "cats" || !CanEditSources || sender is not MenuFlyoutItem { Tag: string installationId }) return;
            try
            {
                var result = await FilmCatConfigLauncher.OpenAsync(sources, installationId);
                if (!result.Launched) Notify(result.ErrorMessage ?? "无法打开配置页");
            }
            catch (Exception ex)
            {
                Notify(FilmPlaybackError.Message(ex, "无法打开配置页"));
            }
        }

        private void CatRow_Loaded(object sender, RoutedEventArgs e) { if (CatsList is null) return; if (sender is Grid grid) { grid.Unloaded -= CatRow_Unloaded; grid.Unloaded += CatRow_Unloaded; catRowGrids.Add(grid); SyncRow(grid, CatsList, CatColumns); } }
        private void VideoRow_Loaded(object sender, RoutedEventArgs e) { if (VideosList is null) return; if (sender is Grid grid) { grid.Unloaded -= VideoRow_Unloaded; grid.Unloaded += VideoRow_Unloaded; videoRowGrids.Add(grid); SyncRow(grid, VideosList, VideoColumns); } }
        private void CatRow_Unloaded(object sender, RoutedEventArgs e) { if (sender is Grid grid && !grid.IsLoaded) catRowGrids.Remove(grid); }
        private void VideoRow_Unloaded(object sender, RoutedEventArgs e) { if (sender is Grid grid && !grid.IsLoaded) videoRowGrids.Remove(grid); }
        private bool? catsWide, videosWide;
        private void SourceList_SizeChanged(object sender, SizeChangedEventArgs e)
        {
            var list = (ManagementList)sender;
            if (list != CatsList && list != VideosList) return;
            var definitions = list == CatsList ? CatColumns : VideoColumns;
            var grids = list == CatsList ? catRowGrids : videoRowGrids;
            bool wide = e.NewSize.Width >= 720;
            ref bool? previousWide = ref (list == CatsList ? ref catsWide : ref videosWide);
            if (previousWide != wide)
            {
                previousWide = wide;
                list.SetColumns(wide || list == VideosList ? definitions : definitions.Select(column => column with
                {
                    Width = new GridLength(1, GridUnitType.Star), MinWidth = 0
                }).ToArray());
            }
            foreach (var grid in grids.ToArray()) SyncRow(grid, list, definitions);
        }
        private void SyncRow(Grid grid, ManagementList list, ManagementColumn[] definitions)
        {
            bool wide = list.ActualWidth >= 720;
            for (int i = 0; i < grid.ColumnDefinitions.Count; i++)
            {
                var column = grid.ColumnDefinitions[i];
                column.Width = wide || list == VideosList ? definitions[i].Width : new GridLength(1, GridUnitType.Star);
                column.MinWidth = wide || list == VideosList ? definitions[i].MinWidth : 0;
            }
        }

        private void ConfigureCatsList()
        {
            if (CatsList is null) return;
            CatsList.ShowToolbar = false;
            CatsList.ShowBulkActions = false;
            CatsList.HorizontalAlignment = HorizontalAlignment.Stretch;
            CatsList.SetColumns(CatColumns);
            CatsList.SelectionChanged += () =>
            {
                foreach (var row in CatRows) row.Selected = CatsList.Selected.Contains(row.Source.InstallationId);
                SourceStateChanged();
            };
        }
        private void ConfigureVideosList()
        {
            if (VideosList is null) return;
            VideosList.ShowToolbar = false;
            VideosList.ShowBulkActions = false;
            VideosList.HorizontalAlignment = HorizontalAlignment.Stretch;
            VideosList.SetColumns(VideoColumns);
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
                catch (Exception error)
                {
                    if (Active && !FilmPlaybackError.IsCancelled(error))
                        Notify(FilmPlaybackError.Message(error, "排序保存失败"));
                }
            };
        }

        private static string VideoId(FilmSettingsVideoRow row) => System.Text.Json.JsonSerializer.Serialize(row.Source.Key);
        private void RenderSourceLists()
        {
            if (CatsList is not null)
            {
                var cats = CatRows.Select(row => new ManagementRow(row.Source.InstallationId, row.Name, "", row.Enabled,
                    () => { }, _ => { }, Item: row)).ToArray();
                CatsList.SetRows(cats, cats.Length, cats.Select(row => row.Id), "暂无猫源");
                foreach (var row in CatRows) row.Selected = CatsList.Selected.Contains(row.Source.InstallationId);
            }
            if (VideosList is not null)
            {
                var videos = VideoRows.Select(row => new ManagementRow(VideoId(row), row.Name, "", row.Enabled,
                    () => { }, _ => { }, Item: row)).ToArray();
                VideosList.SetRows(videos, videos.Length, videos.Select(row => row.Id), "暂无视频源");
                foreach (var row in VideoRows) row.Selected = VideosList.Selected.Contains(VideoId(row));
            }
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
            if (!Active || section != "videos" || !CanEditSources || !VideoRows.Contains(row) || !row.CanToggleAggregate) return;
            await RunSourcesAsync(token => sources.SaveVideoOptionsAsync(
                row.Source.Key, row.Source.Options with { AggregateImages = !row.AggregateImages }, cancellationToken: token), "聚合图片来源已保存");
        }

        private Task SaveVideoOrderAsync(IReadOnlyList<FilmSourceKey> order) =>
            RunSourcesAsync(token => sources.ReorderVideosAsync(order, token), "排序已保存");

        private void VideoStatus_Click(object sender, RoutedEventArgs e)
        {
            if (sender is not FrameworkElement { DataContext: FilmSettingsVideoRow row } anchor ||
                !row.HasDetection) return;
            OpenPopup(anchor, row.Name + "：检测详情", row.Diagnostics, row.CanDetect ? "重新检测" : null,
                row.CanDetect ? () => DetectVideosAsync([row]) : null);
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
            return RunSourcesAsync(async token =>
            {
                using var slots = new SemaphoreSlim(3);
                await Task.WhenAll(rows.Where(row => row.CanDetect).Select(async row =>
                {
                    await slots.WaitAsync(token);
                    try
                    {
                        if (!Active || section != "videos") return;
                        row.SetDetecting(true);
                        await sources.DetectAsync(row.Source.Key, token);
                        if (sources.Videos.FirstOrDefault(video => video.Key == row.Source.Key) is { } detected)
                            row.Update(detected, sources.Cats.Any(cat => cat.InstallationId == detected.Key.InstallationId && cat.CanDetect));
                        row.SetDetecting(false);
                    }
                    catch (Exception error) when (FilmPlaybackError.IsCancelled(error)) { }
                    catch (Exception error) { if (Active) Notify(FilmPlaybackError.Message(error, "视频源检测失败")); }
                    finally { row.SetDetecting(false); slots.Release(); }
                }));
            });
        }

        private async void VideoOrder_Click(object sender, RoutedEventArgs e)
        {
            if (!Active || section != "videos" || !CanEditSources || popupLifetime is not null ||
                sender is not MenuFlyoutItem { Tag: FilmSourceKey key } ||
                VideoRows.FirstOrDefault(row => row.Source.Key == key) is not { } row) return;
            using var lifetime = new CancellationTokenSource();
            popupLifetime = lifetime;
            var field = new TextBox { Header = "排序", Text = row.Source.Order.ToString() };
            try
            {
                await DesktopModalHost.ShowDialogAsync(this, new DesktopDialogRequest
                {
                    Title = row.Name, Content = field, PrimaryButtonText = "保存", CloseButtonText = "取消",
                    OnPrimaryAsync = async () =>
                    {
                        if (!int.TryParse(field.Text, out int order)) { Notify("请输入整数"); return false; }
                        await RunSourcesAsync(token => sources.SaveVideoOptionsAsync(key, row.Source.Options, order, token), "排序已保存");
                        return true;
                    }
                }, lifetime.Token);
            }
            catch (OperationCanceledException) { }
            finally { if (ReferenceEquals(popupLifetime, lifetime)) popupLifetime = null; }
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
