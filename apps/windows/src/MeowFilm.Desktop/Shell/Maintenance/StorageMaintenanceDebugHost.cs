using System.Text.Json;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml.Media.Imaging;
using MeowFilm.Core.Debug;
using MeowFilm.Threading;

namespace MeowFilm.Desktop;

public sealed class StorageMaintenanceDebugHost : IDebugShellHost
{
    private readonly StorageMaintenanceSurface surface;
    private readonly DesktopWindow window;
    private readonly Func<string, JsonElement?, CancellationToken, Task<object>> action;
    private int windowReady;

    public StorageMaintenanceDebugHost(
        StorageMaintenanceSurface surface,
        DesktopWindow window,
        Func<string, JsonElement?, CancellationToken, Task<object>> action)
    {
        this.surface = surface;
        this.window = window;
        this.action = action;
        Volatile.Write(ref windowReady, 0);
        _ = window.Dispatcher.EnqueueAsync(() => Volatile.Write(ref windowReady, surface.IsSurfaceLoaded ? 1 : 0), DispatcherQueuePriority.Normal);
        surface.LoadedStateChanged += loaded => _ = window.Dispatcher.EnqueueAsync(() => Volatile.Write(ref windowReady, loaded && !window.IsWindowClosed ? 1 : 0), DispatcherQueuePriority.Normal);
    }

    private Task<T> Ui<T>(Func<T> read, CancellationToken token) => window.Dispatcher.EnqueueAsync(read, DispatcherQueuePriority.Normal, token);
    private Task<T> UiAsync<T>(Func<Task<T>> work, CancellationToken token) => window.Dispatcher.EnqueueAsync(work, DispatcherQueuePriority.Normal, token);

    public bool IsIsolated => true;
    public object StorageFault => surface.StorageFault;
    public bool IsWindowReady => Volatile.Read(ref windowReady) != 0;
    public IReadOnlyList<string> SupportedTargets => ["app.maintenance"];
    public IReadOnlyList<string> SupportedActions =>
    [
        "maintenance.repair.preview",
        "maintenance.repair.confirm",
        "maintenance.repair.cancel",
        "maintenance.category.toggle",
        "maintenance.retry",
        "maintenance.reset_all",
        "dialog.action",
        "window.close_request",
        "app.quit"
    ];

    public Task<object> GetUiStateAsync(CancellationToken token) => Ui<object>(() => new
    {
        target = "app.maintenance",
        moduleId = "maintenance",
        route = "maintenance",
        title = "数据库维护",
        isBusy = surface.StageIsBusy,
        isError = true,
        errorText = surface.LastError,
        activeDialog = surface.ActiveDialog
    }, token);

    public Task<object> GetUiContentAsync(int maxItems, bool includeRaw, CancellationToken token) => Ui<object>(() =>
    {
        var sections = new List<object>();
        if (surface.Preview is { } preview)
        {
            var visibleRows = new List<object>();
            int limit = maxItems > 0 ? maxItems : surface.PreviewRows.Count;
            foreach (var row in surface.PreviewRows)
            {
                if (visibleRows.Count >= limit) break;
                if (row.IsCategory)
                {
                    visibleRows.Add(new
                    {
                        id = row.Id,
                        kind = "category",
                        category = row.Category,
                        title = row.Title,
                        count = row.Count,
                        expanded = row.IsExpanded
                    });
                }
                else if (row.Item is { } item)
                {
                    visibleRows.Add(new
                    {
                        id = row.Id,
                        kind = "item",
                        category = item.Category,
                        itemKind = item.Kind,
                        scope = item.Scope,
                        target = item.Target,
                        detail = row.Detail,
                        affectedCount = item.AffectedCount
                    });
                }
            }
            sections.Add(new
            {
                id = "unrecognized",
                title = $"无法识别的数据（{preview.UnrecognizedCount} 项）",
                items = visibleRows
            });
            sections.Add(new
            {
                id = "actions",
                title = surface.BusyTitle ?? "操作",
                items = new object[]
                {
                    new { id = "maintenance.repair.confirm", title = "确认修复", enabled = !surface.StageIsBusy && surface.Stage == "preview_ready" },
                    new { id = "maintenance.repair.cancel", title = "取消修复", enabled = !surface.StageIsBusy },
                    new { id = "app.quit", title = "退出应用", enabled = !surface.StageIsBusy }
                }
            });
        }
        else
        {
            sections.Add(new
            {
                id = "actions",
                title = surface.BusyTitle ?? "操作",
                items = new object[]
                {
                    new { id = "maintenance.repair.preview", title = "开始修复", enabled = !surface.StageIsBusy },
                    new { id = "maintenance.reset_all", title = "清空全部数据", enabled = !surface.StageIsBusy },
                    new { id = "maintenance.retry", title = "重试启动", enabled = !surface.StageIsBusy },
                    new { id = "app.quit", title = "退出应用", enabled = !surface.StageIsBusy }
                }
            });
        }

        return new
        {
            kind = "detail",
            detail = new
            {
                mode = "isolated",
                stage = surface.Stage,
                header = new
                {
                    title = StorageMaintenanceSurface.HeaderTitle,
                    subtitle = StorageMaintenanceSurface.HeaderSubtitle
                },
                dataError = surface.Diagnosis.Data.ErrorCode,
                cacheError = surface.Diagnosis.Cache.ErrorCode,
                lastError = surface.LastError,
                expandedCategories = surface.ExpandedCategories,
                preview = surface.BuildPreviewDebugSnapshot()
            },
            sections
        };
    }, token);

