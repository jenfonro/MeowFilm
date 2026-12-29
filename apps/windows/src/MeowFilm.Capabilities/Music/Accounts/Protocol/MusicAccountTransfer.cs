using System.Text.Json;
using System.Text.Json.Nodes;

namespace MeowFilm.Capabilities.Accounts;

/// <summary>The credential projection shared by full-app and standalone transfers.</summary>
public static class MusicAccountTransfer
{
    public static IReadOnlyList<MusicAccountTransferEntry> Decode(JsonElement rows)
    {
        AccountRules.Require(rows.ValueKind == JsonValueKind.Array, "TRANSFER_FORMAT");
        var result = new List<MusicAccountTransferEntry>();
        var platforms = new HashSet<string>(StringComparer.Ordinal);
        foreach (var row in rows.EnumerateArray())
        {
            AccountRules.Required(row, ["platform", "userId", "credentials"], "TRANSFER_FORMAT");
            AccountRules.Require(row.GetProperty("platform").ValueKind == JsonValueKind.String && row.GetProperty("userId").ValueKind == JsonValueKind.String, "TRANSFER_FORMAT");
            string platform = row.GetProperty("platform").GetString()!;
            string userId = row.GetProperty("userId").GetString()!;
            AccountRules.Require(AccountRules.Platforms.Contains(platform) && platforms.Add(platform), "TRANSFER_FORMAT");
            var credentials = row.GetProperty("credentials");
            AccountRules.Require(credentials.ValueKind == JsonValueKind.Object, "TRANSFER_FORMAT");
            var parts = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var field in credentials.EnumerateObject())
                if (MusicAccountTransferCredentials.Consumed(platform, field.Name))
                {
                    AccountRules.Require(field.Value.ValueKind == JsonValueKind.String, "TRANSFER_FORMAT");
                    var key = MusicAccountTransferCredentials.NormalizeField(platform, field.Name);
                    string value = field.Value.GetString()!;
                    AccountRules.Require(!parts.TryGetValue(key, out var previous) || previous == value, "TRANSFER_FORMAT");
                    parts[key] = value;
                }
            result.Add(new(platform, userId, parts));
        }
        return result;
    }

    internal static IReadOnlyList<MusicAccountTransferEntry> DecodeSettings(JsonElement rows, out int unadopted)
    {
        AccountRules.Require(rows.ValueKind == JsonValueKind.Array, "TRANSFER_FORMAT");
        var result = new List<MusicAccountTransferEntry>(); var platforms = new HashSet<string>(StringComparer.Ordinal); unadopted = 0;
        foreach (var row in rows.EnumerateArray())
        {
            if (row.ValueKind == JsonValueKind.Object && row.TryGetProperty("userId", out var user) && user.ValueKind == JsonValueKind.Null && row.TryGetProperty("credentials", out var empty) && empty.ValueKind == JsonValueKind.Null) continue;
            try
            {
                using var document = JsonDocument.Parse("[" + row.GetRawText() + "]");
                var decoded = Decode(document.RootElement);
                var item = decoded.Single();
                if (!platforms.Add(item.Platform)) { unadopted++; continue; }
                result.Add(item);
            }
            catch (Exception error) when (error is MusicAccountException or InvalidOperationException or JsonException or ArgumentException)
            { unadopted++; }
        }
        return result;
    }

    public static JsonArray Encode(IReadOnlyList<MusicAccountTransferEntry> entries)
    {
        var rows = new JsonArray();
        foreach (var entry in entries)
        {
            var credentials = new JsonObject();
            foreach (var field in entry.Fields)
                if (MusicAccountTransferCredentials.Consumed(entry.Platform, field.Key)) credentials[field.Key] = field.Value;
            rows.Add(new JsonObject { ["platform"] = entry.Platform, ["userId"] = entry.UserId, ["credentials"] = credentials });
        }
        return rows;
    }
}
