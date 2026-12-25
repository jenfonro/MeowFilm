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

    private Task EnqueueAsync(Func<Task> operation) => queue.Enqueue(operation);

    public async ValueTask DisposeAsync()
    {
        await queue.CloseAsync();
    }
}