    public Task<object> GetUiTreeAsync(int maxDepth, bool visibleOnly, CancellationToken token) => Ui<object>(() => new
    {
        root = "app.maintenance",
        stage = surface.Stage,
        children = surface.Preview is not null
            ? new[] { "unrecognized", "maintenance.repair.confirm", "maintenance.repair.cancel", "app.quit" }
            : new[] { "maintenance.repair.preview", "maintenance.reset_all", "maintenance.retry", "app.quit" }
    }, token);

    public Task<object> GetUiTreeAsync(int maxDepth, bool visibleOnly, string? windowName, CancellationToken token) => GetUiTreeAsync(maxDepth, visibleOnly, token);
    public Task<object> GetUiImagesAsync(CancellationToken token) => Task.FromResult<object>(new { images = Array.Empty<object>() });
    public Task<byte[]> CaptureScreenshotPngAsync(CancellationToken token) => UiAsync(CaptureScreenshotOnUiAsync, token);

    private async Task<byte[]> CaptureScreenshotOnUiAsync()
    {
        var bitmap = new RenderTargetBitmap();
        await bitmap.RenderAsync(surface);
        using var stream = new InMemoryRandomAccessStream();
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream);
        var buffer = await bitmap.GetPixelsAsync();
        using var pixelsReader = DataReader.FromBuffer(buffer);
        var pixels = new byte[checked((int)buffer.Length)];
        pixelsReader.ReadBytes(pixels);
        encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, (uint)bitmap.PixelWidth, (uint)bitmap.PixelHeight, 96, 96, pixels);
        await encoder.FlushAsync();
        var data = new byte[checked((int)stream.Size)];
        using var reader = new DataReader(stream.GetInputStreamAt(0));
        await reader.LoadAsync((uint)stream.Size);
        reader.ReadBytes(data);
        return data;
    }

    public Task<byte[]> CaptureScreenshotPngAsync(string? windowName, CancellationToken token) => CaptureScreenshotPngAsync(token);
    public Task<object> OpenTargetAsync(string target, JsonElement? parameters, bool waitIdle, int timeoutMs, CancellationToken token) => target == "app.maintenance" ? GetUiStateAsync(token) : throw DebugApiException.InvalidState("Only the maintenance target is available.");
    public Task<object> NavigateBackAsync(CancellationToken token) => throw DebugApiException.InvalidState("Navigation is unavailable in isolation mode.");
    public Task<object> NavigateForwardAsync(CancellationToken token) => throw DebugApiException.InvalidState("Navigation is unavailable in isolation mode.");
    public Task<object> RefreshAsync(CancellationToken token) => UiAsync(() => action("maintenance.retry", null, token), token);

    public Task<object> PerformActionAsync(string name, JsonElement? parameters, bool waitIdle, int timeoutMs, CancellationToken token) =>
        name switch
        {
            "dialog.action" => UiAsync(() => surface.DebugDialogActionAsync(DebugParams.GetString(parameters, "action") ?? "dismiss"), token),
            "maintenance.category.toggle" => Ui<object>(() =>
            {
                string category = DebugParams.RequireString(parameters, "category");
                bool? expanded = DebugParams.GetBool(parameters, "expanded");
                var (isExpanded, itemCount) = surface.ToggleCategory(category, expanded);
                return new { category, expanded = isExpanded, itemCount };
            }, token),
            "maintenance.reset_all" when DebugParams.GetString(parameters, "confirm") == "RESET_ALL_USER_DATA" => UiAsync(async () =>
            {
                await surface.RequestResetAsync();
                return (object)new { reset = true };
            }, token),
            "maintenance.reset_all" => throw DebugApiException.InvalidState("Reset confirmation is required."),
            "maintenance.repair.preview" or "maintenance.repair.confirm" or "maintenance.repair.cancel" or "maintenance.retry" or "app.quit" or "window.close_request" => UiAsync(() => action(name, parameters, token), token),
            _ => throw DebugApiException.InvalidState("Action is unavailable in isolation mode.")
        };

    public async Task<object> WaitAsync(string condition, JsonElement? parameters, int timeoutMs, CancellationToken token)
    {
        var deadline = DateTime.UtcNow + TimeSpan.FromMilliseconds(timeoutMs);
        while (true)
        {
            token.ThrowIfCancellationRequested();
            var state = await GetUiStateAsync(token).ConfigureAwait(false);
            bool matched = condition switch
            {
                "idle" => !surface.StageIsBusy,
                "dialog" => surface.HasActiveDialog,
                "route" => true,
                _ => throw DebugApiException.InvalidArgument("Unsupported maintenance wait condition.")
            };
            if (matched) return state;
            var remaining = deadline - DateTime.UtcNow;
            if (remaining <= TimeSpan.Zero) throw DebugApiException.Timeout($"Timed out waiting for {condition}.");
            using var wait = CancellationTokenSource.CreateLinkedTokenSource(token);
            wait.CancelAfter(remaining);
            try { await surface.WaitForChangeAsync(wait.Token).ConfigureAwait(false); }
            catch (OperationCanceledException) when (!token.IsCancellationRequested) { throw DebugApiException.Timeout($"Timed out waiting for {condition}."); }
        }
    }

    public Task<object> GetPlaybackStateAsync(CancellationToken token) => throw DebugApiException.InvalidState("Playback is unavailable in isolation mode.");
    public Task<object> PlaybackCommandAsync(string domain, string command, JsonElement? parameters, CancellationToken token) => throw DebugApiException.InvalidState("Playback is unavailable in isolation mode.");
    public Task<object> NovelCommandAsync(string command, JsonElement? parameters, CancellationToken token) => throw DebugApiException.InvalidState("Novel features are unavailable in isolation mode.");
    public Task<object> ProbeUiThreadAsync(CancellationToken token) => Ui<object>(() => new { responsive = true, loaded = surface.IsSurfaceLoaded, isolated = true }, token);
}
