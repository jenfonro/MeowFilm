using System.ComponentModel;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using MeowFilm.Core.Media;
using MeowFilm.Core.Runtime;
using MeowFilm.Media;

namespace MeowFilm.Capabilities;

public sealed class FilmPlaybackException(string code) : Exception(code)
{
    public string Code { get; } = code;
}
internal static class FilmPlaybackError
{
    internal static string Code(Exception error) => error switch
    {
        FilmPlaybackException film => film.Code,
        FilmSourceException source => source.Code,
        BridgeException bridge => bridge.Code,
        PlaybackException media => media.Code,
        OperationCanceledException => "CANCELLED",
        _ => ""
    };

    internal static bool IsCancelled(string? code) => code is "CANCELLED" or "MEDIA_CANCELLED";

    internal static bool IsCancelled(Exception error) => IsCancelled(Code(error));

    internal static string Message(Exception error, string failure) => Message(Code(error), failure);

    internal static string FormatSourceSubtitle(string? subtitle, string? state, string? error)
    {
        string text = subtitle?.Trim() ?? "";
        string stateText = (state?.Trim() ?? "") switch
        {
            "loading" => "加载中…",
            "error" => !string.IsNullOrWhiteSpace(error) && !IsCancelled(error.Trim())
                ? Message(error.Trim(), "加载失败")
                : "加载失败",
            _ => ""
        };
        if (text.Length > 0 && stateText.Length > 0) return $"{text} · {stateText}";
        return text.Length > 0 ? text : stateText;
    }

