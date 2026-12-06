namespace MeowFilm.Capabilities;

public sealed record MusicLyricRow(double Time, string Text, string Translation, string Romanization = "",
    IReadOnlyList<MusicLyricWord>? Words = null);
public sealed record MusicLyricWord(string Text, double Time, double Duration);
public sealed record MusicLyricSourceRow(string SourceKey, string Label);
