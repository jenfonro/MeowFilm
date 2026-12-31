namespace MeowFilm.Capabilities.Library;

public sealed record MusicQualitySettingsResult(MusicQualityPolicyRecord Settings, string Signature);

public sealed record MusicOfficialCheckResult(
    string Platform,
    string State,
    string? Code,
    string Quality,
    string Sample);

public sealed record MusicCollectionSummaryRecord(
    string Id,
    string Name,
    string Kind,
    long Revision,
    int Count,
    bool ManualOrder = false,
    string Platform = "",
    string RemoteId = "",
    string Cover = "")
{
    internal static MusicCollectionSummaryRecord FromCollection(MusicCollectionRecord c) =>
        new(c.CollectionId, c.Name, c.Kind, c.Revision, c.Order.Length, c.ManualOrder);

    internal static MusicCollectionSummaryRecord FromNetworkPlaylist(MusicNetworkPlaylistRecord r) =>
        new(r.PlaylistId, r.Name, "network", r.Revision, checked((int)r.SongCount), false, r.Platform, r.RemoteId, r.Cover);
}

public sealed record MusicCollectionsPage(
    MusicCollectionSummaryRecord[] Items,
    int Total,
    long Offset,
    int Limit,
    long Revision);

public sealed record MusicCollectionDetail(
    MusicCollectionSummaryRecord Collection,
    MusicSongRecord[] Songs,
    int Total,
    long Offset,
    int Limit);

public sealed record MusicCollectionMembership(bool Present, string? SongId, long Revision);

public sealed record MusicLibrarySearchPage(
    MusicSongRecord[] Items,
    int Total,
    long Offset,
    int Limit,
    long Revision);

public sealed record MusicNetworkPlaylistSyncStatus(
    bool Ok,
    string State = "",
    string Code = "",
    string Phase = "",
    string? FirstIssueCode = null);

public sealed record MusicNetworkPlaylistMutationResult(
    MusicCollectionSummaryRecord Collection,
    bool Present,
    bool LocalSaved,
    MusicNetworkPlaylistSyncStatus Sync);

public interface IMusicQueuePosition
{
    string? CurrentId { get; }
    long Version { get; }
    int Mode { get; }
}

public sealed record MusicQueuePositionResult(string? CurrentId, long Version, int Mode) : IMusicQueuePosition;

public sealed record MusicLyricLookupResult(
    string State,
    MusicLyricLineRecord[] Lines,
    string? SourceKey = null,
    bool Available = false,
    string? ProviderLabel = null,
    bool HasKaraoke = false, string Platform = "", bool IsOfficial = false);
