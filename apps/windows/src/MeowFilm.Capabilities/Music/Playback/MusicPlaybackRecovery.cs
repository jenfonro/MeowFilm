namespace MeowFilm.Capabilities;

/// <summary>A single expiry covers source resolution, native preparation and commit.</summary>
internal sealed class MusicPlaybackRecovery : IDisposable
{
    private CancellationTokenSource? expiry;
    internal async Task HandoffAsync(bool automatic, Func<CancellationToken, Func<bool>, Task> handoff)
    {
        Dispose();
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(automatic ? 55 : 20));
        expiry = deadline;
        try { await handoff(deadline.Token, () => ReferenceEquals(expiry, deadline)); }
        finally { if (ReferenceEquals(expiry, deadline)) expiry = null; }
    }
    public void Dispose() { expiry?.Cancel(); expiry = null; }
}