    internal static string Message(string code, string failure) => code switch
    {
        "EMPTY_DIRECTORY" => "该线路暂无可播内容",
        "NO_VIDEO_SOURCES" => "暂无可用视频源",
        "MEDIA_URL_EXPIRED" => "上游视频已失效",
        "NO_MATCH" => "未找到匹配片源",
        "NO_MATCH_PAN" => "暂无匹配网盘片源",
        "NO_MATCH_QUALITY" => "暂无匹配画质片源",
        "NO_MATCH_SWITCH" => "暂无其他可用片源",
        "NO_EPISODE_MAPPING" => "未找到对应集数",
        "NOT_FOUND" => "请求的内容不存在",
        "STALE_SOURCE" => "来源已变更，请重新选择",
        "SOURCE_DISABLED" => "来源已停用，请切换来源",
        "SOURCE_NOT_FOUND" => "来源不存在，请切换来源",
        "SOURCE_FAILURE" => "来源请求失败",
        "SHARE_EXPIRED" => "分享已取消或已过期",
        "SHARE_NOT_FOUND" => "分享不存在或文件已删除",
        "SHARE_PASSWORD_REQUIRED" => "该分享需要提取码",
        "SHARE_PASSWORD_INVALID" => "分享提取码错误",
        "RATE_LIMITED" => "请求过于频繁，请稍后重试",
        "UPSTREAM_FORMAT" or "INVALID_DETAIL" or "INVALID_RESULT" or "INVALID_RESPONSE" => "返回数据格式错误",
        "UPSTREAM_HTTP" or "UPSTREAM_ERROR" or "MEDIA_UPSTREAM_ERROR" => "上游服务请求失败",
        "NETWORK_ERROR" or PlaybackError.HttpNetworkFailed => "网络连接失败",
        "TIMEOUT" or "MEDIA_UPSTREAM_TIMEOUT" or "MEDIA_PREFETCH_TIMEOUT" or PlaybackError.HttpDeadline => "请求超时，请稍后重试",
        "CAT_FAILURE" or "SCRIPT_FAILURE" => "脚本执行失败",
        "SCRIPT_PROTOCOL_ERROR" => "脚本响应格式错误",
        "UNSUPPORTED_OPERATION" or "METHOD_NOT_FOUND" => "当前站点不支持此操作",
        "CAPABILITY_UNAVAILABLE" => "来源暂不可用，请稍后重试",
        "RESOURCE_LIMIT" => "请求超出处理限制",
        "NOT_CONFIGURED" => "尚未配置对应网盘账号",
        "AUTH_REQUIRED" => "请先登录对应网盘账号",
        "LOGIN_EXPIRED" => "网盘登录已失效，请重新登录",
        "AUTH_FAILED" => "网盘登录态已失效，请重新登录",
        "CHALLENGE_REQUIRED" => "需要完成账号安全验证",
        "WEB_INTERACTION_REQUIRED" => "需要完成网页验证，请在数据源设置中检查 Cookie 或代理后重试",
        "STALE_ACCOUNT" => "账号已变更，请重试",
        "PAN_FAILURE" => "网盘请求失败",
        "PAN_INTERCEPTION_UNSUPPORTED" => "网盘请求未能接管，请关闭对应网盘接管后重试",
        "SESSION_NOT_FOUND" => "会话不存在或已失效",
        "STALE_SESSION" => "会话已失效，请重试",
        "STALE_METADATA" => "影片资料已变更，请重试",
        "INVALID_REQUEST" or "INVALID_ARGUMENT" => "请求参数无效",
        "INVALID_RULES" => "识别规则配置无效",
        "INVALID_PREFERENCES" => "播放偏好设置无效",
        "PERMISSION_DENIED" => "无权访问该资源",
        "CLOSED" or "HOST_CLOSED" => "本地运行器已关闭",
        "DISCONNECTED" => "运行器不可用，请重试",
        "CANCELLED" or "MEDIA_CANCELLED" => "",
        "CORRUPT_STORAGE" => "本地数据已损坏",
        "STORAGE_ERROR" or "STORAGE_CONFLICT" or "STORAGE_CHANGED" or "STORAGE_CLOSED" or "STORAGE_BUSY" or "CACHE_LOAD_FAILED" => "本地存储读写失败，请重试",
        "LIBRARY_UPDATE_FAILED" => "媒体库更新失败",
        "NOT_READY" => "来源尚未就绪",
        "BUSY" => "操作尚未完成",
        "DISABLED" => "功能已停用",
        "INVALID_DOCUMENT" => "配置文件格式无效",
        "RECOVERING" => "运行器正在恢复",
        "SHUTTING_DOWN" => "正在关闭",
        PlaybackError.HttpUnauthorized => "媒体认证失败",
        PlaybackError.HttpTlsFailed => "安全连接失败，请重试",
        "MEDIA_NOT_FOUND" or PlaybackError.HttpNotFound => "媒体资源不存在",
        "MEDIA_BUSY" => "媒体资源正忙，请重试",
        "MEDIA_UNAVAILABLE" => "媒体暂不可用",
        "MEDIA_CLOSED" or PlaybackError.Disposed => "媒体已关闭，请重试",
        "MEDIA_CLOSE_FAILED" or PlaybackError.ReleaseFailed => "媒体关闭失败",
        "MEDIA_EMPTY_RESPONSE" => "媒体响应为空",
        "MEDIA_INPUT_INVALID" or "MEDIA_INVALID_DESCRIPTOR" or PlaybackError.InvalidRequest => "媒体请求无效",
        "MEDIA_LISTEN_FAILED" => "媒体服务启动失败",
        "MEDIA_MANIFEST_INVALID" => "媒体清单格式错误",
        "MEDIA_MANIFEST_UNSUPPORTED" => "媒体清单不受支持",
        "MEDIA_METHOD_NOT_ALLOWED" => "媒体请求方法不受支持",
        "MEDIA_MANIFEST_LIMIT" or "MEDIA_RESOURCE_LIMIT" => "媒体资源超出处理预算",
        "MEDIA_DRM_UNSUPPORTED" or PlaybackError.AdaptiveDrmUnsupported => "当前媒体加密方式不受支持",
        "MEDIA_PREFETCH_DISABLED" => "媒体预缓存未启用",
        "MEDIA_PREFETCH_HTTP_ERROR" => "媒体预缓存请求失败",
        "MEDIA_PREFETCH_LIMIT" => "媒体预缓存超出处理预算",
        "MEDIA_PREFETCH_UNSUPPORTED" => "当前媒体不支持预缓存",
        "MEDIA_RANGE_UNSUPPORTED" => "媒体不支持所需范围读取",
        "MEDIA_REDIRECT_ERROR" or PlaybackError.HttpRedirectFailed => "媒体重定向失败",
        "MEDIA_RESOURCE_CHANGED" or PlaybackError.HttpRepresentationChanged => "媒体资源已变更，请重新取址",
        PlaybackError.HttpExpired => "媒体地址已过期，请重新取址",
        PlaybackError.HttpThrottled => "媒体请求过于频繁，请稍后重试",
        PlaybackError.HttpTruncated or PlaybackError.ReadTruncated => "媒体响应不完整",
        PlaybackError.ResourceRevoked or PlaybackError.ReadRevoked => "媒体授权已失效",
        PlaybackError.InvalidRate => "当前媒体不支持此倍速",
        PlaybackError.OpenFailed => "媒体打开失败",
        PlaybackError.PlaybackFailed => "媒体播放失败",
        PlaybackError.NativeUnavailable => "媒体引擎不可用",
        PlaybackError.HttpFormatUnsupported or PlaybackError.ReadFormatUnsupported or PlaybackError.UnsupportedUri
            or PlaybackError.UnsupportedAdaptive or PlaybackError.FilmFormatUnsupported => "媒体格式不受支持",
        PlaybackError.FilmEncryptionUnsupported => "当前媒体加密方式不受支持",
        PlaybackError.FilmDecodeFailed => "视频解码失败",
        PlaybackError.FilmAudioFailed => "音频输出失败",
        PlaybackError.FilmRenderFailed => "视频画面渲染失败",
        PlaybackError.FilmHdrDisplayUnsupported => "当前显示器不支持原生 HDR 输出",
        PlaybackError.FilmDoviUnsupported => "当前杜比视界格式不受支持",
        PlaybackError.FilmDeviceLost => "图形设备已重置，请重试",
        PlaybackError.ReadFailed => "媒体读取失败",
        PlaybackError.ReadSeekFailed or PlaybackError.InvalidSeek => "媒体跳转失败",
        PlaybackError.NotSeekable => "当前媒体不支持跳转进度",
        PlaybackError.ReadChanged => "媒体内容已变更，请重新取址",
        PlaybackError.HttpServerFailed or PlaybackError.HttpStatusFailed => "媒体服务请求失败",
        PlaybackError.HttpEncodingUnsupported => "媒体编码不受支持",
        PlaybackError.HttpInvalidRange or PlaybackError.HttpRangeRejected => "媒体范围读取失败",
        PlaybackError.InvalidTrack or PlaybackError.TrackMetadataInvalid => "媒体轨道信息无效",
        PlaybackError.TrackSelectionFailed => "切换媒体轨道失败",
        PlaybackError.CommandFailed => "播放控制操作失败",
        PlaybackError.UnsupportedHeaders or PlaybackError.InvalidHeaders => "媒体请求头不受支持",
        PlaybackError.InvalidResourceLease or PlaybackError.InvalidReadLease => "媒体资源租约无效",
        PlaybackError.DispatcherUnavailable or PlaybackError.WrongThread => "播放器线程状态异常",
        _ when !string.IsNullOrEmpty(code) && code.StartsWith("MEDIA_", StringComparison.Ordinal) => "媒体加载失败",
        _ => failure
    };
}

/// <summary>Only an actual native occurrence, never selected UI metadata or a prepared URL.</summary>
public sealed record FilmPlaybackMediaState(string? Identity, string Title, bool HasMedia, bool IsPlaying,
    double Position, double Duration);

public sealed record FilmTmdbRef(string Kind, int Id);
public sealed record FilmDoubanRef(string Kind, string Id);

public sealed record FilmSiteEntryRef(string SourceKey, string? InstallationId, string? SiteKey,
    JsonElement DetailId, string RawTitle = "", string Remark = "", string Poster = "")
{
    internal FilmSiteEntryRef Own() => this with
    {
        DetailId = DetailId.ValueKind == JsonValueKind.Undefined ? default : DetailId.Clone()
    };

    internal bool SameContent(FilmSiteEntryRef? other) => other is not null &&
        SourceKey == other.SourceKey && InstallationId == other.InstallationId && SiteKey == other.SiteKey &&
        RawTitle == other.RawTitle && Remark == other.Remark && Poster == other.Poster &&
        FilmJson.Equal(DetailId, other.DetailId);
}

