namespace MeowFilm.Capabilities.Library;

public enum MusicSourceExclusionTier
{
    ProviderPlatform,
    Recording
}

public sealed record MusicSourceExclusionListResult(
    long Revision,
    IReadOnlyList<MusicSourceExclusionRecord> Items);

public sealed record MusicSourceExclusionChangeResult(
    long Revision,
    bool Changed);

