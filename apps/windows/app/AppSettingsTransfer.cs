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
using MeowFilm.Platform.Storage;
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
    NovelCapability novel,
    IStorageDatabase dataStorage,
    AppSearchHistory searchHistory,
    SyncCoordinator? syncCoordinator) : IDesktopDataManagement, IAsyncDisposable
{
    private static readonly JsonSerializerOptions WriteOptions = new() { WriteIndented = true, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };
    private static readonly JsonDocumentOptions ReadOptions = new() { AllowTrailingCommas = true, CommentHandling = JsonCommentHandling.Skip };
    private readonly SemaphoreSlim gate = new(1, 1);
    private readonly CancellationTokenSource lifetime = new();
    private bool busy, stopping;
    private Task? disposal;
    public bool IsBusy => busy;

    public async Task<bool> ExportAsync(FrameworkElement owner, SettingsExportOptions options)
    {
        if (stopping || busy) return false;
        busy = true;
        try
        {
            var path = await DesktopFilePicker.SaveAsync(owner, "导出", "meowfilm-settings", ".json");
            if (string.IsNullOrWhiteSpace(path)) return false;
            await ExportToFileAsync(path, options, lifetime.Token); return true;
        }
        finally { busy = false; }
    }
    public async Task<SettingsTransferReceipt?> ImportAsync(FrameworkElement owner)
    {
        if (stopping || busy) return null;
        busy = true;
        try
        {
            var path = await DesktopFilePicker.OpenAsync(owner, "导入", ".json");
            if (string.IsNullOrWhiteSpace(path)) return null;
            return await ImportFromFileAsync(path, lifetime.Token);
        }
        finally { busy = false; }
    }
    public async Task ExportToFileAsync(string path, SettingsExportOptions options, CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, lifetime.Token);
        await gate.WaitAsync(linked.Token);
        try
        {
            if (stopping) return;
            busy = true;
            var obj = await BuildExportObjectAsync(options, linked.Token);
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

    public async Task<SettingsTransferReceipt> ImportFromFileAsync(string path, CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, lifetime.Token);
        await gate.WaitAsync(linked.Token);
        try
        {
            if (stopping) return new SettingsTransferReceipt();
            busy = true;
            byte[] bytes = await File.ReadAllBytesAsync(path, linked.Token);
            string text = Encoding.UTF8.GetString(bytes).TrimStart('\uFEFF');
            using var json = JsonDocument.Parse(text, ReadOptions);
            if (json.RootElement.ValueKind != JsonValueKind.Object)
                throw new InvalidDataException("SETTINGS_JSON_ROOT_NOT_OBJECT");
            ValidateRoot(json.RootElement);
            return await ApplyImportRootAsync(json.RootElement, linked.Token);
        }
        catch (Exception error) when (error is not OperationCanceledException)
        {
            DebugLog.Warn(DebugCategories.Storage, "settings.transfer", "import.failed", error: error);
            throw;
        }
        finally { busy = false; gate.Release(); }
    }

    public async Task<SettingsTransferReceipt> ImportFromUrlAsync(string url, CancellationToken cancellationToken = default)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https"))
            throw new InvalidDataException("SETTINGS_URL_INVALID");
        RejectOwnControlEndpoint(uri);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, lifetime.Token);
        await gate.WaitAsync(linked.Token);
        try
        {
            if (stopping) return new SettingsTransferReceipt();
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
                    if (buffer.Length + count > 64 * 1024 * 1024) throw new InvalidDataException("SETTINGS_RESPONSE_TOO_LARGE");
                    buffer.Write(chunk, 0, count);
                }
                using var json = JsonDocument.Parse(Encoding.UTF8.GetString(buffer.ToArray()).TrimStart('\uFEFF'), ReadOptions);
                ValidateRoot(json.RootElement);
                return await ApplyImportRootAsync(json.RootElement, linked.Token);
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

    private static void ValidateRoot(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("format", out var format) || format.GetString() != "meowfilm.settings" ||
            !root.TryGetProperty("version", out var version) || !version.TryGetInt32(out var number) || number != 1)
            throw new InvalidDataException("SETTINGS_FORMAT_UNSUPPORTED");
    }

    private async Task<JsonObject> BuildExportObjectAsync(SettingsExportOptions options, CancellationToken ct)
    {
        var (musicAppearance, musicCatalogSource, musicVolume, desktopLyrics, musicJson) = await music.ExportTransferAsync(ct);
        if (!options.IncludeMusicAccounts)
            musicJson.Remove("accounts");
        var general = new JsonObject
        {
            ["imageCacheLimitMb"] = await cachePreferences.ExportTransferImageCacheLimitMbAsync(),
            ["filmVideoCacheLimitMb"] = await cachePreferences.ExportTransferFilmVideoCacheLimitMbAsync(),
            ["musicAppearance"] = musicAppearance,
            ["musicCatalogSource"] = musicCatalogSource,
            ["playbackVolumes"] = new JsonObject { ["music"] = musicVolume, ["film"] = await film.ExportPlaybackVolumeTransferAsync(ct) }
        };
        if (await cachePreferences.ExportTransferFilmVideoMemoryBufferMbAsync() is int bufferMb) general["filmVideoMemoryBufferMb"] = bufferMb;
        var document = new JsonObject
        {
            ["format"] = "meowfilm.settings", ["version"] = 1,
            ["general"] = general,
            ["windows"] = new JsonObject
            {
                ["themeColor"] = await appearance.ExportTransferThemeColorAsync(),
                ["closeBehavior"] = await closePreferences.ExportTransferCloseBehaviorAsync(),
                ["mediaControls"] = await mediaControls.ExportTransferJsonAsync(),
                ["filmPlayer"] = new JsonObject { ["defaultRate"] = film.DefaultRate },
                ["desktopLyrics"] = desktopLyrics
            },
            ["film"] = await film.ExportTransferJsonAsync(ct),
            ["pan"] = await panAccounts.ExportTransferJsonAsync(ct),
            ["music"] = musicJson,
            ["novel"] = await novel.ExportTransferJsonAsync(ct)
        };
        if (options.IncludePersonalData)
        {
            var personalData = new JsonObject
            {
                ["music"] = await music.ExportPersonalDataTransferJsonAsync(ct),
                ["film"] = await film.ExportPersonalDataTransferJsonAsync(ct),
                ["novel"] = await novel.ExportPersonalDataTransferJsonAsync(ct),
                ["searchHistory"] = await searchHistory.ExportTransferJsonAsync(ct)
            };
            if (await CloudSyncSettingsTransfer.ExportCloudSyncJsonAsync(dataStorage, ct) is { } cloudSync) personalData["cloudSync"] = cloudSync;
            document["personalData"] = personalData;
        }
        return document;
    }

    private async Task<SettingsTransferReceipt> ApplyImportRootAsync(JsonElement root, CancellationToken ct)
    {
        var receipt = new SettingsTransferReceipt();
        bool musicTouched = false;
        bool filmTouched = false;
        bool musicPersonalTouched = false;
        bool filmPersonalTouched = false;
        bool novelPersonalTouched = false;
        bool hasPersonalData = false;
        JsonElement personalValue = default;
        if (root.TryGetProperty("personalData", out var rawPersonal))
        {
            if (rawPersonal.ValueKind == JsonValueKind.Object)
            {
                hasPersonalData = true;
                personalValue = rawPersonal;
            }
            else if (rawPersonal.ValueKind != JsonValueKind.Null)
            {
                receipt.Add(new SettingsTransferGroupResult("personalData", "section").AddUnadopted("invalid_section"));
            }
        }
        CloudSyncTransferDraft? cloudDraft = null;
        if (hasPersonalData && personalValue.TryGetProperty("cloudSync", out var cloudValue) && cloudValue.ValueKind == JsonValueKind.Object)
        {
            var validation = CloudSyncSettingsTransfer.ValidateAndDecode(cloudValue);
            if (validation.IsValid) cloudDraft = validation.Draft;
            else receipt.Add(new SettingsTransferGroupResult("personalData", "cloudSync").AddUnadopted(validation.Error));
        }
        if (hasPersonalData)
        {
            var fields = new SettingsTransferGroupResult("personalData", "fields");
            foreach (var (name, kind) in new[]
            {
                ("music", JsonValueKind.Object), ("film", JsonValueKind.Object), ("novel", JsonValueKind.Object),
                ("searchHistory", JsonValueKind.Array), ("cloudSync", JsonValueKind.Object)
            })
                if (personalValue.TryGetProperty(name, out var field) && field.ValueKind is not (JsonValueKind.Null) && field.ValueKind != kind)
                    fields.AddUnadopted("invalid_" + name);
            if (fields.Unadopted != 0) receipt.Add(fields);
        }
        if (cloudDraft is not null && syncCoordinator is not null) await syncCoordinator.PrepareForImportedProfileAsync(ct);
        try
        {
        if (SettingsTransferJson.TryGetObject(root, "windows", out var winEl))
        {
            if (SettingsTransferJson.TryGetObject(winEl, "filmPlayer", out var player))
            {
                var result = new SettingsTransferGroupResult("windows", "filmPlayer");
                if (!SettingsTransferJson.TryGetDouble(player, "defaultRate", out double rate) || !FilmCapability.IsSupportedDefaultRate(rate))
                    result.AddUnadopted("invalid_defaultRate");
                else if (film.DefaultRate == rate) result.Unchanged++;
                else { await film.SaveDefaultRateAsync(rate); result.Applied++; filmTouched = true; }
                receipt.Add(result);
            }
            receipt.Add(await appearance.ImportTransferJsonAsync(winEl));
            receipt.Add(await closePreferences.ImportTransferJsonAsync(winEl));
            if (SettingsTransferJson.TryGetObject(winEl, "mediaControls", out var mediaEl))
                receipt.Add(await mediaControls.ImportTransferJsonAsync(mediaEl));
            else if (winEl.TryGetProperty("mediaControls", out var mediaInvalid) && mediaInvalid.ValueKind is not (JsonValueKind.Null))
                receipt.Add(new SettingsTransferGroupResult("windows", "mediaControls").AddUnadopted("invalid_section"));
            if (SettingsTransferJson.TryGetObject(winEl, "desktopLyrics", out var dlEl))
            {
                var lyricsResult = await music.ImportDesktopLyricsTransferJsonAsync(dlEl, ct);
                receipt.Add(lyricsResult);
                musicTouched |= lyricsResult.Touched;
            }
            if (winEl.TryGetProperty("desktopLyrics", out var dlInvalid) && dlInvalid.ValueKind is not (JsonValueKind.Object or JsonValueKind.Null))
                receipt.Add(new SettingsTransferGroupResult("windows", "desktopLyrics").AddUnadopted("invalid_section"));
        }
        else if (root.TryGetProperty("windows", out var invalidWindows) && invalidWindows.ValueKind != JsonValueKind.Null)
            receipt.Add(new SettingsTransferGroupResult("windows", "section").AddUnadopted("invalid_section"));
        if (SettingsTransferJson.TryGetObject(root, "general", out var genEl))
        {
            receipt.Add(await cachePreferences.ImportTransferJsonAsync(genEl));
            var musicGeneral = await music.ImportGeneralTransferJsonAsync(genEl, ct);
            receipt.Add(musicGeneral);
            musicTouched |= musicGeneral.Touched;
            if (SettingsTransferJson.TryGetObject(genEl, "playbackVolumes", out var volumes))
            {
                var volumeResult = new SettingsTransferGroupResult("general", "playbackVolumes");
                if (volumes.TryGetProperty("film", out var rawVolume))
                {
                    if (rawVolume.ValueKind == JsonValueKind.Number && rawVolume.TryGetDouble(out double volume) && double.IsFinite(volume) && volume is >= 0 and <= 1)
                    {
                        if (await film.ExportPlaybackVolumeTransferAsync(ct) == volume) volumeResult.Unchanged++;
                        else { await film.ImportPlaybackVolumeTransferAsync(volume, ct); volumeResult.Applied++; filmTouched = true; }
                    }
                    else volumeResult.AddUnadopted("invalid_film_volume");
                }
                if (volumes.TryGetProperty("music", out var rawMusicVolume) && (rawMusicVolume.ValueKind != JsonValueKind.Number || !rawMusicVolume.TryGetDouble(out double musicVolume) || !double.IsFinite(musicVolume) || musicVolume is < 0 or > 1)) volumeResult.AddUnadopted("invalid_music_volume");
                if (volumeResult.Applied != 0 || volumeResult.Unchanged != 0 || volumeResult.Unadopted != 0) receipt.Add(volumeResult);
            }
            else if (genEl.TryGetProperty("playbackVolumes", out var invalidVolumes) && invalidVolumes.ValueKind is not JsonValueKind.Null)
                receipt.Add(new SettingsTransferGroupResult("general", "playbackVolumes").AddUnadopted("invalid_section"));
        }
        else if (root.TryGetProperty("general", out var invalidGeneral) && invalidGeneral.ValueKind != JsonValueKind.Null)
            receipt.Add(new SettingsTransferGroupResult("general", "section").AddUnadopted("invalid_section"));
        if (SettingsTransferJson.TryGetObject(root, "pan", out var panEl))
        {
            var panResult = await panAccounts.ImportTransferJsonAsync(panEl, ct);
            receipt.Add(panResult);
            filmTouched |= panResult.Touched;
        }
        else if (root.TryGetProperty("pan", out var invalidPan) && invalidPan.ValueKind != JsonValueKind.Null)
            receipt.Add(new SettingsTransferGroupResult("pan", "section").AddUnadopted("invalid_section"));
        if (SettingsTransferJson.TryGetObject(root, "film", out var filmEl))
        {
            var filmResult = await film.ImportTransferJsonAsync(filmEl, ct);
            receipt.Groups.AddRange(filmResult.Groups);
            filmTouched |= filmResult.Groups.Any(group => group.Touched);
        }
        else if (root.TryGetProperty("film", out var invalidFilm) && invalidFilm.ValueKind != JsonValueKind.Null)
            receipt.Add(new SettingsTransferGroupResult("film", "section").AddUnadopted("invalid_section"));
        if (SettingsTransferJson.TryGetObject(root, "music", out var musicEl))
        {
            var musicResult = await music.ImportTransferJsonAsync(musicEl, ct);
            receipt.Groups.AddRange(musicResult.Groups);
            musicTouched |= musicResult.Groups.Any(group => group.Touched);
        }
        else if (root.TryGetProperty("music", out var invalidMusic) && invalidMusic.ValueKind != JsonValueKind.Null)
            receipt.Add(new SettingsTransferGroupResult("music", "section").AddUnadopted("invalid_section"));
        if (SettingsTransferJson.TryGetObject(root, "novel", out var novelEl))
            receipt.Groups.AddRange((await novel.ImportTransferJsonAsync(novelEl, ct)).Groups);
        else if (root.TryGetProperty("novel", out var invalidNovel) && invalidNovel.ValueKind != JsonValueKind.Null)
            receipt.Add(new SettingsTransferGroupResult("novel", "section").AddUnadopted("invalid_section"));
        if (hasPersonalData)
        {
            if (personalValue.TryGetProperty("music", out var musicPersonal) && musicPersonal.ValueKind == JsonValueKind.Object)
            {
                var result = await music.ImportPersonalDataTransferJsonAsync(musicPersonal, ct);
                receipt.Groups.AddRange(result.Groups);
                bool touched = result.Groups.Any(group => group.Touched);
                musicTouched |= touched;
                musicPersonalTouched |= touched;
            }
            if (personalValue.TryGetProperty("film", out var filmPersonal) && filmPersonal.ValueKind == JsonValueKind.Object)
            {
                var result = await film.ImportPersonalDataTransferJsonAsync(filmPersonal, ct);
                receipt.Groups.AddRange(result.Groups);
                bool touched = result.Groups.Any(group => group.Touched);
                filmTouched |= touched;
                filmPersonalTouched |= touched;
            }
            if (personalValue.TryGetProperty("novel", out var novelPersonal) && novelPersonal.ValueKind == JsonValueKind.Object)
            {
                var result = await novel.ImportPersonalDataTransferJsonAsync(novelPersonal, ct);
                receipt.Groups.AddRange(result.Groups);
                novelPersonalTouched |= result.Groups.Any(group => group.Touched);
            }
            if (personalValue.TryGetProperty("searchHistory", out var searchHistoryPersonal) && searchHistoryPersonal.ValueKind == JsonValueKind.Array)
                receipt.Add(await searchHistory.ImportTransferJsonAsync(searchHistoryPersonal, ct));
            if (cloudDraft is not null)
            {
                await CloudSyncSettingsTransfer.ApplyDraftAsync(dataStorage, cloudDraft, ct);
                receipt.Add(new SettingsTransferGroupResult("personalData", "cloudSync") { Applied = 1 });
            }
        }
        }
        finally
        {
            if (musicTouched) try { await music.RefreshSettingsAfterImportAsync(CancellationToken.None); }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "settings.transfer", "music.refresh.failed", error: error); }
            if (filmTouched) try { await film.RefreshSettingsAfterImportAsync(); }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "settings.transfer", "film.refresh.failed", error: error); }
            if (musicPersonalTouched) try { await music.RefreshPersonalDataAfterImportAsync(CancellationToken.None); }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "settings.transfer", "music.personal.refresh.failed", error: error); }
            if (filmPersonalTouched) try { await film.RefreshPersonalDataAfterImportAsync(); }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "settings.transfer", "film.personal.refresh.failed", error: error); }
            if (novelPersonalTouched) try { await novel.RefreshPersonalDataAfterImportAsync(); }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "settings.transfer", "novel.personal.refresh.failed", error: error); }
            if (cloudDraft is not null && syncCoordinator is not null)
                try { await syncCoordinator.ReloadProfileAfterImportAsync(CancellationToken.None); }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "settings.transfer", "sync.profile.refresh.failed", error: error); }
        }
        return receipt;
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
