using System.IO;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.Windows.Storage.Pickers;
using MeowFilm.AppHost;
using MeowFilm.Capabilities;
using MeowFilm.Core;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;

namespace MeowFilm.App;

internal sealed class AppSettingsTransfer(
    AppAppearance appearance,
    AppClosePreferences closePreferences,
    AppMediaControlSettings mediaControls,
    AppCachePreferences cachePreferences,
    MusicCapability music,
    FilmCapability film,
    PanAccounts panAccounts,
    NovelCapability novel) : IDesktopDataManagement, IAsyncDisposable
{
    private static readonly JsonSerializerOptions WriteOptions = new() { WriteIndented = true, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };
    private static readonly JsonDocumentOptions ReadOptions = new() { AllowTrailingCommas = true, CommentHandling = JsonCommentHandling.Skip };
    private readonly SemaphoreSlim gate = new(1, 1);
    private readonly CancellationTokenSource lifetime = new();
    private bool busy, stopping;
    public bool IsBusy => busy;

    public async Task<bool> ExportAsync(FrameworkElement owner)
    {
        if (stopping || busy) return false;
        var window = DesktopWindow.GetWindow(owner) ?? throw new InvalidOperationException("FILE_PICKER_OWNER_NOT_ATTACHED");
        var picker = new FileSavePicker(window.AppWindow.Id) { CommitButtonText = "导出", SuggestedFileName = "meowfilm-settings", DefaultFileExtension = ".json" };
        picker.FileTypeChoices.Add("JSON", new List<string> { ".json" });
        var picked = await picker.PickSaveFileAsync();
        if (string.IsNullOrWhiteSpace(picked?.Path)) return false;
        await ExportToFileAsync(picked.Path, lifetime.Token); return true;
    }
    public async Task<bool> ImportAsync(FrameworkElement owner)
    {
        if (stopping || busy) return false;
        var window = DesktopWindow.GetWindow(owner) ?? throw new InvalidOperationException("FILE_PICKER_OWNER_NOT_ATTACHED");
        var picker = new FileOpenPicker(window.AppWindow.Id) { CommitButtonText = "导入" }; picker.FileTypeFilter.Add(".json");
        var picked = await picker.PickSingleFileAsync();
        if (string.IsNullOrWhiteSpace(picked?.Path)) return false;
        await ImportFromFileAsync(picked.Path, lifetime.Token); return true;
    }
    public async Task ExportToFileAsync(string path, CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, lifetime.Token);
        await gate.WaitAsync(linked.Token);
        try
        {
            if (stopping) return;
            busy = true;
            var obj = await BuildExportObjectAsync(linked.Token);
            byte[] bytes = JsonSerializer.SerializeToUtf8Bytes(obj, WriteOptions);
            var directory = Path.GetDirectoryName(Path.GetFullPath(path));
            if (!string.IsNullOrEmpty(directory)) Directory.CreateDirectory(directory);
            await File.WriteAllBytesAsync(path, bytes, linked.Token);
        }
        catch (Exception error) when (error is not OperationCanceledException)
        {
            DebugLog.Warn(DebugCategories.Storage, "settings.transfer", "export.failed", error: error);
            throw;
        }
        finally { busy = false; gate.Release(); }
    }

    public async Task ImportFromFileAsync(string path, CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, lifetime.Token);
        await gate.WaitAsync(linked.Token);
        try
        {
            if (stopping) return;
            busy = true;
            byte[] bytes = await File.ReadAllBytesAsync(path, linked.Token);
            string text = Encoding.UTF8.GetString(bytes).TrimStart('\uFEFF');
            using var json = JsonDocument.Parse(text, ReadOptions);
            if (json.RootElement.ValueKind != JsonValueKind.Object)
                throw new InvalidDataException("SETTINGS_JSON_ROOT_NOT_OBJECT");
            await ApplyImportRootAsync(json.RootElement, linked.Token);
        }
        catch (Exception error) when (error is not OperationCanceledException)
        {
            DebugLog.Warn(DebugCategories.Storage, "settings.transfer", "import.failed", error: error);
            throw;
        }
        finally { busy = false; gate.Release(); }
    }

    private async Task<JsonObject> BuildExportObjectAsync(CancellationToken ct)
    {
        var (musicAppearance, musicCatalogSource, musicVolume, desktopLyrics, musicJson) = await music.ExportTransferAsync(ct);
        return new JsonObject
        {
            ["format"] = "meowfilm.settings", ["version"] = 1,
            ["general"] = new JsonObject
            {
                ["imageCacheLimitMb"] = await cachePreferences.ExportTransferImageCacheLimitMbAsync(),
                ["musicAppearance"] = musicAppearance,
                ["musicCatalogSource"] = musicCatalogSource,
                ["playbackVolumes"] = new JsonObject { ["music"] = musicVolume, ["film"] = await film.ExportPlaybackVolumeTransferAsync(ct) }
            },
            ["windows"] = new JsonObject
            {
                ["themeColor"] = await appearance.ExportTransferThemeColorAsync(),
                ["closeBehavior"] = await closePreferences.ExportTransferCloseBehaviorAsync(),
                ["mediaControls"] = await mediaControls.ExportTransferJsonAsync(),
                ["desktopLyrics"] = desktopLyrics
            },
            ["film"] = await film.ExportTransferJsonAsync(ct),
            ["pan"] = await panAccounts.ExportTransferJsonAsync(ct),
            ["music"] = musicJson,
            ["novel"] = await novel.ExportTransferJsonAsync(ct)
        };
    }

    private async Task ApplyImportRootAsync(JsonElement root, CancellationToken ct)
    {
        bool musicTouched = false;
        bool filmTouched = false;
        try
        {
        if (SettingsTransferJson.TryGetObject(root, "windows", out var winEl))
        {
            await appearance.ImportTransferJsonAsync(winEl);
            await closePreferences.ImportTransferJsonAsync(winEl);
            if (SettingsTransferJson.TryGetObject(winEl, "mediaControls", out var mediaEl))
                await mediaControls.ImportTransferJsonAsync(mediaEl);
            if (SettingsTransferJson.TryGetObject(winEl, "desktopLyrics", out var dlEl))
            {
                musicTouched = true;
                await music.ImportDesktopLyricsTransferJsonAsync(dlEl, ct);
            }
        }
        if (SettingsTransferJson.TryGetObject(root, "general", out var genEl))
        {
            await cachePreferences.ImportTransferJsonAsync(genEl);
            musicTouched = true;
            await music.ImportGeneralTransferJsonAsync(genEl, ct);
            if (SettingsTransferJson.TryGetObject(genEl, "playbackVolumes", out var volumes) &&
                SettingsTransferJson.TryGetDouble(volumes, "film", out double volume) && volume is >= 0 and <= 1)
                await film.ImportPlaybackVolumeTransferAsync(volume, ct);
        }
        if (SettingsTransferJson.TryGetObject(root, "pan", out var panEl))
        {
            filmTouched = true;
            await panAccounts.ImportTransferJsonAsync(panEl, ct);
        }
        if (SettingsTransferJson.TryGetObject(root, "film", out var filmEl))
        {
            filmTouched = true;
            await film.ImportTransferJsonAsync(filmEl, ct);
        }
        if (SettingsTransferJson.TryGetObject(root, "music", out var musicEl))
        {
            musicTouched = true;
            await music.ImportTransferJsonAsync(musicEl, ct);
        }
        if (SettingsTransferJson.TryGetObject(root, "novel", out var novelEl))
            await novel.ImportTransferJsonAsync(novelEl, ct);
        }
        finally
        {
            if (musicTouched) await music.RefreshSettingsAfterImportAsync(CancellationToken.None);
            if (filmTouched) await film.RefreshSettingsAfterImportAsync();
        }
    }

    public async ValueTask DisposeAsync()
    {
        if (!stopping)
        {
            stopping = true;
            await lifetime.CancelAsync();
        }
        await gate.WaitAsync();
        gate.Release();
        lifetime.Dispose();
    }
}