/// <summary>Unified lightweight card entry shared across Home, Site Category, Search, Favorites, and History.</summary>
public sealed record FilmEntry(
    string TargetId,
    string Keyword,
    string Title,
    string Subtitle = "",
    string Poster = "",
    string Backdrop = "",
    string Score = "",
    string TextBadge = "",
    string SiteLabel = "",
    string? Kind = null,
    int? Year = null,
    int? Season = null,
    int? Episode = null,
    int? SeasonHint = null,
    FilmTmdbRef? Tmdb = null,
    FilmDoubanRef? Douban = null,
    FilmSiteEntryRef? SiteEntry = null)
{
    public IReadOnlyList<string> PosterCandidates { get; init; } = [];
    internal FilmEntry Own() => SiteEntry is null ? this : this with { SiteEntry = SiteEntry.Own() };

    internal void Validate()
    {
        if (string.IsNullOrWhiteSpace(TargetId) || string.IsNullOrWhiteSpace(Keyword) || string.IsNullOrWhiteSpace(Title) ||
            Kind is not (null or "movie" or "tv") ||
            Tmdb is { } tmdb && (tmdb.Kind is not ("movie" or "tv") || tmdb.Id <= 0) ||
            Douban is { } douban && (douban.Kind is not ("movie" or "tv") || string.IsNullOrWhiteSpace(douban.Id)) ||
            SiteEntry is { } site && (string.IsNullOrWhiteSpace(site.SourceKey) || !FilmJson.IsIdentity(site.DetailId)))
            throw new FilmPlaybackException("INVALID_REQUEST");
    }

    internal bool SameContent(FilmEntry? other) => other is not null &&
        TargetId == other.TargetId && Keyword == other.Keyword && Title == other.Title &&
        Subtitle == other.Subtitle && Poster == other.Poster && Backdrop == other.Backdrop &&
        Score == other.Score && TextBadge == other.TextBadge && SiteLabel == other.SiteLabel &&
        Kind == other.Kind && Year == other.Year && Season == other.Season &&
        Episode == other.Episode && SeasonHint == other.SeasonHint &&
        Tmdb == other.Tmdb && Douban == other.Douban && PosterCandidates.SequenceEqual(other.PosterCandidates, StringComparer.Ordinal) &&
        (SiteEntry is null ? other.SiteEntry is null : SiteEntry.SameContent(other.SiteEntry));

    internal object Wire() => new
    {
        targetId = TargetId,
        keyword = Keyword,
        title = Title,
        subtitle = Subtitle,
        poster = Poster,
        posters = PosterCandidates,
        backdrop = Backdrop,
        score = Score,
        textBadge = TextBadge,
        siteLabel = SiteLabel,
        kind = Kind,
        year = Year,
        season = Season,
        episode = Episode,
        seasonHint = SeasonHint,
        tmdb = Tmdb is null ? null : new { kind = Tmdb.Kind, id = Tmdb.Id },
        douban = Douban is null ? null : new { kind = Douban.Kind, id = Douban.Id },
        siteEntry = SiteEntry is null ? null : new
        {
            sourceKey = SiteEntry.SourceKey,
            installationId = SiteEntry.InstallationId,
            siteKey = SiteEntry.SiteKey,
            detailId = SiteEntry.DetailId,
            rawTitle = SiteEntry.RawTitle,
            remark = SiteEntry.Remark,
            poster = SiteEntry.Poster
        }
    };

    internal static FilmEntry Read(JsonElement card)
    {
        if (card.ValueKind != JsonValueKind.Object) throw new FilmPlaybackException("INVALID_RESPONSE");
        string title = FilmSearchJson.Text(card, "title");
        string keyword = FilmSearchJson.Text(card, "keyword");
        if (keyword.Length == 0) keyword = title;
        string targetId = FilmSearchJson.Text(card, "targetId");
        string? kind = FilmJson.Text(card, "kind") is ("movie" or "tv") and var k ? k : null;

        FilmTmdbRef? tmdb = null;
        if (FilmJson.Member(card, "tmdb") is { ValueKind: JsonValueKind.Object } tmdbObj &&
            FilmJson.Text(tmdbObj, "kind") is ("movie" or "tv") and var tk &&
            FilmJson.Integer(tmdbObj, "id") is > 0 and var tid)
        {
            tmdb = new(tk, tid);
        }

        FilmDoubanRef? douban = null;
        if (FilmJson.Member(card, "douban") is { ValueKind: JsonValueKind.Object } doubanObj &&
            FilmJson.Text(doubanObj, "kind") is ("movie" or "tv") and var dk &&
            FilmJson.Text(doubanObj, "id") is { Length: > 0 } did)
        {
            douban = new(dk, did);
        }

        FilmSiteEntryRef? siteEntry = null;
        if (FilmJson.Member(card, "siteEntry") is { ValueKind: JsonValueKind.Object } siteObj &&
            FilmJson.Text(siteObj, "sourceKey") is { Length: > 0 } sourceKey &&
            FilmJson.Member(siteObj, "detailId") is var detailId && FilmJson.IsIdentity(detailId))
        {
            siteEntry = new(
                sourceKey,
                FilmJson.Text(siteObj, "installationId") is { Length: > 0 } inst ? inst : null,
                FilmJson.Text(siteObj, "siteKey") is { Length: > 0 } sk ? sk : null,
                detailId.Clone(),
                FilmSearchJson.Text(siteObj, "rawTitle"),
                FilmSearchJson.Text(siteObj, "remark"),
                FilmSearchJson.Text(siteObj, "poster"));
        }

        var entry = new FilmEntry(
            targetId,
            keyword,
            title,
            FilmSearchJson.Text(card, "subtitle"),
            FilmSearchJson.Text(card, "poster"),
            FilmSearchJson.Text(card, "backdrop"),
            FilmSearchJson.Text(card, "score"),
            FilmSearchJson.Text(card, "textBadge"),
            FilmSearchJson.Text(card, "siteLabel"),
            kind,
            FilmJson.Integer(card, "year"),
            FilmJson.Integer(card, "season"),
            FilmJson.Integer(card, "episode"),
            FilmJson.Integer(card, "seasonHint"),
            tmdb,
            douban,
            siteEntry);
        if (card.TryGetProperty("posters", out var posterValues) && posterValues.ValueKind == JsonValueKind.Array)
        {
            entry = entry with
            {
                PosterCandidates = posterValues.EnumerateArray()
                    .Where(value => value.ValueKind == JsonValueKind.String)
                    .Select(value => value.GetString()!)
                    .Where(value => value.Length > 0)
                    .Distinct(StringComparer.Ordinal)
                    .ToArray()
            };
        }
        else entry = entry with { PosterCandidates = entry.Poster.Length > 0 ? [entry.Poster] : [] };
        entry.Validate();
        return entry;
    }
}

