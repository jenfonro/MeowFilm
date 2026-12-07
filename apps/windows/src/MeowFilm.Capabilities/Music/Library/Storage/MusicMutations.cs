namespace MeowFilm.Capabilities.Library;

public sealed record MusicHistoryPlaylistMutation(
    string PlaylistId,
    MusicHistoryPlaylistRecord? Previous,
    MusicHistoryPlaylistRecord? Next,
    int Ordinal,
    bool Insert = false);

public sealed record MusicHistoryDayMutation(
    string DayDate,
    MusicHistoryDayRecord? Previous,
    MusicHistoryDayRecord? Next,
    int Ordinal,
    bool Insert = false);

public sealed record MusicSourceExclusionMutation(
    string ExclusionId,
    MusicSourceExclusionRecord? Next,
    int Ordinal);

public sealed record MusicLocalLyricMutation(
    string SongId,
    MusicLocalLyricRecord? Next,
    int Ordinal);

public sealed record MusicRecommendationCheckpointMutation(
    string CheckpointId,
    MusicRecommendationCheckpointRecord? Next);

