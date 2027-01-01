using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using System.Text.Json;
using MeowFilm.Core.Runtime;
using MeowFilm.Platform.Storage;
using System.Globalization;
using MeowFilm.Core;

namespace MeowFilm.Capabilities;

internal sealed record FilmPreferences(
    string[] RuleOrder,
    string[] PanOrder,
    string[] Keywords,
    string[] SiteCleanKeywords,
    bool IosAutoPrepare,
    string MetadataViewProvider = "tmdb",
    bool HistoryFastStart = false)
{
    private static readonly string[] ValidRuleOrder = ["quality", "pan", "keyword"];
    private static readonly string[] ValidPanOrder = ["yidong", "tianyi", "quark", "uc", "baidu"];

    internal static FilmPreferences Defaults => new(ValidRuleOrder.ToArray(),
        ValidPanOrder.ToArray(), [], ["直播", "体育", "听书", "舞曲", "哔哩"], true);

    internal static bool TryNormalizeList(string[]? value, out string[] items)
    {
        items = value?.Where(item => item is not null).Select(item => item.Trim(FilmJson.InputWhitespace)).ToArray() ?? [];
        return value is not null && items.Length == value.Length && items.All(item => item.Length > 0) && items.Distinct(StringComparer.OrdinalIgnoreCase).Count() == items.Length;
    }
    internal static bool TryNormalizeRuleOrder(string[]? value, out string[] items) => TryNormalizeList(value, out items) && items.Length == ValidRuleOrder.Length && items.All(item => ValidRuleOrder.Contains(item, StringComparer.Ordinal));
    internal static bool TryNormalizePanOrder(string[]? value, out string[] items)
    {
        if (!TryNormalizeList(value, out items) || items.Any(item => !ValidPanOrder.Contains(item, StringComparer.Ordinal))) return false;
        var supplied = items;
        items = supplied.Concat(ValidPanOrder.Where(item => !supplied.Contains(item, StringComparer.Ordinal))).ToArray();
        return true;
    }
    internal static string[] NormalizeList(string[]? value) => TryNormalizeList(value, out var items) ? items : throw new FilmPlaybackException("INVALID_PREFERENCES");
    internal static string[] NormalizeRuleOrder(string[]? value) => TryNormalizeRuleOrder(value, out var items) ? items : throw new FilmPlaybackException("INVALID_PREFERENCES");
    internal static string[] NormalizePanOrder(string[]? value) => TryNormalizePanOrder(value, out var items) ? items : throw new FilmPlaybackException("INVALID_PREFERENCES");

    internal static string NormalizeProvider(string? value)
    {
        if (value is not ("tmdb" or "douban"))
            throw new FilmPlaybackException("INVALID_PREFERENCES");
        return value;
    }

    internal bool ContentEquals(FilmPreferences? other) =>
        other is not null &&
        IosAutoPrepare == other.IosAutoPrepare &&
        HistoryFastStart == other.HistoryFastStart &&
        string.Equals(MetadataViewProvider, other.MetadataViewProvider, StringComparison.Ordinal) &&
        RuleOrder.AsSpan().SequenceEqual(other.RuleOrder) &&
        PanOrder.AsSpan().SequenceEqual(other.PanOrder) &&
        Keywords.AsSpan().SequenceEqual(other.Keywords) &&
        SiteCleanKeywords.AsSpan().SequenceEqual(other.SiteCleanKeywords);
}

internal sealed class FilmPlaybackSettings(IRuntimeClient runtime, IStorageDatabase database)
{
    private readonly FilmPlaybackSession.Transport client = new(runtime);
    private readonly IRuntimeSettingsNotifications? notifications = runtime as IRuntimeSettingsNotifications;
    internal FilmDanmakuSettingsStore Player { get; } = new(database);
    internal FilmPreferences? CachedPreferences { get; private set; }
    internal event EventHandler? LibraryChanged;
    internal void NotifyLibraryChanged() => LibraryChanged?.Invoke(this, EventArgs.Empty);

    internal async Task<FilmPreferences> ReadPreferencesAsync(CancellationToken token)
    { var value = await FilmPreferencesStore.ReadAsync(database, token); CachedPreferences = value; return value; }
    internal Task PreloadPreferencesAsync(CancellationToken token = default) => ReadPreferencesAsync(token);

