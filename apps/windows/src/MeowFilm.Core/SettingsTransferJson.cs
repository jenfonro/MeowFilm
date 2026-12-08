using System.Text.Json;
using System.Text.Json.Nodes;

namespace MeowFilm.Core;

public static class SettingsTransferJson
{
    public static JsonArray ToJsonArray(IEnumerable<string> items)
    {
        var arr = new JsonArray();
        foreach (string item in items) arr.Add(item);
        return arr;
    }

    public static string[] NormalizeOrderedSubset(IEnumerable<string> items, string[] allowed, bool appendMissing)
    {
        var allowedSet = allowed.ToHashSet(StringComparer.Ordinal);
        var list = new List<string>();
        foreach (string raw in items)
        {
            if (allowedSet.Contains(raw) && !list.Contains(raw, StringComparer.Ordinal))
                list.Add(raw);
        }
        if (appendMissing)
        {
            foreach (string a in allowed)
                if (!list.Contains(a, StringComparer.Ordinal))
                    list.Add(a);
        }
        return list.ToArray();
    }

    public static Dictionary<string, string> ReadStringDict(JsonElement obj, string prop)
    {
        var dict = new Dictionary<string, string>(StringComparer.Ordinal);
        if (!TryGetObject(obj, prop, out var sub)) return dict;
        foreach (var p in sub.EnumerateObject())
            if (p.Value.ValueKind == JsonValueKind.String && p.Value.GetString() is { } s)
                dict[p.Name] = s;
        return dict;
    }

    public static bool TryGetObject(JsonElement obj, string prop, out JsonElement value)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(prop, out value) && value.ValueKind == JsonValueKind.Object)
            return true;
        value = default;
        return false;
    }

    public static bool TryGetArray(JsonElement obj, string prop, out JsonElement value)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(prop, out value) && value.ValueKind == JsonValueKind.Array)
            return true;
        value = default;
        return false;
    }

    public static bool TryGetString(JsonElement obj, string prop, out string value)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(prop, out var el) &&
            el.ValueKind == JsonValueKind.String && el.GetString() is { } s)
        {
            value = s;
            return true;
        }
        value = "";
        return false;
    }

    public static bool TryGetBool(JsonElement obj, string prop, out bool value)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(prop, out var el) &&
            el.ValueKind is JsonValueKind.True or JsonValueKind.False)
        {
            value = el.GetBoolean();
            return true;
        }
        value = false;
        return false;
    }

    public static bool TryGetInt32(JsonElement obj, string prop, out int value)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(prop, out var el) &&
            el.ValueKind == JsonValueKind.Number && el.TryGetInt32(out value))
            return true;
        value = 0;
        return false;
    }

    public static bool TryGetInt64(JsonElement obj, string prop, out long value)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(prop, out var el) &&
            el.ValueKind == JsonValueKind.Number && el.TryGetInt64(out value))
            return true;
        value = 0;
        return false;
    }

    public static bool TryGetDouble(JsonElement obj, string prop, out double value)
    {
        if (obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(prop, out var el) &&
            el.ValueKind == JsonValueKind.Number && el.TryGetDouble(out value) && double.IsFinite(value))
            return true;
        value = 0;
        return false;
    }

    public static bool TryGetStringArray(JsonElement obj, string prop, out string[] values)
    {
        if (TryGetArray(obj, prop, out var arr))
        {
            var list = new List<string>();
            foreach (var item in arr.EnumerateArray())
                if (item.ValueKind == JsonValueKind.String && item.GetString() is { } s)
                    list.Add(s);
            values = list.ToArray();
            return true;
        }
        values = [];
        return false;
    }
}
