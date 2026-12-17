namespace MeowFilm.Audio;

public sealed record AudioStreamInfo(string Codec, bool Lossless, int SampleRate, int BitDepth, int Channels, long Bitrate)
{
    public static readonly AudioStreamInfo Empty = new("", false, 0, 0, 0, 0);
}

public sealed record AudioProbeResult(double DurationSeconds, AudioStreamInfo Stream);
