namespace MeowFilm.Media;

public sealed record FilmSurfaceDescription(nint Window, int Width, int Height, float ScaleX, float ScaleY,
    bool Visible, double DipWidth, double DipHeight);

public interface IFilmVideoTarget
{
    event EventHandler? TargetChanged;
    FilmSurfaceDescription Describe();
    Task WaitForTargetAsync(CancellationToken cancellationToken);
    Task BindSwapChainAsync(nint swapChain);
}

public sealed class FilmPlaybackFailedEventArgs(string errorCode, bool duringUserSeek) : EventArgs
{
    public string ErrorCode { get; } = errorCode;
    public bool DuringUserSeek { get; } = duringUserSeek;
}

public sealed record FilmPlaybackCandidate(string Id, Uri Address,
    IReadOnlyDictionary<string, string> Headers, Uri? DisplayAddress = null);

public sealed record FilmOutputObservation(ulong SubmittedPictures,
    bool NativeHdr, bool ToneMapped, bool DolbyVision, bool HardwareDecoding, bool AudioDegraded);

public sealed record MpvDiagnostics(
    ulong SubmittedFrames,
    ulong DroppedFrames,
    ulong DecoderFrameDropCount,
    double? CacheTimeSeconds,
    double? DemuxerCacheDurationSeconds,
    double? RenderFps,
    bool HardwareDecoding,
    bool ToneMapped,
    bool DisplayHdrEnabled,
    string LastError,
    double AvSyncSeconds,
    string? HwdecCurrent,
    string? VideoPixelFormat,
    string? VideoHwPixelFormat);

public enum FilmTrackKind { Video = 1, Audio = 2, Subtitle = 3 }

public sealed record FilmMediaTrack(int Index, FilmTrackKind Kind, string Codec,
    string Language, string Title, bool Selected);

public sealed record FilmMediaTracks(
    IReadOnlyList<FilmMediaTrack> Video, IReadOnlyList<FilmMediaTrack> Audio,
    IReadOnlyList<FilmMediaTrack> Subtitles, int? VideoIndex, int? AudioIndex, int? SubtitleIndex);

public sealed record FilmMediaChapter(int Index, double StartSeconds, double EndSeconds, string Title);
