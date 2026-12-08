using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace MeowFilm.Core.Debug;

public sealed record DebugTab(
    [property: JsonPropertyName("group")] string Group,
    [property: JsonPropertyName("index")] int Index,
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("title")] string Title,
    [property: JsonPropertyName("selected")] bool Selected,
    [property: JsonPropertyName("enabled")] bool Enabled = true);

public sealed record DebugFilter(
    [property: JsonPropertyName("group")] string Group,
    [property: JsonPropertyName("index")] int Index,
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("title")] string Title,
    [property: JsonPropertyName("selected")] bool Selected);

public sealed record DebugSectionItem(
    [property: JsonPropertyName("index")] int Index,
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("title")] string Title,
    [property: JsonPropertyName("subtitle")] string? Subtitle = null,
    [property: JsonPropertyName("badge")] string? Badge = null,
    [property: JsonPropertyName("coverUrl")] string? CoverUrl = null,
    IReadOnlyList<string>? Actions = null,
    object? Meta = null)
{
    [JsonPropertyName("actions")] public IReadOnlyList<string> Actions { get; init; } = Actions ?? ["open"];
    [JsonPropertyName("meta")] public object Meta { get; init; } = Meta ?? new { };
}

public sealed record DebugSection(
    [property: JsonPropertyName("index")] int Index,
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("title")] string Title,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("layout")] string Layout,
    [property: JsonPropertyName("hasMore")] bool HasMore,
    [property: JsonPropertyName("itemCount")] int ItemCount,
    [property: JsonPropertyName("items")] IReadOnlyList<object> Items);

public sealed record DebugRow(
    [property: JsonPropertyName("index")] int Index,
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("title")] string Title,
    [property: JsonPropertyName("subtitle")] string? Subtitle = null,
    [property: JsonPropertyName("selected")] bool Selected = false,
    [property: JsonPropertyName("state")] string? State = null,
    IReadOnlyList<string>? Actions = null,
    object? Meta = null)
{
    [JsonPropertyName("actions")] public IReadOnlyList<string> Actions { get; init; } = Actions ?? Array.Empty<string>();
    [JsonPropertyName("meta")] public object Meta { get; init; } = Meta ?? new { };
}

public sealed record DebugContent(
    [property: JsonPropertyName("target")] string Target,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("loading")] bool Loading = false,
    [property: JsonPropertyName("error")] object? Error = null,
    IReadOnlyList<object>? Tabs = null,
    IReadOnlyList<object>? Filters = null,
    IReadOnlyList<object>? Sections = null,
    IReadOnlyList<object>? Rows = null,
    [property: JsonPropertyName("hasMore")] bool HasMore = false,
    [property: JsonPropertyName("detail")] object? Detail = null,
    [property: JsonPropertyName("player")] object? Player = null,
    [property: JsonPropertyName("reader")] object? Reader = null,
    [property: JsonPropertyName("settings")] object? Settings = null)
{
    [JsonPropertyName("tabs")] public IReadOnlyList<object> Tabs { get; init; } = Tabs ?? Array.Empty<object>();
    [JsonPropertyName("filters")] public IReadOnlyList<object> Filters { get; init; } = Filters ?? Array.Empty<object>();
    [JsonPropertyName("sections")] public IReadOnlyList<object> Sections { get; init; } = Sections ?? Array.Empty<object>();
    [JsonPropertyName("rows")] public IReadOnlyList<object> Rows { get; init; } = Rows ?? Array.Empty<object>();
    [JsonExtensionData] public Dictionary<string, JsonElement>? Extra { get; init; }

    public DebugContent WithExtra(object extra)
    {
        var fields = Extra is null ? new Dictionary<string, JsonElement>(StringComparer.Ordinal) : new Dictionary<string, JsonElement>(Extra, StringComparer.Ordinal);
        foreach (var property in JsonSerializer.SerializeToElement(extra).EnumerateObject())
            fields[property.Name] = property.Value;
        return this with { Extra = fields };
    }
}

