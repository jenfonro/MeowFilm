// SPDX-License-Identifier: GPL-3.0-only
using System.Text.Json;
using MeowFilm.Capabilities.Accounts;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;

namespace MeowFilm.Capabilities.Search;

public sealed record MusicSearchDiscoveryHot(string Keyword, double? Score);
public sealed record MusicSearchDiscoveryChart(string Id, string Name, string Cover, long? Count, string Creator, JsonElement[] Songs);
public sealed record MusicSearchDiscoveryFailure(string Stage, string? ChartId, string Code);
public sealed record MusicSearchDiscoverySnapshot(MusicSearchDiscoveryHot[] Hot, string[] Suggestions, string[] Recommended,
    MusicSearchDiscoveryChart[] Charts, MusicSearchDiscoveryFailure[] Failures, long FetchedAt);

/// <summary>Account-scoped discovery reads survive page deactivation and settle into the memory cache.</summary>
internal sealed class NativeMusicSearchDiscovery(MusicAccountOwner accounts, MusicPlatformClient client, MusicSongService songs) : IAsyncDisposable
{
    private static readonly JsonSerializerOptions Json = new() { PropertyNameCaseInsensitive = true };
    private readonly Dictionary<string, Task<MusicSearchDiscoverySnapshot>> flights = [];
    private readonly Dictionary<string, MusicSearchDiscoverySnapshot> cache = [];
    private readonly MusicCatalogSongs projection = new(songs);
    private string activeAccount = "";
    private int offset;
    internal async Task<MusicSearchDiscoverySnapshot> ReadAsync(bool refresh = false, CancellationToken cancellationToken = default)
    {
        var session = await accounts.AcquireAsync("wy", cancellationToken).ConfigureAwait(false);
        string account = session is null ? "public" : session.Scope + "/" + session.UserId;
        Task<MusicSearchDiscoverySnapshot> work;
        lock (flights)
        {
            activeAccount = account;
            if (!refresh && cache.TryGetValue(account, out var value)) return value;
            if (!flights.TryGetValue(account, out work!)) flights[account] = work = Read();
        }
        return await work.WaitAsync(cancellationToken).ConfigureAwait(false);
        async Task<MusicSearchDiscoverySnapshot> Read()
        {
            await Task.Yield();
            try
            {
                var reply = await client.RequestAsync("wy", "searchDiscovery", new { refresh }, session, CancellationToken.None).ConfigureAwait(false);
                reply = await projection.AdoptAsync(reply, MusicPlatformSongShape.Discovery).ConfigureAwait(false);
                var suggestions = reply.GetProperty("suggestions").Deserialize<string[]>(Json)!;
                var result = new MusicSearchDiscoverySnapshot(reply.GetProperty("hot").Deserialize<MusicSearchDiscoveryHot[]>(Json)!,
                    suggestions, suggestions.Take(6).ToArray(), reply.GetProperty("charts").Deserialize<MusicSearchDiscoveryChart[]>(Json)!,
                    reply.GetProperty("failures").Deserialize<MusicSearchDiscoveryFailure[]>(Json)!, reply.GetProperty("fetchedAt").GetInt64());
                lock (flights) if (session is null || accounts.IsCurrent(session)) cache[account] = result;
                return result;
            }
            finally { lock (flights) flights.Remove(account); }
        }
    }
    internal MusicSearchDiscoverySnapshot Rotate()
    {
        lock (flights)
        {
            if (!cache.TryGetValue(activeAccount, out var value))
                return new([], [], [], [], [], 0);
            offset = value.Suggestions.Length == 0 ? 0 : (offset + 6) % value.Suggestions.Length;
            return value with { Recommended = value.Suggestions.Skip(offset).Concat(value.Suggestions.Take(offset)).Take(6).ToArray() };
        }
    }
    internal void Invalidate(string? platform = null)
    { if (platform is not (null or "wy")) return; lock (flights) { cache.Clear(); activeAccount = ""; } }
    public async ValueTask DisposeAsync()
    { Task[] pending; lock (flights) pending = flights.Values.Cast<Task>().ToArray(); await Task.WhenAll(pending).ConfigureAwait(false); }
}