    internal async Task<FilmPreferences> SavePreferencesAsync(FilmPreferences preferences, string? field = null)
    {
        FilmPreferences previous = null!;
        var (saved, changed) = await FilmPreferencesStore.UpdateAsync(database, current =>
        {
            previous = current;
            return field switch
            {
                "ruleOrder" => current with { RuleOrder = FilmPreferences.NormalizeRuleOrder(preferences.RuleOrder) },
                "panOrder" => current with { PanOrder = FilmPreferences.NormalizePanOrder(preferences.PanOrder) },
                "keywords" => current with { Keywords = FilmPreferences.NormalizeList(preferences.Keywords) },
                "siteCleanKeywords" => current with { SiteCleanKeywords = FilmPreferences.NormalizeList(preferences.SiteCleanKeywords) },
                "iosAutoPrepare" => current with { IosAutoPrepare = preferences.IosAutoPrepare },
                "historyFastStart" => current with { HistoryFastStart = preferences.HistoryFastStart },
                "metadataViewProvider" => current with { MetadataViewProvider = FilmPreferences.NormalizeProvider(preferences.MetadataViewProvider) },
                null => new FilmPreferences(
                    FilmPreferences.NormalizeRuleOrder(preferences.RuleOrder),
                    FilmPreferences.NormalizePanOrder(preferences.PanOrder),
                    FilmPreferences.NormalizeList(preferences.Keywords),
                    FilmPreferences.NormalizeList(preferences.SiteCleanKeywords),
                    preferences.IosAutoPrepare,
                    FilmPreferences.NormalizeProvider(preferences.MetadataViewProvider),
                    preferences.HistoryFastStart),
                _ => throw new FilmPlaybackException("INVALID_PREFERENCES")
            };
        }, CancellationToken.None).ConfigureAwait(false);
        CachedPreferences = saved;
        if (changed)
        {
            SyncOutboxHelper.NotifyCommitted("film_preferences", "singleton");
            var fields = new List<string>();
            if (!previous.RuleOrder.SequenceEqual(saved.RuleOrder)) fields.Add("ruleOrder");
            if (!previous.PanOrder.SequenceEqual(saved.PanOrder)) fields.Add("panOrder");
            if (!previous.Keywords.SequenceEqual(saved.Keywords)) fields.Add("keywords");
            if (!previous.SiteCleanKeywords.SequenceEqual(saved.SiteCleanKeywords)) fields.Add("siteCleanKeywords");
            if (previous.MetadataViewProvider != saved.MetadataViewProvider) fields.Add("metadataViewProvider");
            if (previous.HistoryFastStart != saved.HistoryFastStart) fields.Add("historyFastStart");
            if (fields.Count > 0) notifications?.NotifySettingsChanged(RuntimeSettingsChange.FilmPreferences(fields));
        }
        return saved;
    }
    internal Task<double?> TryReadPlaybackVolumeAsync(CancellationToken token = default) => database.ReadSnapshotAsync(db => db.TryQuerySingle("SELECT volume FROM playback_volume WHERE owner='film'", row => row.GetDouble(0), out var volume) ? (double?)volume : null, token);
    internal Task SavePlaybackVolumeAsync(double volume, CancellationToken token = default) => database.WriteAsync(db => { db.Execute("INSERT INTO playback_volume(owner,revision,volume) VALUES('film',1,$vol) ON CONFLICT(owner) DO UPDATE SET revision=playback_volume.revision+1,volume=excluded.volume", ("$vol", volume)); return true; }, token);
    internal async Task<JsonObject> ExportPreferencesTransferJsonAsync(CancellationToken token = default)
    {
        var p = await ReadPreferencesAsync(token);
        return new JsonObject { ["ruleOrder"] = ToJsonArray(p.RuleOrder), ["panOrder"] = ToJsonArray(p.PanOrder), ["keywords"] = ToJsonArray(p.Keywords), ["siteCleanKeywords"] = ToJsonArray(p.SiteCleanKeywords), ["iosAutoPrepare"] = p.IosAutoPrepare, ["metadataViewProvider"] = p.MetadataViewProvider, ["historyFastStart"] = p.HistoryFastStart };
    }
    internal async Task<SettingsTransferGroupResult> ImportPreferencesTransferJsonAsync(JsonElement el, CancellationToken token = default)
    {
        var result = new SettingsTransferGroupResult("film", "preferences");
        var current = await ReadPreferencesAsync(token);
        var next = current;
        if (el.TryGetProperty("ruleOrder", out var rawRo)) { if (TryGetStringArray(el, "ruleOrder", out var ro) && FilmPreferences.TryNormalizeRuleOrder(ro, out var nr)) next = next with { RuleOrder = nr }; else result.AddUnadopted("invalid_ruleOrder"); }
        if (el.TryGetProperty("panOrder", out var rawPo)) { if (TryGetStringArray(el, "panOrder", out var po) && FilmPreferences.TryNormalizePanOrder(po, out var np)) next = next with { PanOrder = np }; else result.AddUnadopted("invalid_panOrder"); }
        if (el.TryGetProperty("keywords", out var rawKw)) { if (TryGetStringArray(el, "keywords", out var kw) && FilmPreferences.TryNormalizeList(kw, out var nk)) next = next with { Keywords = nk }; else result.AddUnadopted("invalid_keywords"); }
        if (el.TryGetProperty("siteCleanKeywords", out var rawSc)) { if (TryGetStringArray(el, "siteCleanKeywords", out var sc) && FilmPreferences.TryNormalizeList(sc, out var ns)) next = next with { SiteCleanKeywords = ns }; else result.AddUnadopted("invalid_siteCleanKeywords"); }
        if (el.TryGetProperty("iosAutoPrepare", out var rawAp)) { if (TryGetBool(el, "iosAutoPrepare", out var ap)) next = next with { IosAutoPrepare = ap }; else result.AddUnadopted("invalid_iosAutoPrepare"); }
        if (el.TryGetProperty("metadataViewProvider", out var rawMp)) { if (TryGetString(el, "metadataViewProvider", out var mp) && mp is "tmdb" or "douban") next = next with { MetadataViewProvider = mp }; else result.AddUnadopted("invalid_metadataViewProvider"); }
        if (el.TryGetProperty("historyFastStart", out var rawFastStart)) { if (TryGetBool(el, "historyFastStart", out var fastStart)) next = next with { HistoryFastStart = fastStart }; else result.AddUnadopted("invalid_historyFastStart"); }
        if (!current.ContentEquals(next)) { await SavePreferencesAsync(next); result.Applied++; } else if (result.Unadopted == 0) result.Unchanged++;
        return result;
    }
    internal Task<JsonElement> ReadLibraryAsync(CancellationToken token) => client.CallAsync("library.get", new { historyTargetLimit = 200, includeFavorites = true }, token);
    internal async Task<JsonElement> RemoveBlocksByTargetAsync(string targetId)
    {
        var result = await client.CallAsync("library.remove", new { kind = "blocks", targetId });
        NotifyLibraryChanged(); return result;
    }
    internal async Task<JsonElement> RemoveManualsByTargetAsync(string targetId)
    {
        var result = await client.CallAsync("manual.update", new { action = "removeTarget", targetId });
        NotifyLibraryChanged(); return result;
    }
    internal Task<JsonElement> SearchTmdbTargetsAsync(string query, CancellationToken token) =>
        client.CallAsync("data.metadata.entry", new { provider = "tmdb", path = "/3/search/multi", query = new { query, page = 1 }, imageSize = "w500" }, token);
    internal Task<JsonElement> SearchSiteDetailsAsync(string sourceKey, string query, int page, CancellationToken token) =>
        client.CallAsync("source.search", new { sourceKey, query, page }, token);
    internal async Task<JsonElement> SaveManualAsync(JsonElement item)
    {
        var result = await client.CallAsync("manual.update", new { action = "save", item });
        NotifyLibraryChanged();
        return result;
    }
    internal async Task<JsonElement> RemoveManualAsync(string id)
    {
        var result = await client.CallAsync("manual.update", new { action = "remove", id });
        NotifyLibraryChanged();
        return result;
    }
    internal async Task<JsonElement> RemoveBlockAsync(JsonElement? block)
    {
        var result = await client.CallAsync("library.remove", new { kind = "blocks", block });
        NotifyLibraryChanged();
        return result;
    }
}