internal static class FilmJson
{
    internal static readonly char[] InputWhitespace =
        "\u0009\u000a\u000b\u000c\u000d\u0020\u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000\ufeff".ToCharArray();

    internal static readonly JsonSerializerOptions Options = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    internal static JsonElement Encode(object value) => JsonSerializer.SerializeToElement(value, Options);
    internal static JsonElement Member(JsonElement value, string name) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty(name, out var member) ? member : default;
    internal static bool Equal(JsonElement left, JsonElement right) =>
        left.ValueKind == right.ValueKind &&
        (left.ValueKind == JsonValueKind.Undefined || JsonElement.DeepEquals(left, right));
    internal static JsonElement Copy(JsonElement value) =>
        value.ValueKind == JsonValueKind.Undefined ? default : value.Clone();
    internal static string Text(JsonElement value, string name) => String(Member(value, name));
    internal static string String(JsonElement value) =>
        value.ValueKind == JsonValueKind.String ? value.GetString()! :
        value.ValueKind == JsonValueKind.Number ? value.GetRawText() : "";
    internal static string RequiredText(JsonElement value, string name)
    {
        var member = Member(value, name);
        if (member.ValueKind != JsonValueKind.String || member.GetString()!.Length == 0)
            throw new FilmPlaybackException("INVALID_RESPONSE");
        return member.GetString()!;
    }
    internal static bool IsIdentity(JsonElement value) => value.ValueKind == JsonValueKind.String
        ? value.GetString()!.Length > 0
        : value.ValueKind == JsonValueKind.Number && value.TryGetInt64(out long number) &&
            number is >= -9007199254740991 and <= 9007199254740991;
    internal static JsonElement[] Array(JsonElement value) =>
        value.ValueKind == JsonValueKind.Array ? value.EnumerateArray().ToArray() : [];
    internal static JsonElement[] Array(JsonElement value, string name) => Array(Member(value, name));
    internal static bool Bool(JsonElement value, string name) => Member(value, name).ValueKind == JsonValueKind.True;
    internal static int? Integer(JsonElement value, string name) =>
        Member(value, name) is { ValueKind: JsonValueKind.Number } member && member.TryGetInt32(out int number) ? number : null;
    internal static double Number(JsonElement value, string name)
    {
        var member = Member(value, name);
        if (member.ValueKind != JsonValueKind.Number || !member.TryGetDouble(out double number) ||
            !double.IsFinite(number) || number < 0) throw new FilmPlaybackException("INVALID_RESPONSE");
        return number;
    }
    internal static string Time(double seconds)
    {
        double safe = double.IsFinite(seconds) && seconds > 0 ? Math.Min(seconds, TimeSpan.MaxValue.TotalSeconds) : 0;
        return TimeSpan.FromSeconds(safe).ToString(safe >= 3600 ? @"h\:mm\:ss" : @"m\:ss", CultureInfo.InvariantCulture);
    }

    internal static string Score(JsonElement value)
    {
        if (value.ValueKind == JsonValueKind.Number && value.TryGetDouble(out double number) &&
            double.IsFinite(number) && number > 0)
            return number.ToString("0.0", CultureInfo.InvariantCulture);
        if (value.ValueKind == JsonValueKind.String &&
            double.TryParse(value.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out double parsed) &&
            double.IsFinite(parsed) && parsed > 0)
            return parsed.ToString("0.0", CultureInfo.InvariantCulture);
        return "";
    }
}

public sealed class FilmSelection(string Id, string Label, string Kind = "", int? Season = null,
    string? Provider = null, string TriggerLabel = "", string Subtitle = "", string State = "", string Error = "") : INotifyPropertyChanged, IEquatable<FilmSelection>
{
    private bool isSelected;
    public string Id { get; } = Id;
    public string Label { get; } = Label;
    public string Kind { get; } = Kind;
    public int? Season { get; } = Season;
    public string? Provider { get; } = Provider;
    public string TriggerLabel { get; } = TriggerLabel;
    public string Subtitle { get; } = Subtitle;
    public string State { get; } = State;
    public string Error { get; } = Error;
    public bool IsSelected
    {
        get => isSelected;
        set
        {
            if (isSelected == value) return;
            isSelected = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(IsSelected)));
        }
    }
    public event PropertyChangedEventHandler? PropertyChanged;
    public bool Equals(FilmSelection? other) => other is not null && Id == other.Id && Label == other.Label &&
        Kind == other.Kind && Season == other.Season && Provider == other.Provider && TriggerLabel == other.TriggerLabel &&
        Subtitle == other.Subtitle && State == other.State && Error == other.Error;
    public override bool Equals(object? obj) => obj is FilmSelection other && Equals(other);
    public override int GetHashCode()
    {
        var hash = new HashCode();
        hash.Add(Id);
        hash.Add(Label);
        hash.Add(Kind);
        hash.Add(Season);
        hash.Add(Provider);
        hash.Add(TriggerLabel);
        hash.Add(Subtitle);
        hash.Add(State);
        hash.Add(Error);
        return hash.ToHashCode();
    }
    public static bool operator ==(FilmSelection? left, FilmSelection? right) =>
        ReferenceEquals(left, right) || left is not null && left.Equals(right);
    public static bool operator !=(FilmSelection? left, FilmSelection? right) => !(left == right);
}

internal sealed record FilmSourceInspectLine(
    string Id,
    string Label,
    string? Provider,
    bool IsPan,
    bool RequiresPanExpand,
    int? EpisodeCount)
{
    internal static FilmSourceInspectLine Read(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.Object) throw new FilmPlaybackException("INVALID_RESPONSE");
        string id = FilmJson.Text(value, "id");
        if (id.Length == 0) throw new FilmPlaybackException("INVALID_RESPONSE");
        string label = FilmJson.Text(value, "label");
        return new(
            id,
            label.Length > 0 ? label : id,
            FilmJson.Text(value, "provider") is { Length: > 0 } provider ? provider : null,
            FilmJson.Bool(value, "isPan"),
            FilmJson.Bool(value, "requiresPanExpand"),
            FilmJson.Integer(value, "episodeCount"));
    }
}