public static class DebugParams
{
    public static string? GetString(JsonElement? parameters, string name) =>
        parameters is { ValueKind: JsonValueKind.Object } obj &&
        obj.TryGetProperty(name, out var prop) && prop.ValueKind == JsonValueKind.String ? prop.GetString() : null;
    public static int? GetInt(JsonElement? parameters, string name) =>
        parameters is { ValueKind: JsonValueKind.Object } obj &&
        obj.TryGetProperty(name, out var prop) && prop.ValueKind == JsonValueKind.Number && prop.TryGetInt32(out var value) ? value : null;
    public static double? GetDouble(JsonElement? parameters, string name) =>
        parameters is { ValueKind: JsonValueKind.Object } obj &&
        obj.TryGetProperty(name, out var prop) && prop.ValueKind == JsonValueKind.Number && prop.TryGetDouble(out var value) ? value : null;
    public static bool? GetBool(JsonElement? parameters, string name) =>
        parameters is { ValueKind: JsonValueKind.Object } obj &&
        obj.TryGetProperty(name, out var prop) && prop.ValueKind is JsonValueKind.True or JsonValueKind.False ? prop.GetBoolean() : null;
    public static string RequireString(JsonElement? parameters, string name) =>
        GetString(parameters, name) is { Length: > 0 } value ? value : throw DebugApiException.InvalidArgument($"Field '{name}' must be a non-empty string.");
    public static int RequireInt(JsonElement? parameters, string name) =>
        GetInt(parameters, name) ?? throw DebugApiException.InvalidArgument($"Field '{name}' must be an integer.");
    public static double RequireDouble(JsonElement? parameters, string name) =>
        GetDouble(parameters, name) ?? throw DebugApiException.InvalidArgument($"Field '{name}' must be a number.");
    public static HashSet<string> GetStringSet(JsonElement? parameters, string name)
    {
        var result = new HashSet<string>(StringComparer.Ordinal);
        if (parameters is { ValueKind: JsonValueKind.Object } obj && obj.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.Array)
            foreach (var item in value.EnumerateArray())
                if (item.ValueKind == JsonValueKind.String && item.GetString() is { } text) result.Add(text);
        return result;
    }
    public static int? ParseTrackIndex(JsonElement? parameters)
    {
        if (GetInt(parameters, "id") is { } id) return id;
        if (GetInt(parameters, "index") is { } index) return index;
        foreach (var key in new[] { "id", "index" })
            if (int.TryParse(GetString(parameters, key), NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsed)) return parsed;
        return null;
    }
}

public static class DebugLookup
{
    public static int ResolveIndex<T>(IReadOnlyList<T> items, JsonElement? parameters, string label,
        Func<T, string, bool>? matches = null, IReadOnlyList<string>? indexKeys = null,
        IReadOnlyList<string>? idKeys = null, int? defaultIndex = 0)
    {
        foreach (var key in indexKeys ?? ["index"])
            if (DebugParams.GetInt(parameters, key) is { } index) return CheckIndex(index);
        foreach (var key in idKeys ?? ["id", "title"])
            if (DebugParams.GetString(parameters, key) is { Length: > 0 } id)
            {
                for (int i = 0; i < items.Count; i++)
                    if (matches?.Invoke(items[i], id) == true) return i;
                throw DebugApiException.NotFound($"{label} not found: '{id}'.");
            }
        return defaultIndex is { } fallback ? CheckIndex(fallback) : throw DebugApiException.InvalidArgument($"{label} requires an index or id.");

        int CheckIndex(int index) => index >= 0 && index < items.Count ? index : throw DebugApiException.InvalidArgument($"{label} index out of range: {index}.");
    }

    public static T ResolveItem<T>(IReadOnlyList<T> items, JsonElement? parameters, string label,
        Func<T, string, bool>? matches = null, IReadOnlyList<string>? indexKeys = null,
        IReadOnlyList<string>? idKeys = null, int? defaultIndex = 0) =>
        items[ResolveIndex(items, parameters, label, matches, indexKeys, idKeys, defaultIndex)];
    public static T ResolveSection<T>(IReadOnlyList<T> items, JsonElement? parameters, string label = "Section", Func<T, string, bool>? matches = null) =>
        ResolveItem(items, parameters, label, matches, ["sectionIndex", "index"], ["sectionId", "id", "title"]);
    public static T ResolveSectionItem<T>(IReadOnlyList<T> items, JsonElement? parameters, string label = "Item", Func<T, string, bool>? matches = null) =>
        ResolveItem(items, parameters, label, matches, ["itemIndex", "index"], ["itemId", "id", "title"]);
    public static T ResolveListItem<T>(IReadOnlyList<T> items, JsonElement? parameters, string label = "Item", Func<T, string, bool>? matches = null) =>
        ResolveItem(items, parameters, label, matches, ["index", "itemIndex"], ["id", "itemId", "title"]);
    public static T ResolveTab<T>(IReadOnlyList<T> items, JsonElement? parameters, string label = "Tab", Func<T, string, bool>? matches = null) =>
        ResolveItem(items, parameters, label, matches, defaultIndex: null);
}
