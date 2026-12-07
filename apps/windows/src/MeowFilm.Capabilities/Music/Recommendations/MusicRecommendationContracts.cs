using System.Text.Json;
using MeowFilm.Capabilities.Library;

namespace MeowFilm.Capabilities.Recommendations;

public enum MusicRecommendationQueueChange { Selection, PlayNext, Append, Remove, Reorder, Replace, Clear, Restore, Mode, Reset }

/// <summary>Only actual local media observations. A queue selection is not a Started event.</summary>
public sealed record MusicRecommendationPlaybackState(string EntryId, bool IsPlaying,
    bool HasStarted, bool MediaReady, bool IsLocal = true, long PlaybackEvent = 0);

/// <summary>Ephemeral provenance of an entry actually admitted by this live coordinator.</summary>
public sealed record MusicRecommendationFeedback(string SessionId, string BatchId, string EntryId,
    string Platform, string Kind, string Provider, string SourceType, string SourceId,
    string Algorithm, string Mode, string Submode, bool Automatic, bool FromHome,
    string FeedbackSource = "")
{
    public JsonElement? Context { get; init; }
    public JsonElement? Metadata { get; init; }
}

public sealed record MusicRecommendationCandidateSnapshot(string Id, MusicSongRecord Song);

public sealed record MusicRecommendationSnapshot(
    string Id,
    long Revision,
    string Kind,
    string Platform,
    bool Active,
    string Status,
    bool Loading,
    bool Continue,
    bool Play,
    string Error,
    int Batch,
    bool CanReturn,
    long QueueVersion,
    string CurrentId,
    string AnchorId,
    int Count,
    int Failures,
    MusicRecommendationCandidateSnapshot[] Candidates,
    bool Exhausted,
    string SourceType,
    string SeedSongId,
    bool Started,
    int Offset,
    string HeartbeatPlaylistId,
    string Mode,
    string Submode,
    string RuleId,
    string TabTagId);

internal sealed class RecommendationException(string code) : Exception(code)
{ internal string Code { get; } = code; }

internal static class RecommendationJson
{
    internal static void Require(bool condition, string code = "INVALID_REQUEST")
    { if (!condition) throw new RecommendationException(code); }
    internal static string NativeId(MusicSongRecord song)
    {
        return song.Sources.FirstOrDefault() is { } source ? NativeMusicSong.InfoId(source) : song.SongId;
    }
}
