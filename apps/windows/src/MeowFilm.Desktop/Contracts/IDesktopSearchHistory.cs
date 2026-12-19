namespace MeowFilm.Desktop;

public sealed record DesktopSearchHistoryItem(string Query, long UsedAtMs);

public interface IDesktopSearchHistory
{
    IReadOnlyList<DesktopSearchHistoryItem> Items { get; }
    event EventHandler? Changed;
    Task RecordAsync(string query, CancellationToken cancellationToken = default);
    Task RemoveAsync(string query, CancellationToken cancellationToken = default);
    Task ClearAsync(CancellationToken cancellationToken = default);
}
