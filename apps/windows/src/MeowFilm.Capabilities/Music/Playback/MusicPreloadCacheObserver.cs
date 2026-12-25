using MeowFilm.Capabilities.Library;
using System.Collections.Concurrent;
using MeowFilm.Capabilities.PlaybackCache;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities;

/// <summary>Background observation owns speculative media until the active occurrence changes.</summary>
internal sealed class MusicPreloadCacheObserver(MusicQueueService queue, MusicSongService songs,
    MusicSourceResolver resolver, MusicAudioFileCache files) : IAsyncDisposable
{
    private string? observedEntry;
    private MusicSourceSession? session;
    private Task work = Task.CompletedTask;
    private readonly ConcurrentDictionary<MusicSourceSession, Task> retired = new();
    private readonly object gate = new();
    private volatile bool closed;
    internal void Observe(string entry, double position, double duration)
    {
        lock (gate)
        {
            if (closed || duration <= 0 || duration - position > 30 || observedEntry == entry || !work.IsCompleted) return;
            observedEntry = entry;
            work = PrepareAsync(entry);
        }
    }
    internal async Task DrainAsync()
    {
        await work;
        await Task.WhenAll(retired.Values);
    }
    internal void Retire()
    {
        lock (gate)
        {
            observedEntry = null;
            if (session is not { } previous) return;
            session = null;
            var drain = previous.DisposeAsync().AsTask().ContinueWith(async _ => await previous.DrainAsync(), TaskScheduler.Default).Unwrap();
            retired[previous] = drain;
            _ = drain.ContinueWith(_ => retired.TryRemove(KeyValuePair.Create(previous, drain)), TaskScheduler.Default);
        }
    }
    private async Task PrepareAsync(string entry)
    {
        MusicSourceSession? prepared = null;
        try
        {
            var state = await queue.ReadQueueAsync();
            if (state.CurrentId != entry || observedEntry != entry || closed) return;
            int index = Array.FindIndex(state.Entries, item => item.EntryId == entry) + 1;
            string? nextId = state.Priority.FirstOrDefault() ?? (index < state.Entries.Length ? state.Entries[index].EntryId : null);
            if (nextId is null) return;
            var next = state.Entries.Single(item => item.EntryId == nextId);
            var song = await songs.ReadSongAsync(next.SongId);
            if (song is null || !NativeMusicSong.IsOnline(song) || observedEntry != entry || closed) return;
            prepared = await resolver.CreateAsync(song);
            if (observedEntry != entry || closed) return;
            session = prepared;
            if (observedEntry != entry || closed)
            { Interlocked.CompareExchange(ref session, null, prepared); return; }
            var resolved = await prepared.ResolveAsync();
            bool Current() => !closed && observedEntry == entry && ReferenceEquals(session, prepared) && prepared.IsActive;
            if (!Current()) return;
            resolved.Authority?.Invoke();
            if (resolved.Uri is null || System.IO.Path.GetExtension(resolved.Uri.AbsolutePath).ToLowerInvariant() is ".m3u" or ".m3u8") return;
            prepared.Own(files.Prepare(resolved.EffectiveFileScope, song.SongId, resolved.EffectiveFileSignature,
                new(true, resolved.Uri.AbsoluteUri, resolved.Headers, resolved.ExpiresAt, resolved.Receipt),
                Current, CancellationToken.None, speculative: true));
        }
        catch (OperationCanceledException) when (closed || observedEntry != entry) { }
        catch (Exception error)
        {
            DebugLog.Debug(DebugCategories.MusicPlayback, "preload", "cache.failed", new { error = error.Message });
        }
        finally { if (prepared is not null && !ReferenceEquals(session, prepared)) { await prepared.DisposeAsync(); await prepared.DrainAsync(); } }
    }
    public async ValueTask DisposeAsync()
    {
        closed = true;
        var pending = session;
        Retire(); await work;
        if (pending is not null) await pending.DrainAsync();
        await Task.WhenAll(retired.Values);
    }
}
