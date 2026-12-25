using MeowFilm.Platform.Storage;
namespace MeowFilm.Capabilities.PlaybackCache;
internal sealed partial class MusicAudioFileCache
{
    private static IEnumerable<(long Id,long Bytes)> StreamEvictionRows(DatabaseSession db, int limit = 128) =>
        db.Query("SELECT rowid,file_size FROM windows_music_audio_files ORDER BY confirmed_at_ms,rowid LIMIT $limit", r => (r.GetInt64(0), r.GetInt64(1)), ("$limit", limit));
}
