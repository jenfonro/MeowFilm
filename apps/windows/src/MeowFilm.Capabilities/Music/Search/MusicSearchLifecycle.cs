namespace MeowFilm.Capabilities.Search;

public sealed partial class MusicSearchCoordinator
{
    public async Task PrepareShutdownAsync(CancellationToken cancellationToken = default)
    {
        Task[] pending;
        lock (gate) { stopping = true; foreach (var query in queries.Values) query.Retired = true; pending = queries.Values.Select(query => query.Work).ToArray(); }
        await Task.WhenAll(pending).ConfigureAwait(false);
    }
    public Task CancelShutdownPreparationAsync(CancellationToken cancellationToken = default)
    { lock (gate) { stopping = false; active.Clear(); } return Task.CompletedTask; }
    public async ValueTask DisposeAsync()
    { await PrepareShutdownAsync().ConfigureAwait(false); lock (gate) { closed = true; queries.Clear(); active.Clear(); cache.Clear(); } }
}