internal sealed record FilmSourceInspectResult(
    Guid SessionId,
    string SourceId,
    string Kind,
    IReadOnlyList<FilmSourceInspectLine> Lines,
    string? AutoSelectLineId)
{
    internal static FilmSourceInspectResult Read(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.Object ||
            !Guid.TryParse(FilmJson.RequiredText(value, "sessionId"), out var sessionId))
            throw new FilmPlaybackException("INVALID_RESPONSE");
        string sourceId = FilmJson.RequiredText(value, "sourceId");
        string kind = FilmJson.RequiredText(value, "kind");
        var linesField = FilmJson.Member(value, "lines");
        if (linesField.ValueKind != JsonValueKind.Array)
            throw new FilmPlaybackException("INVALID_RESPONSE");
        var lines = FilmJson.Array(linesField).Select(FilmSourceInspectLine.Read).ToArray();
        string? autoSelectLineId = FilmJson.Text(value, "autoSelectLineId") is { Length: > 0 } autoId ? autoId : null;
        return new(sessionId, sourceId, kind, lines, autoSelectLineId);
    }
}

internal sealed record FilmWorkSnapshot(
    string TargetId,
    string Keyword,
    string? Kind,
    string Title,
    string Subtitle,
    string Poster,
    string Backdrop,
    string Logo,
    string Year,
    string Countries,
    string Duration,
    int? SeasonCount,
    int? EpisodeCount,
    IReadOnlyList<string> Genres,
    string Score,
    string ScoreProvider,
    string Directors,
    string Cast,
    string Summary,
    FilmTmdbRef? Tmdb,
    FilmDoubanRef? Douban,
    IReadOnlyList<FilmCardItem> RelatedCards)
{
    internal static FilmWorkSnapshot Read(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.Object) throw new FilmPlaybackException("INVALID_RESPONSE");
        string? kind = FilmJson.Text(value, "kind") is ("movie" or "tv") and var rawKind ? rawKind : null;
        var genres = FilmJson.Array(value, "genres")
            .Select(FilmJson.String)
            .Where(g => g.Length > 0)
            .ToArray();
        string cast = string.Join(" / ", FilmJson.Array(value, "cast")
            .Select(person => FilmJson.Text(person, "name"))
            .Where(name => name.Length > 0));

        FilmTmdbRef? tmdb = null;
        if (FilmJson.Member(value, "tmdb") is { ValueKind: JsonValueKind.Object } tmdbObj &&
            FilmJson.Text(tmdbObj, "kind") is ("movie" or "tv") and var tk &&
            FilmJson.Integer(tmdbObj, "id") is > 0 and var tid)
            tmdb = new(tk, tid);

        FilmDoubanRef? douban = null;
        if (FilmJson.Member(value, "douban") is { ValueKind: JsonValueKind.Object } doubanObj &&
            FilmJson.Text(doubanObj, "kind") is ("movie" or "tv") and var dk &&
            FilmJson.Text(doubanObj, "id") is { Length: > 0 } did)
            douban = new(dk, did);

        var related = new List<FilmCardItem>();
        foreach (var cardJson in FilmJson.Array(value, "relatedCards"))
        {
            if (cardJson.ValueKind != JsonValueKind.Object) continue;
            try
            {
                string id = FilmJson.RequiredText(cardJson, "id");
                var entry = FilmEntry.Read(cardJson);
                related.Add(new FilmCardItem(id, entry.Title, entry.Poster, entry.Score)
                {
                    TextBadge = entry.TextBadge,
                    Subtitle = entry.Subtitle,
                    Entry = entry
                });
            }
            catch (FilmPlaybackException) { }
        }

        return new(
            FilmJson.Text(value, "targetId"),
            FilmJson.Text(value, "keyword"),
            kind,
            FilmJson.Text(value, "title"),
            FilmJson.Text(value, "subtitle"),
            FilmJson.Text(value, "poster"),
            FilmJson.Text(value, "backdrop"),
            FilmJson.Text(value, "logo"),
            FilmJson.Text(value, "year"),
            FilmJson.Text(value, "countries"),
            FilmJson.Text(value, "duration"),
            FilmJson.Integer(value, "seasonCount"),
            FilmJson.Integer(value, "episodeCount"),
            genres,
            FilmJson.Text(value, "score"),
            FilmJson.Text(value, "scoreProvider"),
            FilmJson.Text(value, "directors"),
            cast,
            FilmJson.Text(value, "summary"),
            tmdb,
            douban,
            related);
    }

    internal bool SameContent(FilmWorkSnapshot? other) => other is not null &&
        TargetId == other.TargetId && Keyword == other.Keyword && Kind == other.Kind &&
        Title == other.Title && Subtitle == other.Subtitle && Poster == other.Poster &&
        Backdrop == other.Backdrop && Logo == other.Logo && Year == other.Year &&
        Countries == other.Countries && Duration == other.Duration &&
        SeasonCount == other.SeasonCount && EpisodeCount == other.EpisodeCount &&
        Genres.SequenceEqual(other.Genres, StringComparer.Ordinal) &&
        Score == other.Score && ScoreProvider == other.ScoreProvider &&
        Directors == other.Directors && Cast == other.Cast && Summary == other.Summary &&
        Tmdb == other.Tmdb && Douban == other.Douban &&
        RelatedCards.Select(c => (c.Id, c.Title, c.Poster, c.Score))
            .SequenceEqual(other.RelatedCards.Select(c => (c.Id, c.Title, c.Poster, c.Score)));
}

internal sealed record FilmPlayerCurrent(
    string OccurrenceId,
    string CandidateId,
    double Position,
    double Duration,
    bool Paused,
    string Title,
    int? Season,
    int? Episode,
    int? GlobalEpisode,
    string EpisodeLabel,
    string SourceLabel,
    string Quality,
    string? Provider,
    string SiteLabel,
    string LineLabel,
    string Path,
    string FileName,
    string? MediaError = null)
{
    internal static FilmPlayerCurrent? Read(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.Object) return null;
        string occurrenceId = FilmJson.Text(value, "occurrenceId");
        if (occurrenceId.Length == 0) occurrenceId = FilmJson.RequiredText(value, "id");
        return new(occurrenceId,
            FilmJson.RequiredText(value, "candidateId"),
            FilmJson.Number(value, "position"),
            FilmJson.Number(value, "duration"),
            FilmJson.Bool(value, "paused"),
            FilmJson.Text(value, "title"),
            FilmJson.Integer(value, "season"),
            FilmJson.Integer(value, "episode"),
            FilmJson.Integer(value, "globalEpisode"),
            FilmJson.Text(value, "episodeLabel"),
            FilmJson.Text(value, "sourceLabel"),
            FilmJson.Text(value, "quality"),
            FilmJson.Text(value, "provider") is { Length: > 0 } prov ? prov : null,
            FilmJson.Text(value, "siteLabel"), FilmJson.Text(value, "lineLabel"),
            FilmJson.Text(value, "path"), FilmJson.Text(value, "fileName"), FilmJson.Text(value, "mediaError") is { Length: > 0 } mediaError ? mediaError : null);
    }
}

