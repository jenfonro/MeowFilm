using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;

namespace MeowFilm.Capabilities.Recommendations;

public sealed record MusicPlaybackChoice(string Key, string Name)
{
    public string Key { get; } = Key;
    public string Name { get; } = Name;
}
public sealed record MusicRecommendationStartRequest(string Kind, string Platform, string? Mode = null,
    string? Submode = null, string? RuleId = null, string? TabTagId = null, string[]? SourceIds = null,
    string? SourceType = null, string? Entry = null, string? SongId = null, string? PlaylistId = null,
    string? SeedEntryId = null, bool Local = true, bool Restore = false, bool Continue = true, bool Play = true, string? OriginKey = null);

/// <summary>One recommendation intent with queue checkpoint and semantic request identity.</summary>
internal sealed class MusicRecommendationSession(MusicRecommendationStartRequest request, MusicQueueStateRecord? checkpoint = null)
{
    internal string Id { get; init; } = Guid.NewGuid().ToString("D");
    internal MusicRecommendationStartRequest Request { get; set; } = request;
    internal MusicQueueStateRecord? Checkpoint { get; set; } = checkpoint;
    internal MusicQueueStateRecord? Queue { get; set; }
    internal bool Active = true, Loading, Exhausted, Started;
    internal bool Continue = request.Continue;
    internal int Offset, Batch;
    internal Task? Flight;
    internal MusicHeartbeatContinuation? Heartbeat;
    internal string? HeartbeatSongId;
    internal readonly HashSet<string> Attempted = new(StringComparer.Ordinal);
    internal readonly Dictionary<string, MusicRecommendationFeedback> Feedback = new(StringComparer.Ordinal);
    internal MusicRecommendationCandidateSnapshot[] Candidates = [];
    internal static readonly MusicPlaybackChoice[] PlaybackFmModes =
        [new("default", "私人漫游"), new("familiar", "熟悉"), new("explore", "探索"), new("puzzle", "新鲜")];
    internal static readonly MusicPlaybackChoice[] PlaybackFmScenes =
    [
        new("EXERCISE", "运动"), new("SLEEP_HELP", "助眠"), new("RELAX", "放松"), new("FOCUS", "专注"),
        new("SWEET", "情歌"), new("RHYTHM_BLUES", "R&B"), new("GAMES", "打游戏"), new("RAP", "说唱"),
        new("K_POP", "K-Pop"), new("ELECTRONIC", "电音"), new("COMMUTE", "出行"), new("ROCK", "摇滚"),
        new("CHINESE", "华语"), new("ENGLISH", "欧美"), new("YUEYU", "粤语"), new("MANYAO", "慢摇DJ"),
        new("JINGDIAN", "经典"), new("LIGHT", "轻音乐"), new("GUOFENG", "国风"), new("FOLK", "民谣"),
        new("ACG", "二次元"), new("GUDIAN", "古典"), new("JAZZ", "爵士"), new("JAPANESE", "日语"),
        new("GLOBAL", "全球"), new("FRANCH", "法语"), new("BLUE", "蓝调"), new("DANCE", "舞蹈"),
        new("LATIN", "拉丁"), new("PUNK", "放克"), new("COUNTRY", "乡村乐"), new("YINGSHI", "影视")
    ];
}
