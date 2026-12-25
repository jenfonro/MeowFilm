using System.IO;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using MeowFilm.AppHost;
using MeowFilm.Capabilities;
using MeowFilm.Core;
using MeowFilm.Core.Debug;
using MeowFilm.Platform.Debug;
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
    private Task? disposal;
    public bool IsBusy => busy;

    public async Task<bool> ExportAsync(FrameworkElement owner)
    {
        if (stopping || busy) return false;
        busy = true;
        try
        {
            var path = await DesktopFilePicker.SaveAsync(owner, "导出", "meowfilm-settings", ".json");
            if (string.IsNullOrWhiteSpace(path)) return false;
            await ExportToFileAsync(path, lifetime.Token); return true;
        }
        finally { busy = false; }
    }
    public async Task<bool> ImportAsync(FrameworkElement owner)
    {
        if (stopping || busy) return false;
        busy = true;
        try
        {
            var path = await DesktopFilePicker.OpenAsync(owner, "导入", ".json");
            if (string.IsNullOrWhiteSpace(path)) return false;
            await ImportFromFileAsync(path, lifetime.Token); return true;
        }
        finally { busy = false; }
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
            await DesktopFilePicker.WriteAllBytesAtomicAsync(path, bytes, linked.Token);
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
            PrevalidateRoot(json.RootElement);
            await ApplyImportRootAsync(json.RootElement, linked.Token);
        }
        catch (Exception error) when (error is not OperationCanceledException)
        {
            DebugLog.Warn(DebugCategories.Storage, "settings.transfer", "import.failed", error: error);
            throw;
        }
        finally { busy = false; gate.Release(); }
    }

    public async Task ImportFromUrlAsync(string url, CancellationToken cancellationToken = default)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https"))
            throw new InvalidDataException("SETTINGS_URL_INVALID");
        RejectOwnControlEndpoint(uri);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, lifetime.Token);
        await gate.WaitAsync(linked.Token);
        try
        {
            if (stopping) return;
            busy = true;
            using var handler = new HttpClientHandler { AllowAutoRedirect = false, AutomaticDecompression = System.Net.DecompressionMethods.None };
            using var client = new HttpClient(handler);
            for (var redirects = 0; ; redirects++)
            {
                using var response = await client.GetAsync(uri, HttpCompletionOption.ResponseHeadersRead, linked.Token);
                if ((int)response.StatusCode is >= 300 and < 400)
                {
                    if (redirects == 8 || response.Headers.Location is null) throw new HttpRequestException("SETTINGS_REDIRECT_INVALID");
                    var next = response.Headers.Location.IsAbsoluteUri ? response.Headers.Location : new Uri(uri, response.Headers.Location);
                    if (next.Scheme is not ("http" or "https")) throw new InvalidDataException("SETTINGS_URL_INVALID");
                    RejectOwnControlEndpoint(next);
                    uri = next;
                    continue;
                }
                response.EnsureSuccessStatusCode();
                await using var stream = await response.Content.ReadAsStreamAsync(linked.Token);
                using var buffer = new MemoryStream();
                var chunk = new byte[65536];
                while (true)
                {
                    var count = await stream.ReadAsync(chunk, linked.Token);
                    if (count == 0) break;
                    if (buffer.Length + count > 8 * 1024 * 1024) throw new InvalidDataException("SETTINGS_RESPONSE_TOO_LARGE");
                    buffer.Write(chunk, 0, count);
                }
                using var json = JsonDocument.Parse(Encoding.UTF8.GetString(buffer.ToArray()).TrimStart('\uFEFF'), ReadOptions);
                ValidateRoot(json.RootElement);
                PrevalidateRoot(json.RootElement);
                await ApplyImportRootAsync(json.RootElement, linked.Token);
                break;
            }
        }
        finally { busy = false; gate.Release(); }
    }

    private static void RejectOwnControlEndpoint(Uri uri)
    {
        if (!uri.IsLoopback) return;
        var ownPorts = new HashSet<int>();
        if (DebugLog.Current is DebugSession session)
        {
            if (Uri.TryCreate(session.ControlUrl, UriKind.Absolute, out var control)) ownPorts.Add(control.Port);
            if (Uri.TryCreate(session.RuntimeBaseUrl, UriKind.Absolute, out var runtime)) ownPorts.Add(runtime.Port);
        }
        if (ownPorts.Contains(uri.Port)) throw new InvalidDataException("SETTINGS_URL_OWN_CONTROL_ENDPOINT");
    }

    private static void PrevalidateRoot(JsonElement root)
    {
        ValidateRoot(root);
        foreach (var (name, kind) in new[] { ("general", JsonValueKind.Object), ("windows", JsonValueKind.Object), ("film", JsonValueKind.Object), ("pan", JsonValueKind.Object), ("music", JsonValueKind.Object), ("novel", JsonValueKind.Object) })
            if (root.TryGetProperty(name, out var section) && section.ValueKind is not (JsonValueKind.Null) && section.ValueKind != kind)
                throw new InvalidDataException("SETTINGS_SECTION_INVALID:" + name);
        if (root.TryGetProperty("general", out var general) && general.ValueKind == JsonValueKind.Object)
        {
            ValidateScalar(general, "imageCacheLimitMb", JsonValueKind.Number);
            ValidateScalar(general, "musicAppearance", JsonValueKind.String);
            ValidateScalar(general, "musicCatalogSource", JsonValueKind.String);
            if (general.TryGetProperty("playbackVolumes", out var volumes) && volumes.ValueKind != JsonValueKind.Null)
            {
                RequireKind(volumes, JsonValueKind.Object, "playbackVolumes");
                ValidateScalar(volumes, "music", JsonValueKind.Number); ValidateScalar(volumes, "film", JsonValueKind.Number);
            }
        }
        if (root.TryGetProperty("windows", out var windows) && windows.ValueKind == JsonValueKind.Object)
        {
            ValidateScalar(windows, "themeColor", JsonValueKind.String); ValidateScalar(windows, "closeBehavior", JsonValueKind.String);
            ValidateObject(windows, "mediaControls"); ValidateObject(windows, "desktopLyrics");
        }
        if (root.TryGetProperty("music", out var music) && music.ValueKind == JsonValueKind.Object)
        {
            ValidateArray(music, "sourceExclusions"); ValidateObject(music, "sync"); ValidateArray(music, "scripts");
        }
        if (root.TryGetProperty("film", out var film) && film.ValueKind == JsonValueKind.Object)
            foreach (var key in new[] { "tmdb", "douban", "preferences", "rules", "cat", "videoSources" }) ValidateObject(film, key);
        if (root.TryGetProperty("novel", out var novel) && novel.ValueKind == JsonValueKind.Object)
        {
            ValidateObject(novel, "reading"); ValidateArray(novel, "rules"); ValidateArray(novel, "sources"); ValidateArray(novel, "cookies");
        }
    }

    private static void ValidateScalar(JsonElement block, string key, JsonValueKind kind)
    {
        if (block.TryGetProperty(key, out var value) && value.ValueKind != kind)
            throw new InvalidDataException("SETTINGS_FIELD_INVALID:" + key);
    }
    private static void ValidateObject(JsonElement block, string key)
    {
        if (block.TryGetProperty(key, out var value) && value.ValueKind is not (JsonValueKind.Null) && value.ValueKind != JsonValueKind.Object)
            throw new InvalidDataException("SETTINGS_FIELD_INVALID:" + key);
    }
    private static void ValidateArray(JsonElement block, string key)
    {
        if (block.TryGetProperty(key, out var value) && value.ValueKind is not (JsonValueKind.Null) && value.ValueKind != JsonValueKind.Array)
            throw new InvalidDataException("SETTINGS_FIELD_INVALID:" + key);
    }
    private static void RequireKind(JsonElement value, JsonValueKind kind, string key)
    {
        if (value.ValueKind != kind) throw new InvalidDataException("SETTINGS_FIELD_INVALID:" + key);
    }

    private static void ValidateRoot(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("format", out var format) || format.GetString() != "meowfilm.settings" ||
            !root.TryGetProperty("version", out var version) || !version.TryGetInt32(out var number) || number != 1)
            throw new InvalidDataException("SETTINGS_FORMAT_UNSUPPORTED");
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
            if (musicTouched) try { await music.RefreshSettingsAfterImportAsync(CancellationToken.None); }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "settings.transfer", "music.refresh.failed", error: error); }
            if (filmTouched) try { await film.RefreshSettingsAfterImportAsync(); }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "settings.transfer", "film.refresh.failed", error: error); }
        }
    }

    public ValueTask DisposeAsync() => new(disposal ??= DisposeCoreAsync());
    private async Task DisposeCoreAsync()
    {
        if (!stopping)
        {
            stopping = true;
            await lifetime.CancelAsync();
        }
        await gate.WaitAsync();
        gate.Release();
        gate.Dispose();
        lifetime.Dispose();
    }
}
