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
                    parts[field.Name] = field.Value.GetString()!;
                }
            result.Add(new(platform, userId, parts));
        }
        foreach (var entry in result) _ = MusicAccountTransferCredentials.Cookie(entry);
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