internal sealed record FilmSourceInfo(string SourceKey, JsonElement DetailId, JsonElement LineId,
    string SourceLabel, string EpisodeLabel, string Title, string Quality, string? Pan)
{
    internal static FilmSourceInfo Read(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.Object ||
            !FilmJson.IsIdentity(FilmJson.Member(value, "detailId")) ||
            !FilmJson.IsIdentity(FilmJson.Member(value, "lineId")))
            throw new FilmPlaybackException("INVALID_RESPONSE");
        return new(FilmJson.RequiredText(value, "sourceKey"),
            FilmJson.Copy(FilmJson.Member(value, "detailId")), FilmJson.Copy(FilmJson.Member(value, "lineId")),
            FilmJson.Text(value, "sourceLabel"), FilmJson.Text(value, "episodeLabel"),
            FilmJson.Text(value, "title"), FilmJson.Text(value, "quality"),
            FilmJson.Text(value, "pan") is { Length: > 0 } pan ? pan : null);
    }
}

internal enum FastStartState { None, Pending, Standby, OfflineComplete }

internal sealed record FastStartCacheInput(string EntityId, string Branch, string CandidateId, string RouteKey,
    string Quality, string PanProvider, string SourceKey, string SourceLabel, string SiteLabel, string LineLabel,
    string Path, string FileName, string DisplayUrl, bool SkipMediaResolve = false);

internal sealed record FastStartMeta(string SourceKey, string CandidateId, string LineLabel, string FileName,
    int Season, int Episode, int GlobalEpisode);

internal sealed record FilmPlayResolution(Guid SessionId, string OccurrenceId, string CandidateId,
    bool CanAutoSwitch, string Mode, IReadOnlyList<MeowFilm.Media.FilmPlaybackCandidate> Candidates, FilmSourceInfo SourceInfo,
    double ResumePosition, bool Paused, FilmPlaybackSnapshot Snapshot, string? RouteKey,
    JsonElement ProbeMeta, string? EntityId, bool MediaResolved = true)
{
    internal static FilmPlayResolution Read(JsonElement value)
    {
        if (!Guid.TryParse(FilmJson.RequiredText(value, "sessionId"), out var sessionId))
            throw new FilmPlaybackException("INVALID_RESPONSE");
        string mode = FilmJson.RequiredText(value, "mode");
        if (mode is not ("smart" or "direct")) throw new FilmPlaybackException("INVALID_RESPONSE");
        var snapshot = new FilmPlaybackSnapshot(FilmJson.Member(value, "snapshot"));
        if (snapshot.SessionId != sessionId) throw new FilmPlaybackException("INVALID_RESPONSE");
        string occurrenceId = FilmJson.RequiredText(value, "occurrenceId");
        string candidateId = FilmJson.RequiredText(value, "candidateId");
        if (snapshot.Player.Current is not { } current || current.OccurrenceId != occurrenceId || current.CandidateId != candidateId)
            throw new FilmPlaybackException("INVALID_RESPONSE");
        bool mediaResolved = FilmJson.Member(value, "mediaResolved").ValueKind != JsonValueKind.False;
        return new(sessionId, occurrenceId, candidateId, FilmJson.Bool(value, "canAutoSwitch"), mode,
            mediaResolved ? PlayPayloadResolver.Read(FilmJson.Member(value, "play")) : [],
            FilmSourceInfo.Read(FilmJson.Member(value, "sourceInfo")),
            FilmJson.Number(value, "resumePosition"), current.Paused,
            snapshot, FilmJson.Text(value, "routeKey") is { Length: > 0 } routeKey ? routeKey : null,
            FilmJson.Member(value, "probeMeta"), FilmJson.Text(value, "entityId") is { Length: > 0 } entityId ? entityId : null, mediaResolved);
    }
}

internal sealed record FilmChapterSegment(string Kind, double Start, double End);

internal sealed record FilmChapterSegments(IReadOnlyList<FilmChapterSegment> Segments)
{
    internal static FilmChapterSegments Read(JsonElement value)
    {
        var segments = new List<FilmChapterSegment>();
        foreach (var row in FilmJson.Array(value, "segments"))
        {
            if (row.ValueKind != JsonValueKind.Object) continue;
            string kind = FilmJson.Text(row, "kind");
            if (kind is not ("intro" or "outro")) continue;
            var startEl = FilmJson.Member(row, "start");
            var endEl = FilmJson.Member(row, "end");
            if (startEl.ValueKind != JsonValueKind.Number || !startEl.TryGetDouble(out double start) ||
                !double.IsFinite(start) || start < 0) continue;
            if (endEl.ValueKind != JsonValueKind.Number || !endEl.TryGetDouble(out double end) ||
                !double.IsFinite(end) || end <= start) continue;
            segments.Add(new FilmChapterSegment(kind, start, end));
        }
        return new(segments);
    }
}

internal sealed class FilmPlaybackSnapshot
{
    internal FilmPlaybackSnapshot(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.Object ||
            !Guid.TryParse(FilmJson.RequiredText(value, "sessionId"), out var id) ||
            FilmJson.Member(value, "sequence").ValueKind != JsonValueKind.Number ||
            !FilmJson.Member(value, "sequence").TryGetInt64(out long sequence) || sequence < 0 ||
            FilmJson.Member(value, "work").ValueKind != JsonValueKind.Object ||
            FilmJson.Member(value, "sourceMenu").ValueKind != JsonValueKind.Object ||
            FilmJson.Member(value, "lineMenu").ValueKind != JsonValueKind.Object ||
            FilmJson.Member(value, "directory").ValueKind != JsonValueKind.Object ||
            FilmJson.Member(value, "player").ValueKind != JsonValueKind.Object)
            throw new FilmPlaybackException("INVALID_RESPONSE");

        Raw = value.Clone();

