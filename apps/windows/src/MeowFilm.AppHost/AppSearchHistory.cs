using System.Text.Json;
using System.Text.Json.Nodes;
using MeowFilm.Core;
using MeowFilm.Desktop;
using MeowFilm.Platform.Storage;

namespace MeowFilm.AppHost;

public sealed class AppSearchHistory(IStorageDatabase database) : IDesktopSearchHistory, IAsyncDisposable
{
    private readonly AppSettingsQueue queue = new();
    private volatile IReadOnlyList<DesktopSearchHistoryItem> items = [];

    public IReadOnlyList<DesktopSearchHistoryItem> Items => items;
    public event EventHandler? Changed;

    public Task LoadAsync(CancellationToken cancellationToken = default) => EnqueueAsync(async () =>
    {
        items = await database.ReadAsync(doc => doc.Query(
            "SELECT query_text, used_at_ms FROM windows_app_search_history ORDER BY used_at_ms DESC, query_text ASC",
            row => new DesktopSearchHistoryItem(row.GetString(0), row.GetInt64(1))), cancellationToken);
        Changed?.Invoke(this, EventArgs.Empty);
    });

    public Task RecordAsync(string query, CancellationToken cancellationToken = default)
    {
        string trimmed = query.Trim();
        if (trimmed.Length == 0 || trimmed.Any(char.IsControl)) throw new ArgumentException("Search query contains control characters.", nameof(query));
        return EnqueueAsync(async () =>
        {
            long usedAtMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            await database.WriteAsync(doc =>
            {
                doc.Execute("""
                    INSERT INTO windows_app_search_history(query_text, used_at_ms) VALUES($query, $used_at_ms)
                    ON CONFLICT(query_text) DO UPDATE SET used_at_ms = excluded.used_at_ms
                    """, ("$query", trimmed), ("$used_at_ms", usedAtMs));
                return true;
            }, cancellationToken);
            var next = new List<DesktopSearchHistoryItem> { new(trimmed, usedAtMs) };
            next.AddRange(items.Where(item => !string.Equals(item.Query, trimmed, StringComparison.Ordinal)));
            items = next;
            Changed?.Invoke(this, EventArgs.Empty);
        });
    }

    public Task RemoveAsync(string query, CancellationToken cancellationToken = default) => EnqueueAsync(async () =>
    {
        await database.WriteAsync(doc =>
        {
            doc.Execute("DELETE FROM windows_app_search_history WHERE query_text=$query", ("$query", query));
            return true;
        }, cancellationToken);
        items = items.Where(item => !string.Equals(item.Query, query, StringComparison.Ordinal)).ToArray();
        Changed?.Invoke(this, EventArgs.Empty);
    });

    public Task ClearAsync(CancellationToken cancellationToken = default) => EnqueueAsync(async () =>
    {
        await database.WriteAsync(doc =>
        {
            doc.Execute("DELETE FROM windows_app_search_history");
            return true;
        }, cancellationToken);
        items = [];
        Changed?.Invoke(this, EventArgs.Empty);
    });

    public Task<JsonArray> ExportTransferJsonAsync(CancellationToken ct = default) => queue.Enqueue(() => database.ReadAsync(doc =>
    {
        var result = new JsonArray();
        foreach (var item in doc.Query(
            "SELECT query_text, used_at_ms FROM windows_app_search_history ORDER BY used_at_ms DESC, query_text ASC",
            row => new DesktopSearchHistoryItem(row.GetString(0), row.GetInt64(1))))
            result.Add(new JsonObject { ["query"] = item.Query, ["usedAtMs"] = item.UsedAtMs });
        return result;
    }, ct));

    public Task<SettingsTransferGroupResult> ImportTransferJsonAsync(JsonElement array, CancellationToken ct = default) => queue.Enqueue(async () =>
    {
        var result = new SettingsTransferGroupResult("personalData", "searchHistory");
        if (array.ValueKind != JsonValueKind.Array)
        {
            result.AddUnadopted("invalid_section");
            return result;
        }
        var incoming = new Dictionary<string, long>(StringComparer.Ordinal);
        foreach (var element in array.EnumerateArray())
        {
            if (element.ValueKind != JsonValueKind.Object || !element.TryGetProperty("query", out var queryValue) ||
                queryValue.ValueKind != JsonValueKind.String || string.IsNullOrWhiteSpace(queryValue.GetString()) ||
                !element.TryGetProperty("usedAtMs", out var usedValue) || !usedValue.TryGetInt64(out long usedAtMs) || usedAtMs < 0)
            {
                result.AddUnadopted("invalid_item");
                continue;
            }
            string query = queryValue.GetString()!;
            incoming[query] = incoming.TryGetValue(query, out var previous) ? Math.Max(previous, usedAtMs) : usedAtMs;
        }
        var existing = await database.ReadAsync(doc => doc.Query(
            "SELECT query_text, used_at_ms FROM windows_app_search_history",
            row => new DesktopSearchHistoryItem(row.GetString(0), row.GetInt64(1))), ct);
        if (array.GetArrayLength() == 0)
        {
            result.Removed = existing.Count;
            result.ExplicitlyCleared = true;
            await database.WriteAsync(doc => { doc.Execute("DELETE FROM windows_app_search_history"); return true; }, ct);
        }
        else if (incoming.Count > 0)
        {
            foreach (var item in incoming)
            {
                var current = existing.FirstOrDefault(entry => string.Equals(entry.Query, item.Key, StringComparison.Ordinal));
                if (current is null) result.Applied++;
                else if (item.Value <= current.UsedAtMs) result.Unchanged++;
                else result.Applied++;
            }
            await database.WriteAsync(doc =>
            {
                foreach (var item in incoming)
                    doc.Execute("INSERT INTO windows_app_search_history(query_text,used_at_ms) VALUES($query,$time) ON CONFLICT(query_text) DO UPDATE SET used_at_ms=max(windows_app_search_history.used_at_ms,excluded.used_at_ms)", ("$query", item.Key), ("$time", item.Value));
                return true;
            }, ct);
        }
        Dictionary<string, long> merged = array.GetArrayLength() == 0 ? new(StringComparer.Ordinal) : existing.ToDictionary(item => item.Query, item => item.UsedAtMs, StringComparer.Ordinal);
        foreach (var item in incoming) merged[item.Key] = merged.TryGetValue(item.Key, out var previous) ? Math.Max(previous, item.Value) : item.Value;
        items = merged.OrderByDescending(item => item.Value).ThenBy(item => item.Key, StringComparer.Ordinal).Select(item => new DesktopSearchHistoryItem(item.Key, item.Value)).ToArray();
        if (incoming.Count > 0 || array.GetArrayLength() == 0) Changed?.Invoke(this, EventArgs.Empty);
        return result;
    });

    private Task EnqueueAsync(Func<Task> operation) => queue.Enqueue(operation);

    public async ValueTask DisposeAsync()
    {
        await queue.CloseAsync();
    }
}
