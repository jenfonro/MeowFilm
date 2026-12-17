using MeowFilm.Capabilities.Library;

namespace MeowFilm.Capabilities;

/// <summary>The only queue admission port used by catalog, search and library surfaces.</summary>
public interface IMusicPlayIntent
{
    Task PlayAsync(IReadOnlyList<MusicSongRecord> songs, int index = 0,
        MusicPlayContextRecord? context = null, MusicQueueSourceRecord? source = null);
    Task EnqueueAsync(IReadOnlyList<MusicSongRecord> songs, bool next = false, MusicPlayContextRecord? context = null);
    Task SelectAsync(string entryId);
    Task AdoptQueueAsync(MusicQueueStateRecord next);
}

public sealed class MusicPlayIntent(MusicQueueService queue, MusicPlaybackCoordinator playback) : IMusicPlayIntent
{
    public async Task PlayAsync(IReadOnlyList<MusicSongRecord> songs, int index = 0,
        MusicPlayContextRecord? context = null, MusicQueueSourceRecord? source = null)
    {
        var saved = await queue.ReplaceQueueAsync(songs, index, context, source);
        await playback.PlayQueueAsync(saved);
    }

    public async Task EnqueueAsync(IReadOnlyList<MusicSongRecord> songs, bool next = false,
        MusicPlayContextRecord? context = null)
    {
        var saved = await queue.AppendQueueAsync(songs, context, next);
        await playback.RefreshQueueAsync(saved);
    }

    public async Task SelectAsync(string entryId) => await playback.PlayQueueAsync(await queue.SelectQueueEntryAsync(entryId));
    public Task AdoptQueueAsync(MusicQueueStateRecord next) => playback.AdoptActiveQueueAsync(next);
}