        SessionId = id;
        Sequence = sequence;
        TargetId = FilmJson.RequiredText(value, "targetId");
        EntryResolution = FilmJson.Text(value, "entryResolution");
        AttachmentId = FilmJson.Text(value, "attachmentId");
        Keyword = FilmJson.Text(value, "keyword");
        Stage = FilmJson.Text(value, "stage");
        Error = FilmJson.Text(value, "error");
        ErrorStage = FilmJson.Text(value, "errorStage");
        ReportError = FilmJson.Text(value, "reportError");
        NoSources = FilmJson.Bool(value, "noSources");
        SourcesPending = FilmJson.Bool(value, "sourcesPending");
        Work = FilmWorkSnapshot.Read(FilmJson.Member(value, "work"));

        SourceMenu = FilmSourceMenuSnapshot.Read(FilmJson.Member(value, "sourceMenu"));
        LineMenu = FilmLineMenuSnapshot.Read(FilmJson.Member(value, "lineMenu"));
        Directory = FilmDirectorySnapshot.Read(FilmJson.Member(value, "directory"));
        Player = FilmPlayerSnapshot.Read(FilmJson.Member(value, "player"));
    }

    internal JsonElement Raw { get; }
    internal JsonElement Hydrate => FilmJson.Member(Raw, "hydrate");

    internal Guid SessionId { get; }
    internal long Sequence { get; }
    internal string TargetId { get; }
    internal string EntryResolution { get; }
    internal string? AttachmentId { get; }
    internal string Keyword { get; }
    internal string Stage { get; }
    internal string Error { get; }
    internal string ErrorStage { get; }
    internal string ReportError { get; }
    internal bool NoSources { get; }
    internal bool SourcesPending { get; }
    internal FilmWorkSnapshot Work { get; }

    internal FilmSourceMenuSnapshot SourceMenu { get; }
    internal FilmLineMenuSnapshot LineMenu { get; }
    internal FilmDirectorySnapshot Directory { get; }
    internal FilmPlayerSnapshot Player { get; }
}

internal sealed record FilmSourceMenuSnapshot(string? SelectedId, string Placeholder, bool Disabled,
    bool CanLoadMore, bool LoadingMore, IReadOnlyList<FilmSelection> Options)
{
    internal static FilmSourceMenuSnapshot Read(JsonElement value) => new(
        FilmJson.Text(value, "selectedId") is { Length: > 0 } id ? id : null,
        FilmJson.Text(value, "placeholder") is { Length: > 0 } placeholder ? placeholder : "选择站点源",
        FilmJson.Bool(value, "disabled"), FilmJson.Bool(value, "canLoadMore"), FilmJson.Bool(value, "loadingMore"),
        FilmJson.Array(value, "options").Select(option =>
        {
            string label = FilmJson.Text(option, "label");
            string trigger = FilmJson.Text(option, "triggerLabel");
            return new FilmSelection(FilmJson.RequiredText(option, "id"), label,
                Kind: FilmJson.Text(option, "kind"), TriggerLabel: trigger.Length > 0 ? trigger : label,
                Subtitle: FilmJson.Text(option, "subtitle"),
                State: FilmJson.Text(option, "state"),
                Error: FilmJson.Text(option, "error"));
        }).ToArray());
    internal bool SameContent(FilmSourceMenuSnapshot other) =>
        (SelectedId, Placeholder, Disabled, CanLoadMore, LoadingMore) ==
        (other.SelectedId, other.Placeholder, other.Disabled, other.CanLoadMore, other.LoadingMore) && Options.SequenceEqual(other.Options);
}

internal sealed record FilmLineMenuSnapshot(bool Visible, string? SelectedId, IReadOnlyList<FilmSelection> Options)
{
    internal static FilmLineMenuSnapshot Read(JsonElement value) => new(FilmJson.Bool(value, "visible"),
        FilmJson.Text(value, "selectedId") is { Length: > 0 } id ? id : null,
        FilmJson.Array(value, "options").Select(option =>
        {
            string label = FilmJson.Text(option, "label");
            string trigger = FilmJson.Text(option, "triggerLabel");
            return new FilmSelection(FilmJson.RequiredText(option, "id"), label,
                Provider: FilmJson.Text(option, "provider") is { Length: > 0 } provider ? provider : null,
                TriggerLabel: trigger.Length > 0 ? trigger : label);
        }).ToArray());
    internal bool SameContent(FilmLineMenuSnapshot other) => Visible == other.Visible && SelectedId == other.SelectedId && Options.SequenceEqual(other.Options);
}

internal sealed record FilmDirectorySnapshot(string Mode, bool Loading, bool Refreshing, string Error,
    int? SelectedSeason, bool CanLoadMore, bool LoadingMore, bool PreviewEpisodes, bool CanTogglePreview,
    IReadOnlyList<FilmSelection> Seasons, JsonElement Items, JsonElement RawItems)
{
    internal static FilmDirectorySnapshot Read(JsonElement value) => new(
        FilmJson.Text(value, "mode") is { Length: > 0 } mode ? mode : "empty",
        FilmJson.Bool(value, "loading"), FilmJson.Bool(value, "refreshing"), FilmJson.Text(value, "error"),
        FilmJson.Integer(value, "selectedSeason"), FilmJson.Bool(value, "canLoadMore"), FilmJson.Bool(value, "loadingMore"),
        FilmJson.Bool(value, "previewEpisodes"), FilmJson.Bool(value, "canTogglePreview"),
        FilmJson.Array(value, "seasons").Select(season =>
        {
            int number = FilmJson.Integer(season, "season") ?? 1;
            string label = FilmJson.Text(season, "label") is { Length: > 0 } text ? text : $"第{number}季";
            string trigger = FilmJson.Text(season, "triggerLabel");
            return new FilmSelection($"season:{number}", label, Kind: "season", Season: number,
                TriggerLabel: trigger.Length > 0 ? trigger : label);
        }).ToArray(), FilmJson.Copy(FilmJson.Member(value, "items")), FilmJson.Copy(FilmJson.Member(value, "rawItems")));
    internal bool SameContent(FilmDirectorySnapshot other) =>
        (Mode, Loading, Refreshing, Error, SelectedSeason, CanLoadMore, LoadingMore, PreviewEpisodes, CanTogglePreview) ==
        (other.Mode, other.Loading, other.Refreshing, other.Error, other.SelectedSeason, other.CanLoadMore, other.LoadingMore, other.PreviewEpisodes, other.CanTogglePreview) &&
        Seasons.SequenceEqual(other.Seasons) && FilmJson.Equal(Items, other.Items) && FilmJson.Equal(RawItems, other.RawItems);
}

