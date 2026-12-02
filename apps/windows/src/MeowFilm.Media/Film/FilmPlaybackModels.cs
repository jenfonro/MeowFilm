namespace MeowFilm.Media;

public sealed record FilmPlaybackCandidate(string Id, Uri Address,
    IReadOnlyDictionary<string, string> Headers);

public sealed record FilmOutputObservation(NativePlaybackScope Scope, ulong SubmittedPictures,
    bool NativeHdr, bool ToneMapped, bool DolbyVision, bool HardwareDecoding, bool AudioDegraded);

public sealed record MpvDiagnostics(
    ulong SubmittedFrames,
    ulong DroppedFrames,
    ulong DecoderFrameDropCount,
    double CacheTimeSeconds,
    double DemuxerCacheDurationSeconds,
    double RenderFps,
    bool HardwareDecoding,
    bool ToneMapped,
    bool DisplayHdrEnabled,
    string LastError);

public enum FilmTrackKind { Video = 1, Audio = 2, Subtitle = 3 }

public sealed record FilmMediaTrack(int Index, FilmTrackKind Kind, string Codec,
    string Language, string Title, bool Selected);

public sealed record FilmMediaTracks(NativePlaybackScope Scope,
    IReadOnlyList<FilmMediaTrack> Video, IReadOnlyList<FilmMediaTrack> Audio,
    IReadOnlyList<FilmMediaTrack> Subtitles, int? VideoIndex, int? AudioIndex, int? SubtitleIndex);

public sealed record FilmMediaChapter(int Index, double StartSeconds, double EndSeconds, string Title);
