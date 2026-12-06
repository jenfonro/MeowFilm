using System.Text.Json;
using MeowFilm.Capabilities.Accounts;
using MeowFilm.Capabilities.Feedback;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Capabilities.Recommendations;
using MeowFilm.Core.Runtime;
using MeowFilm.Core.Media;
using MeowFilm.Platform.Files;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal static class MusicErrors
{
    internal static async Task ReleaseAllAsync(params Func<Task>[] stages)
    {
        List<Exception> failures = [];
        foreach (var stage in stages)
            try { await stage(); } catch (Exception error) { failures.Add(error); }
        if (failures.Count > 0) throw new AggregateException(failures);
    }

    internal static string StorageCode(StorageException error) => error.Error switch
    {
        StorageError.InvalidRequest => "INVALID_REQUEST",
        StorageError.Unavailable => "STORAGE_UNAVAILABLE",
        StorageError.Conflict => "STORAGE_CONFLICT",
        StorageError.Corrupt or StorageError.UnsupportedVersion => "CORRUPT_STORAGE",
        _ => "STORAGE"
    };

    internal static string? ErrorCode(Exception error) => error switch
    {
        MusicOperationException e => e.Code,
        MusicLibraryException e => e.Code,
        MusicAccountException e => e.Code,
        MusicPlatformException e => e.Code,
        RecommendationException e => e.Code,
        MusicFeedbackException e => e.Code,
        BridgeException e => e.Code,
        StorageException e => StorageCode(e),
        OperationCanceledException => "CANCELLED",
        _ => null
    };

    internal static string ErrorText(Exception error) => error switch
    {
        PlaybackException { Code: PlaybackError.InvalidRate } or MusicOperationException { Code: PlaybackError.InvalidRate } => "播放倍速须为 0.5–3，间隔 0.1",
        PlaybackException { Code: PlaybackError.AudioDeviceUnavailable } or MusicOperationException { Code: PlaybackError.AudioDeviceUnavailable } => "当前没有可用的音频输出设备",
        InvalidDataException => "文件不可用",
        MusicLibraryException native => ErrorText(new MusicOperationException(native.Code)),
        MusicAccountException native => ErrorText(new MusicOperationException(native.Code, native.RetryAfterSeconds)),
        MusicPlatformException native => ErrorText(new MusicOperationException(native.Code)),
        RecommendationException native => ErrorText(new MusicOperationException(native.Code)),
        MusicFeedbackException native => ErrorText(new MusicOperationException(native.Code)),
        StorageException native => ErrorText(new MusicOperationException(StorageCode(native))),
        MusicOperationException { Code: "CORRUPT_QUEUE" } => "播放队列数据无效或格式不兼容",
        MusicOperationException { Code: "CORRUPT_HISTORY" } => "播放历史数据无效或格式不兼容",
        MusicOperationException { Code: "CORRUPT_LIBRARY" } => "曲库数据无效或格式不兼容",
        MusicOperationException { Code: "CORRUPT_STORAGE" or "CORRUPT_SYNC" } => "本地数据无效或格式不兼容",
        MusicOperationException { Code: "REVISION_CONFLICT" or "STORAGE_CONFLICT" } => "数据已变更，请刷新",
        MusicOperationException { Code: "LIMIT" } => "操作超过数量限制",
        MusicOperationException { Code: "INVALID_SOURCE_URL" } => "请输入有效的 .js 音源地址",
        MusicOperationException { Code: "SOURCE_DOWNLOAD_FAILED" } => "音源下载失败",
        MusicOperationException { Code: "OFFICIAL_SOURCE_DISABLED" } => "该官方音源已停用",
        MusicOperationException { Code: "OFFICIAL_SOURCES_CHANGED" } => "官方音源设置已变更，请重试",
        MusicOperationException { Code: "SOURCES_CHANGED" } => "音源设置已变更，请重试",
        MusicOperationException { Code: "TARGET_REQUIRED" or "TARGET_CHANGED" } => "未选择匹配的音源、平台或歌曲",
        MusicOperationException { Code: "DISABLED" } => "音源已停用",
        MusicOperationException { Code: "CAPABILITY_UNAVAILABLE" } => "当前音源不支持此操作或音质",
        MusicOperationException { Code: "PERMISSION_DENIED" } => "音源权限未授权",
        MusicOperationException { Code: "AUTH_REQUIRED" } => "当前内容需要平台登录",
        MusicOperationException { Code: "SDK_FAILURE" or "SDK_CLEANUP" } => "网易云订阅验证失败",
        MusicOperationException { Code: "AUTH_CHANGED" or "AUTH_EXPIRED" } => "平台登录状态已失效",
        MusicOperationException { Code: "VIP_REQUIRED" } => "当前官方音源需要有效会员",
        MusicOperationException { Code: "TRIAL_ONLY" or "PLAYBACK_RESTRICTED" } => "当前歌曲暂无完整播放权限",
        MusicOperationException { Code: "PLAYBACK_UNAVAILABLE" } => "未找到可用的完整音频",
        MusicOperationException { Code: "QUALITY_UNAVAILABLE" or "QUALITY_DISABLED" } => "当前音质不可用",
        MusicOperationException { Code: "RECORDING_REQUIRED" } => "请选择歌曲版本",
        MusicOperationException { Code: "RECORDING_UNAVAILABLE" or "IDENTITY_MISMATCH" } => "歌曲版本不匹配",
        MusicOperationException { Code: "UNSUPPORTED" } => "当前平台不提供此内容",
        MusicOperationException { Code: "TIMEOUT" } => "请求超时",
        MusicOperationException { Code: "CATALOG_FAILED" or "UPSTREAM_FORMAT" or "FORMAT" } => "平台内容暂不可用",
        MusicOperationException { Code: "STALE_SESSION" } => "音源已变更，请重新播放",
        MusicOperationException { Code: "MEDIA_HEADERS_UNSUPPORTED" } => "此音频需要尚未支持的请求头",
        MusicOperationException { Code: "SCRIPT_ENCODING" } => "音源脚本编码无效",
        MusicOperationException { Code: "SCRIPT_INTEGRITY" } => "音源脚本内容已变化",
        MusicOperationException { Code: "ROLLBACK_UNAVAILABLE" } => "没有可回退的音源版本",
        MusicOperationException { Code: "SCRIPT_EXCEPTION" or "SCRIPT_PROTOCOL_ERROR" } => "音源执行失败",
        SelectedLyricSnapshotException { Error: SelectedLyricSnapshotError.InvalidEncoding } => "歌词文本编码无效",
        SelectedLyricSnapshotException { Error: SelectedLyricSnapshotError.TooLarge } => "歌词文件超过大小限制",
        SelectedScriptSnapshotException or SelectedLyricSnapshotException => "所选文件不可用",
        MusicOperationException { Code: "INVALID_LYRIC_RESPONSE" } => "歌词格式无效",
        MusicOperationException { Code: "SCRIPT_RUNTIME_UNAVAILABLE" } => "脚本音源服务不可用",
        MusicOperationException { Code: "SOURCE_DISABLED" } => "音源已停用",
        MusicOperationException { Code: "SOURCE_NOT_FOUND" } => "音源不存在",
        MusicOperationException { Code: "STALE_SOURCE" } => "音源已变更，请重试",
        MusicOperationException { Code: "SCRIPT_FAILURE" } => "音源执行失败",
        MusicOperationException { Code: "SCRIPT_CLEANUP" } => "音源未能完全停止，请重启后重试",
        MusicOperationException { Code: "MEDIA_UNAVAILABLE" or "INVALID_MEDIA_CANDIDATE" or "EXPIRED_MEDIA_CANDIDATE" } => "音源未返回可用音频",
        MusicOperationException { Code: "RECORDING_MISMATCH" } => "音源返回的歌曲不匹配",
        JsonException => "JSON 格式错误",
        BridgeException { Code: "CLOSED" } => "业务连接已中断",
        _ => "操作失败，请重试"
    };
}
