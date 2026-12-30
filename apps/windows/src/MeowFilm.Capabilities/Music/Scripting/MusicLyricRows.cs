namespace MeowFilm.Capabilities;

public sealed record MusicLyricRow(double Time, string Text, string Translation, string Romanization = "",
    IReadOnlyList<MusicLyricWord>? Words = null)
{
    public double Time { get; } = Time;
    public string Text { get; } = Text;
    public string Translation { get; } = Translation;
    public string Romanization { get; } = Romanization;
    public IReadOnlyList<MusicLyricWord>? Words { get; } = Words;
}
public sealed record MusicLyricWord(string Text, double Time, double Duration)
{
    public string Text { get; } = Text;
    public double Time { get; } = Time;
    public double Duration { get; } = Duration;
}
public sealed record MusicLyricSourceRow(string SourceKey, string Label, string? ProviderLabel = null)
{
    public string SourceKey { get; } = SourceKey;
    public string Label { get; } = Label;
    public string? ProviderLabel { get; } = ProviderLabel;
}
