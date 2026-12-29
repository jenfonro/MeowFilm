using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using MeowFilm.Core.Debug;
using MeowFilm.Threading;
using MeowFilm.Core.Runtime;
using MeowFilm.Platform.Storage;
using MeowFilm.Core;

namespace MeowFilm.Capabilities;

public sealed record FilmMetadataSettings(string ApiBase, string ImageBase,
    string ApiKey, string AccessToken, string Language, string Region, bool IncludeAdult)
{
    public string ApiToken => AccessToken.Length > 0 ? AccessToken : ApiKey;
}

public sealed record FilmDoubanSettings(string ApiBase, string SearchBase, string ImageBase,
    string ApiProxy, string ImageProxy, string Cookie);

/// <summary>Native settings owner; upstream metadata requests remain in the runtime.</summary>
public sealed class FilmMetadataService(IRuntimeClient runtime, IStorageDatabase database, OwnerDispatcher dispatcher) : IAsyncDisposable
{
    private readonly HashSet<Task> pending = [];
    private readonly IRuntimeSettingsNotifications? notifications = runtime as IRuntimeSettingsNotifications;
    private CancellationTokenSource reads = new();
    private Task? preparation, disposal;
    private bool stopping, closed;
    public FilmMetadataSettings? Settings { get; private set; }
    public FilmDoubanSettings? DoubanSettings { get; private set; }
    public event EventHandler? Saved;