internal sealed record FilmPlayerHistorySnapshot(bool HasSourceBinding);

internal sealed record FilmPlayerSnapshot(bool ShortVideo, bool CanPrevious, bool CanNext, bool CanSwitchSource,
    bool CanAutoSwitch, bool CanBlockSource, string ActiveSourceLabel, string ActiveEpisodeLabel, string ActiveQuality, string ActivePan,
    string Mode, bool CanRetry, string ConstraintAction, string ConstraintProvider, string ConstraintQuality,
    IReadOnlyList<FilmPlayerOption> AvailableQualities, IReadOnlyList<FilmPlayerOption> AvailablePans, FilmPlayerCurrent? Current)
{
    internal int? ActiveSeason { get; init; }
    internal int? ActiveEpisode { get; init; }
    internal (double Position, double Duration)? ResumePreview { get; init; }
    internal FilmPlayerHistorySnapshot? History { get; init; }
    internal static FilmPlayerSnapshot Read(JsonElement value)
    {
        var constraint = FilmJson.Member(value, "constraint");
        return new FilmPlayerSnapshot(FilmJson.Bool(value, "shortVideo"), FilmJson.Bool(value, "canPrevious"), FilmJson.Bool(value, "canNext"),
            FilmJson.Bool(value, "canSwitchSource"), FilmJson.Bool(value, "canAutoSwitch"), FilmJson.Bool(value, "canBlockSource"), FilmJson.Text(value, "activeSourceLabel"),
            FilmJson.Text(value, "activeEpisodeLabel"), FilmJson.Text(value, "activeQuality"), FilmJson.Text(value, "activePan"),
            FilmJson.Text(value, "mode"), FilmJson.Bool(value, "canRetry"), FilmJson.Text(constraint, "action"),
            FilmJson.Text(constraint, "provider"), FilmJson.Text(constraint, "quality"),
            FilmJson.Array(value, "availableQualities").Select(option => new FilmPlayerOption(FilmJson.RequiredText(option, "key"),
                FilmJson.Text(option, "label"), FilmJson.Bool(option, "active"))).ToArray(),
            FilmJson.Array(value, "availablePans").Select(option => new FilmPlayerOption(FilmJson.RequiredText(option, "provider"),
                FilmJson.Text(option, "label"), FilmJson.Bool(option, "active"))).ToArray(), FilmPlayerCurrent.Read(FilmJson.Member(value, "current"))) with
        { ActiveSeason = FilmJson.Integer(value, "activeSeason"), ActiveEpisode = FilmJson.Integer(value, "activeEpisode"), ResumePreview = ReadResumePreview(value), History = ReadHistory(value) };
    }
    private static FilmPlayerHistorySnapshot? ReadHistory(JsonElement value)
    {
        var history = FilmJson.Member(value, "history");
        if (history.ValueKind != JsonValueKind.Object) return null;
        var binding = FilmJson.Member(history, "hasSourceBinding");
        return new FilmPlayerHistorySnapshot(binding.ValueKind != JsonValueKind.False);
    }
    private static (double Position, double Duration)? ReadResumePreview(JsonElement value)
    {
        var preview = FilmJson.Member(value, "resumePreview");
        if (preview.ValueKind is JsonValueKind.Null or JsonValueKind.Undefined) return null;
        return (FilmJson.Number(preview, "position"), FilmJson.Number(preview, "duration"));
    }
    internal bool SamePresentation(FilmPlayerSnapshot other) =>
        (ShortVideo, ActiveSeason, ActiveEpisode, ResumePreview, CanPrevious, CanNext, CanSwitchSource, CanAutoSwitch, CanBlockSource, ActiveSourceLabel, ActiveEpisodeLabel, ActiveQuality,
            ActivePan, Mode, CanRetry, ConstraintAction, ConstraintProvider, ConstraintQuality) ==
        (other.ShortVideo, other.ActiveSeason, other.ActiveEpisode, other.ResumePreview, other.CanPrevious, other.CanNext, other.CanSwitchSource, other.CanAutoSwitch, other.CanBlockSource, other.ActiveSourceLabel, other.ActiveEpisodeLabel,
            other.ActiveQuality, other.ActivePan, other.Mode, other.CanRetry, other.ConstraintAction, other.ConstraintProvider, other.ConstraintQuality) &&
        AvailableQualities.SequenceEqual(other.AvailableQualities) && AvailablePans.SequenceEqual(other.AvailablePans) &&
        Current?.OccurrenceId == other.Current?.OccurrenceId && Current?.CandidateId == other.Current?.CandidateId;
    internal string CurrentOccurrenceId => Current?.OccurrenceId ?? "";
}

public sealed record FilmCandidateItem(string Id, string Name, string Path, string Quality,
    string SourceLabel, string Image, string Overview) : INotifyPropertyChanged
{
    public string DisplayLabel { get; init; } = "";
    public string CurrentStatus => IsSelected ? "当前" : "";
    public bool IsSelected { get; private set; }
    internal void Select(bool value)
    {
        if (IsSelected == value) return;
        IsSelected = value;
        PropertyChanged?.Invoke(this, new(nameof(IsSelected)));
        PropertyChanged?.Invoke(this, new(nameof(CurrentStatus)));
    }
    public event PropertyChangedEventHandler? PropertyChanged;

    internal bool SameDisplay(FilmCandidateItem other) =>
        Id == other.Id && Name == other.Name && Path == other.Path && Quality == other.Quality &&
        SourceLabel == other.SourceLabel && DisplayLabel == other.DisplayLabel &&
        Image == other.Image && Overview == other.Overview;

    internal static FilmCandidateItem Read(JsonElement row, string poster, string overview)
    {
        string id = FilmJson.RequiredText(row, "id");
        string name = FilmJson.Text(row, "fileName");
        if (name.Length == 0) name = FilmJson.Text(row, "title");
        string quality = FilmJson.Text(row, "quality");
        string sourceLabel = FilmJson.Text(row, "sourceLabel");
        string displayLabel = quality.Length > 0 && sourceLabel.Length > 0
            ? $"{quality} - {sourceLabel}"
            : quality.Length > 0 ? quality : sourceLabel.Length > 0 ? sourceLabel : "未知画质";
        return new(id, name, FilmJson.Text(row, "path"), quality, sourceLabel, poster, overview)
        {
            DisplayLabel = displayLabel
        };
    }
}

public sealed record FilmPlayerOption(string Value, string Label, bool IsSelected);