internal sealed record FilmManualMatchForm(
    string ExistingId,
    string TargetId,
    string Title,
    string Name,
    string Kind,
    string SourceKey,
    string DetailId,
    bool DetailIsNumber,
    string? Provider,
    string ShareUrl,
    string SharePassword,
    string SeasonText,
    bool Enabled,
    bool AutoDisable);

internal static class FilmManualMatchPayload
{
    internal static bool TryBuild(FilmManualMatchForm form, JsonElement storedValue,
        out JsonElement payload, out string? errorMessage)
    {
        payload = default;
        errorMessage = null;
        if (form.SeasonText.Length > 0 &&
            (!int.TryParse(form.SeasonText, NumberStyles.Integer, CultureInfo.InvariantCulture, out int season) || season < 0))
        {
            errorMessage = "季度编号无效";
            return false;
        }
        int parsedSeason = form.SeasonText.Length > 0
            ? int.Parse(form.SeasonText, NumberStyles.Integer, CultureInfo.InvariantCulture)
            : 0;
        string kind = form.Kind == "share" ? "share" : "site";
        var fields = new JsonObject
        {
            ["id"] = form.ExistingId.Length > 0 ? form.ExistingId : Guid.NewGuid().ToString(),
            ["targetId"] = form.TargetId.Trim(),
            ["title"] = form.Title.Trim(),
            ["kind"] = kind,
            ["enabled"] = form.Enabled,
            ["autoDisable"] = form.AutoDisable
        };
        if (form.Name.Length > 0) fields["name"] = form.Name;
        if (FilmJson.Integer(storedValue, "failureCount") is { } failures) fields["failureCount"] = failures;
        if (form.SeasonText.Length > 0) fields["seasonHint"] = parsedSeason;
        if (kind == "site")
        {
            fields["sourceKey"] = form.SourceKey;
            if (form.DetailIsNumber)
            {
                if (!long.TryParse(form.DetailId, NumberStyles.Integer, CultureInfo.InvariantCulture, out long detailId) ||
                    detailId is < -9007199254740991 or > 9007199254740991)
                {
                    errorMessage = "数字详情编号无效";
                    return false;
                }
                fields["detailId"] = detailId;
            }
            else fields["detailId"] = form.DetailId;
        }
        else
        {
            fields["provider"] = form.Provider;
            fields["share"] = new JsonObject { ["url"] = form.ShareUrl.Trim(), ["password"] = form.SharePassword };
        }
        payload = JsonSerializer.SerializeToElement(fields);
        return true;
    }
}