    public async Task<JsonObject> ExportTmdbTransferJsonAsync(CancellationToken token = default) { var s = await GetSettingsAsync(token); return new JsonObject { ["apiBase"] = s.ApiBase, ["imageBase"] = s.ImageBase, ["apiKey"] = s.ApiKey, ["accessToken"] = s.AccessToken, ["language"] = s.Language, ["region"] = s.Region, ["includeAdult"] = s.IncludeAdult }; }
    public async Task<JsonObject> ExportDoubanTransferJsonAsync(CancellationToken token = default) { var s = await GetDoubanSettingsAsync(token); return new JsonObject { ["apiBase"] = s.ApiBase, ["searchBase"] = s.SearchBase, ["imageBase"] = s.ImageBase, ["apiProxy"] = s.ApiProxy, ["imageProxy"] = s.ImageProxy, ["cookie"] = s.Cookie }; }
    public async Task<SettingsTransferGroupResult> ImportTmdbTransferJsonAsync(JsonElement el, CancellationToken token = default)
    {
        var result = new SettingsTransferGroupResult("film", "tmdb");
        var patch = new Dictionary<string, object?>();
        var defaults = FilmMetadataSettingsStore.TmdbDefaults;
        foreach (string key in new[] { "apiBase", "imageBase", "apiKey", "accessToken", "language", "region" })
        {
            string fallback = key == "apiBase" ? defaults.ApiBase : key == "imageBase" ? defaults.ImageBase : "";
            if (el.TryGetProperty(key, out var raw)) { if (TryNormalizeTextField(raw, key, fallback, out var value)) patch[key] = value; else result.AddUnadopted("invalid_" + key); }
        }
        if (el.TryGetProperty("includeAdult", out var flag)) { if (TryNormalizeBoolField(flag, out bool include)) patch["includeAdult"] = include; else result.AddUnadopted("invalid_includeAdult"); }
        var current = await GetSettingsAsync(token);
        var changed = patch.Where(pair => pair.Key switch
        {
            "apiBase" => !Equals(pair.Value, current.ApiBase),
            "imageBase" => !Equals(pair.Value, current.ImageBase),
            "apiKey" => !Equals(pair.Value, current.ApiKey),
            "accessToken" => !Equals(pair.Value, current.AccessToken),
            "language" => !Equals(pair.Value, current.Language),
            "region" => !Equals(pair.Value, current.Region),
            "includeAdult" => !Equals(pair.Value, current.IncludeAdult),
            _ => false
        }).ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal);
        if (changed.Count > 0) { await SaveSettingsAsync(changed, token); result.Applied = changed.Count; }
        else if (result.Unadopted == 0 && patch.Count > 0) result.Unchanged = patch.Count;
        return result;
    }
    public async Task<SettingsTransferGroupResult> ImportDoubanTransferJsonAsync(JsonElement el, CancellationToken token = default)
    {
        var result = new SettingsTransferGroupResult("film", "douban");
        var patch = new Dictionary<string, object?>();
        var defaults = FilmMetadataSettingsStore.DoubanDefaults;
        foreach (string key in new[] { "apiBase", "searchBase", "imageBase", "apiProxy", "imageProxy", "cookie" })
        {
            string fallback = key switch { "apiBase" => defaults.ApiBase, "searchBase" => defaults.SearchBase, "imageBase" => defaults.ImageBase, _ => "" };
            if (el.TryGetProperty(key, out var raw)) { if (TryNormalizeTextField(raw, key, fallback, out var value)) patch[key] = value; else result.AddUnadopted("invalid_" + key); }
        }
        var current = await GetDoubanSettingsAsync(token);
        var changed = patch.Where(pair => pair.Key switch
        {
            "apiBase" => !Equals(pair.Value, current.ApiBase),
            "searchBase" => !Equals(pair.Value, current.SearchBase),
            "imageBase" => !Equals(pair.Value, current.ImageBase),
            "apiProxy" => !Equals(pair.Value, current.ApiProxy),
            "imageProxy" => !Equals(pair.Value, current.ImageProxy),
            "cookie" => !Equals(pair.Value, current.Cookie),
            _ => false
        }).ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal);
        if (changed.Count > 0) { await SaveDoubanSettingsAsync(changed, token); result.Applied = changed.Count; }
        else if (result.Unadopted == 0 && patch.Count > 0) result.Unchanged = patch.Count;
        return result;
    }

    internal async Task PreloadAsync(CancellationToken token = default)
    {
        await GetSettingsAsync(token);
        await GetDoubanSettingsAsync(token);
    }

    public Task<FilmMetadataSettings> GetSettingsAsync(CancellationToken token = default)
        => TrackAsync(async ct =>
        {
            var snapshot = await FilmMetadataSettingsStore.ReadTmdbAsync(database, ct);
            Settings = snapshot;
            return snapshot;
        }, token, writing: false);

    public Task<FilmMetadataSettings> SaveSettingsAsync(IReadOnlyDictionary<string, object?> patch,
        CancellationToken token = default)
    {
        ArgumentNullException.ThrowIfNull(patch);
        return TrackAsync(async ct =>
        {
            FilmMetadataSettings? previous = null;
            var (snapshot, changed) = await FilmMetadataSettingsStore.UpdateTmdbAsync(database,
                current => { previous = current; return ApplyTmdbPatch(current, patch); }, ct);
            Settings = snapshot;
            if (changed)
            {
                var before = previous!;
                var current = snapshot;
                var changedFields = new List<string>();
                if (before.ApiBase != current.ApiBase) changedFields.Add("apiBase");
                if (before.ImageBase != current.ImageBase) changedFields.Add("imageBase");
                if (before.ApiKey != current.ApiKey) changedFields.Add("apiKey");
                if (before.AccessToken != current.AccessToken) changedFields.Add("accessToken");
                if (before.Language != current.Language) changedFields.Add("language");
                if (before.Region != current.Region) changedFields.Add("region");
                if (before.IncludeAdult != current.IncludeAdult) changedFields.Add("includeAdult");
                if (changedFields.Count > 0) notifications?.NotifySettingsChanged(RuntimeSettingsChange.Tmdb(changedFields));
                Saved?.Invoke(this, EventArgs.Empty);
            }
            return snapshot;
        }, token, writing: true);
    }

    public Task<FilmDoubanSettings> GetDoubanSettingsAsync(CancellationToken token = default) =>
        TrackAsync(async ct => { var value = await FilmMetadataSettingsStore.ReadDoubanAsync(database, ct); DoubanSettings = value; return value; }, token, writing: false);

    public Task<FilmDoubanSettings> SaveDoubanSettingsAsync(IReadOnlyDictionary<string, object?> patch,
        CancellationToken token = default) =>
        TrackAsync(async ct =>
        {
            ArgumentNullException.ThrowIfNull(patch);
            FilmDoubanSettings? previous = null;
            var (snapshot, changed) = await FilmMetadataSettingsStore.UpdateDoubanAsync(database,
                current => { previous = current; return ApplyDoubanPatch(current, patch); }, ct);
            DoubanSettings = snapshot;
            if (changed)
            {
                var fields = new List<string>();
                if (previous!.ApiBase != snapshot.ApiBase) fields.Add("apiBase");
                if (previous.SearchBase != snapshot.SearchBase) fields.Add("searchBase");
                if (previous.ImageBase != snapshot.ImageBase) fields.Add("imageBase");
                if (previous.ApiProxy != snapshot.ApiProxy) fields.Add("apiProxy");
                if (previous.ImageProxy != snapshot.ImageProxy) fields.Add("imageProxy");
                if (previous.Cookie != snapshot.Cookie) fields.Add("cookie");
                if (fields.Count > 0) notifications?.NotifySettingsChanged(RuntimeSettingsChange.Douban(fields));
            }
            return snapshot;
        }, token, writing: true);

    private Task<T> TrackAsync<T>(Func<CancellationToken, Task<T>> operation, CancellationToken token, bool writing)
    {
        dispatcher.VerifyAccess();
        ObjectDisposedException.ThrowIf(closed, this);
        if (stopping) throw new BridgeException("CLOSED");
        token.ThrowIfCancellationRequested();
        var work = ExchangeAsync();
        pending.Add(work);
        _ = ReleaseAsync(work);
        return work;
        async Task<T> ExchangeAsync()
        {
            using var request = writing ? null : CancellationTokenSource.CreateLinkedTokenSource(token, reads.Token);
            return await operation(request?.Token ?? token);
        }
    }

    private static FilmMetadataSettings ApplyTmdbPatch(FilmMetadataSettings current, IReadOnlyDictionary<string, object?> patch)
    {
        var defaults = FilmMetadataSettingsStore.TmdbDefaults;
        var next = current;
        foreach (var (key, value) in patch)
        {
            next = key switch
            {
                "apiBase" => next with { ApiBase = NormalizeTextField(value, "apiBase", defaults.ApiBase) },
                "imageBase" => next with { ImageBase = NormalizeTextField(value, "imageBase", defaults.ImageBase) },
                "apiKey" => next with { ApiKey = NormalizeTextField(value, "apiKey", defaults.ApiKey) },
                "accessToken" => next with { AccessToken = NormalizeTextField(value, "accessToken", defaults.AccessToken) },
                "language" => next with { Language = NormalizeTextField(value, "language", defaults.Language) },
                "region" => next with { Region = NormalizeTextField(value, "region", defaults.Region) },
                "includeAdult" => next with { IncludeAdult = NormalizeBoolField(value) },
                _ => next
            };
        }
        return next;
    }

    private static FilmDoubanSettings ApplyDoubanPatch(FilmDoubanSettings current, IReadOnlyDictionary<string, object?> patch)
    {
        var defaults = FilmMetadataSettingsStore.DoubanDefaults;
        var next = current;
        foreach (var (key, value) in patch)
        {
            next = key switch
            {
                "apiBase" => next with { ApiBase = NormalizeTextField(value, "apiBase", defaults.ApiBase) },
                "searchBase" => next with { SearchBase = NormalizeTextField(value, "searchBase", defaults.SearchBase) },
                "imageBase" => next with { ImageBase = NormalizeTextField(value, "imageBase", defaults.ImageBase) },
                "apiProxy" => next with { ApiProxy = NormalizeTextField(value, "apiProxy", defaults.ApiProxy) },
                "imageProxy" => next with { ImageProxy = NormalizeTextField(value, "imageProxy", defaults.ImageProxy) },
                "cookie" => next with { Cookie = NormalizeTextField(value, "cookie", defaults.Cookie) },
                _ => next
            };
        }
        return next;
    }

    internal static bool TryNormalizeBoolField(object? value, out bool normalized)
    {
        normalized = value is true || value is JsonElement { ValueKind: JsonValueKind.True };
        return value is bool || value is JsonElement { ValueKind: JsonValueKind.True or JsonValueKind.False };
    }
    private static bool NormalizeBoolField(object? value) => TryNormalizeBoolField(value, out var result) ? result : throw new BridgeException("INVALID_REQUEST");
    private static string NormalizeTextField(object? raw, string fieldName, string fallback) => TryNormalizeTextField(raw, fieldName, fallback, out var result) ? result : throw new BridgeException("INVALID_REQUEST");
    internal static bool TryNormalizeTextField(object? raw, string fieldName, string fallback, out string normalized)
    {
        normalized = "";
        if (raw is null) return false;
        string? text = raw is string str ? str : raw is JsonElement { ValueKind: JsonValueKind.String } el ? el.GetString() : null;
        if (text is null) return false;
        if (text.Any(unit => unit <= '\u001f' || unit == '\u007f'))
            return false;
        bool proxy = fieldName.EndsWith("Proxy", StringComparison.Ordinal);
        if (!fieldName.EndsWith("Base", StringComparison.Ordinal) && !proxy)
        { normalized = text.Trim(FilmJson.InputWhitespace); return true; }
        if (text.Length == 0 && !proxy) text = fallback;
        if (text.Length == 0 && proxy) { normalized = text; return true; }
        var slots = Regex.Matches(text, @"\{(?:url|encodedUrl)\}");
        string address = Regex.Replace(text, @"\{(?:url|encodedUrl)\}", "https%3A%2F%2Fexample.invalid%2F");
        if (!Regex.IsMatch(text, @"^https?://", RegexOptions.IgnoreCase) ||
            text != text.Trim(FilmJson.InputWhitespace) || address.Any(c => char.IsWhiteSpace(c) || c == '\uFEFF') || address.Contains('\\') ||
            address.Contains('{') || address.Contains('}') || slots.Count > (proxy ? 1 : 0) ||
            slots.Count > 0 && !Regex.IsMatch(text, @"^https?://[^/?#{}]+[/?]", RegexOptions.IgnoreCase) ||
            !Uri.TryCreate(address, UriKind.Absolute, out var url) || url.Scheme is not ("http" or "https") ||
            text.Contains('#') || !proxy && text.Contains('?'))
            return false;
        normalized = proxy ? url.Scheme + text[text.IndexOf(':')..] : url.AbsoluteUri.TrimEnd('/');
        return true;
    }

    public Task ClearCacheAsync(string provider, CancellationToken token = default)
    {
        dispatcher.VerifyAccess();
        ObjectDisposedException.ThrowIf(closed, this);
        if (stopping) throw new BridgeException("CLOSED");
        if (provider is not ("tmdb" or "douban")) throw new BridgeException("INVALID_REQUEST");
        token.ThrowIfCancellationRequested();
        var work = ExchangeAsync();
        pending.Add(work);
        _ = ReleaseAsync(work);
        return work;

        async Task ExchangeAsync()
        {
            var reply = await runtime.CallAsync("film.data.invalidate", new { domain = provider }, token);
            if (!reply.GetProperty("ok").GetBoolean()) throw new BridgeException(reply.GetProperty("code").GetString()!);
        }
    }
    private async Task ReleaseAsync(Task work)
    {
        try { await work; }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.FilmCatalog, "metadata", "operation.settled", error: error);
        }
        pending.Remove(work);
    }
    public Task PrepareShutdownAsync()
    {
        dispatcher.VerifyAccess();
        if (preparation is not null) return preparation;
        stopping = true;
        reads.Cancel();
        return preparation = DrainAsync(pending.ToArray());
    }
    private static async Task DrainAsync(Task[] operations)
    {
        await Task.WhenAll(operations);
    }
    public ValueTask DisposeAsync()
    {
        dispatcher.VerifyAccess();
        if (disposal is not null) return new(disposal);
        var drained = PrepareShutdownAsync();
        closed = true;
        return new(disposal = CloseAsync(drained));
    }
    private async Task CloseAsync(Task drained)
    {
        try { await drained; }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            DebugLog.Warn(DebugCategories.FilmCatalog, "metadata", "close.settled", error: error);
        }
        reads.Dispose();
        Saved = null;
    }
}

internal sealed record FilmMetadataCache(string Status, string ErrorCode, JsonElement Components)
{
    internal static FilmMetadataCache? Read(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.Object) return null;
        string status = FilmJson.Text(value, "status");
        var components = FilmJson.Member(value, "components");
        return new(status, FilmJson.Text(FilmJson.Member(value, "error"), "code"),
            components.ValueKind == JsonValueKind.Object ? components.Clone() : default);
    }
}
