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
        MusicNoCopyrightException => "NO_COPYRIGHT",
        MusicOperationException e => e.Code,
        PlaybackException e => e.Code,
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
        MusicNoCopyrightException e => $"{MusicSourceRow.PlatformName(e.Platform)}无版权，并无其他音源可用",
        InvalidDataException => "文件不可用",
        SelectedLyricSnapshotException { Error: SelectedLyricSnapshotError.InvalidEncoding } => "歌词文本编码无效",
        SelectedLyricSnapshotException { Error: SelectedLyricSnapshotError.TooLarge } => "歌词文件超过大小限制",
        SelectedScriptSnapshotException { Error: SelectedScriptSnapshotError.TooLarge } => "音源脚本文件超过大小限制",
        SelectedScriptSnapshotException or SelectedLyricSnapshotException => "所选文件不可用",
        JsonException => "JSON 格式错误",
        _ => ErrorCode(error) is { } code ? ErrorText(code) : "操作失败，请重试"
    };

    internal static string ErrorText(string code) => code switch
    {
        PlaybackError.InvalidRate => "播放倍速须为 0.5–3，间隔 0.1",
        PlaybackError.AudioDeviceUnavailable => "当前没有可用的音频输出设备",
        PlaybackError.InvalidRequest => "播放请求无效",
        PlaybackError.UnsupportedUri => "不支持此音频地址",
        PlaybackError.UnsupportedHeaders or PlaybackError.InvalidHeaders => "音频请求头不可用",
        PlaybackError.UnsupportedAdaptive => "不支持此自适应音频格式",
        PlaybackError.AdaptiveDrmUnsupported => "不支持此音频的加密保护",
        PlaybackError.HttpUnauthorized => "音频访问未获授权",
        PlaybackError.HttpNotFound => "音频不存在",
        PlaybackError.HttpExpired => "音频地址已过期",
        PlaybackError.HttpThrottled => "音频请求过于频繁",
        PlaybackError.HttpDeadline => "音频请求超时",
        PlaybackError.HttpNetworkFailed => "音频网络请求失败",
        PlaybackError.HttpTlsFailed => "音频安全连接失败",
        PlaybackError.HttpServerFailed => "音频服务暂不可用",
        PlaybackError.HttpStatusFailed => "音频请求失败",
        PlaybackError.HttpRedirectFailed => "音频地址跳转失败",
        PlaybackError.HttpInvalidRange or PlaybackError.HttpRangeRejected => "音频分段读取不可用",
        PlaybackError.HttpRepresentationChanged => "音频内容已变更",
        PlaybackError.HttpEncodingUnsupported => "不支持此音频传输编码",
        PlaybackError.HttpFormatUnsupported or PlaybackError.ReadFormatUnsupported => "不支持此音频格式",
        PlaybackError.HttpTruncated or PlaybackError.ReadTruncated => "音频数据不完整",
        PlaybackError.ReadFailed => "音频读取失败",
        PlaybackError.ReadChanged => "音频文件已变更",
        PlaybackError.ReadSeekFailed => "音频定位读取失败",
        PlaybackError.ReadRevoked or PlaybackError.ResourceRevoked => "音频访问已撤销",
        PlaybackError.InvalidReadLease or PlaybackError.InvalidResourceLease => "音频资源不可用",
        PlaybackError.NotSeekable => "此音频不支持定位",
        PlaybackError.InvalidSeek => "播放位置无效",
        PlaybackError.InvalidTrack or PlaybackError.TrackMetadataInvalid => "音轨信息无效",
        PlaybackError.TrackSelectionFailed => "音轨切换失败",
        PlaybackError.OpenFailed => "音频打开失败",
        PlaybackError.PlaybackFailed => "音频播放失败",
        PlaybackError.CommandFailed => "播放操作失败",
        PlaybackError.NativeUnavailable => "音频播放内核不可用",
        PlaybackError.ReleaseFailed => "音频资源未能完全释放",
        PlaybackError.DispatcherUnavailable => "播放调度服务不可用",
        PlaybackError.WrongThread => "播放操作的线程无效",
        PlaybackError.Disposed => "播放器已关闭",
        PlaybackError.FilmFormatUnsupported => "不支持此视频格式",
        PlaybackError.FilmEncryptionUnsupported => "不支持此视频的加密保护",
        PlaybackError.FilmDecodeFailed => "视频解码失败",
        PlaybackError.FilmAudioFailed => "视频音频输出失败",
        PlaybackError.FilmRenderFailed => "视频画面输出失败",
        PlaybackError.FilmHdrDisplayUnsupported => "当前显示设备不支持此 HDR 视频",
        PlaybackError.FilmDoviUnsupported => "不支持此杜比视界视频",
        PlaybackError.FilmDeviceLost => "视频输出设备已断开",
        "CORRUPT_QUEUE" => "播放队列数据无效或格式不兼容",
        "CORRUPT_HISTORY" => "播放历史数据无效或格式不兼容",
        "CORRUPT_LIBRARY" => "曲库数据无效或格式不兼容",
        "CORRUPT_STORAGE" or "CORRUPT_SYNC" => "本地数据无效或格式不兼容",
        "REVISION_CONFLICT" or "STORAGE_CONFLICT" => "数据已变更，请刷新",
        "LIMIT" => "操作超过数量限制",
        "PAYLOAD_TOO_LARGE" => "文件或请求体积超过大小限制",
        "INVALID_SOURCE_URL" => "请输入有效的 .js 音源地址",
        "SOURCE_DOWNLOAD_FAILED" => "音源下载失败",
        "OFFICIAL_SOURCE_DISABLED" => "该官方音源已停用",
        "OFFICIAL_SOURCES_CHANGED" => "官方音源设置已变更，请重试",
        "SOURCES_CHANGED" => "音源设置已变更，请重试",
        "TARGET_REQUIRED" or "TARGET_CHANGED" => "未选择匹配的音源、平台或歌曲",
        "DISABLED" => "音源已停用",
        "CAPABILITY_UNAVAILABLE" => "当前音源不支持此操作或音质",
        "PERMISSION_DENIED" => "音源权限未授权",
        "AUTH_REQUIRED" => "当前内容需要平台登录",
        "FORBIDDEN" => "当前账号无权访问",
        "INVALID_CREDENTIALS" or "CREDENTIALS_UNAVAILABLE" => "平台凭据不可用",
        "VERIFICATION_REQUIRED" => "请先完成账号验证",
        "SONG_ID_CONFLICT" => "歌曲来源关联了多首不同歌曲",
        "CONFIRMATION_EXPIRED" => "同步内容已变化，请重新确认",
        "READ_ONLY" => "平台歌单只读，已保留本地内容",
        "CREATE_UNCONFIRMED" => "新建歌单结果待确认",
        "SIGNATURE_REQUIRED" => "平台请求签名不可用",
        "DEVICE_LIMIT" => "平台登录设备数量已达上限",
        "DEVICE_CONTEXT_REQUIRED" or "DEVICE_REQUIRED" => "平台客户端状态不可用",
        "SESSION_CHANGED" => "平台会话已变更",
        "PAGINATION_STALLED" => "分页未前进",
        "INCOMPLETE_PAGE" => "歌单内容不完整",
        "INVALID_RESPONSE" or "INVALID_REQUEST" => "平台内容格式无效",
        "RATE_LIMITED" => "平台请求过于频繁",
        "NETWORK_ERROR" => "平台网络请求失败",
        "UPSTREAM_ERROR" => "平台服务暂不可用",
        "ORIGIN_DENIED" or "REDIRECT_DENIED" => "平台请求地址未获授权",
        "NOT_FOUND" => "内容不存在",
        "CANCELLED" => "",
        "SEARCH_SETTINGS_UNCONFIRMED" => "搜索设置待核对",
        "SEARCH_SETTINGS_CHANGED" => "搜索设置已变更，请重新搜索",
        "SEARCH_NOT_FOUND" => "搜索结果已失效",
        "SEARCH_BUSY" => "正在结束上次搜索",
        "CLOSED" or "DISCONNECTED" => "运行器不可用，请重试",
        "CATALOG_TOKEN_EXPIRED" => "歌单加载结果已失效",
        "CATALOG_CONTENT_EXPIRED" => "内容已过期，请刷新",
        "STORAGE" or "STORAGE_UNAVAILABLE" => "本地保存失败",
        "COMMIT_UNKNOWN" => "保存结果尚未确认，请刷新核对",
        "EMPTY_RECOMMENDATIONS" => "当前没有可播放的推荐歌曲",
        "SESSION_NOT_FOUND" or "STALE_QUEUE" => "推荐会话已过期，请重新开启",
        "SDK_FAILURE" or "SDK_CLEANUP" => "网易云订阅验证失败",
        "AUTH_CHANGED" or "AUTH_EXPIRED" => "平台登录状态已失效",
        "VIP_REQUIRED" => "当前官方音源需要有效会员",
        "TRIAL_ONLY" or "PLAYBACK_RESTRICTED" => "当前歌曲暂无完整播放权限",
        "NO_COPYRIGHT" => "平台无版权，并无其他音源可用",
        "PLAYBACK_UNAVAILABLE" => "未找到可用的完整音频",
        "QUALITY_UNAVAILABLE" or "QUALITY_DISABLED" => "当前音质不可用",
        "RECORDING_REQUIRED" => "请选择歌曲版本",
        "RECORDING_UNAVAILABLE" or "IDENTITY_MISMATCH" => "歌曲版本不匹配",
        "UNSUPPORTED" => "当前平台不提供此内容",
        "TIMEOUT" => "请求超时",
        "CATALOG_FAILED" or "UPSTREAM_FORMAT" or "FORMAT" => "平台内容暂不可用",
        "STALE_SESSION" => "音源已变更，请重新播放",
        "MEDIA_HEADERS_UNSUPPORTED" => "此音频需要尚未支持的请求头",
        "SCRIPT_ENCODING" => "音源脚本编码无效",
        "SCRIPT_INTEGRITY" => "音源脚本内容已变化",
        "ROLLBACK_UNAVAILABLE" => "没有可回退的音源版本",
        "SCRIPT_EXCEPTION" or "SCRIPT_PROTOCOL_ERROR" => "音源执行失败",
        "INVALID_LYRIC_RESPONSE" => "歌词格式无效",
        "SCRIPT_RUNTIME_UNAVAILABLE" => "脚本音源服务不可用",
        "SOURCE_DISABLED" => "音源已停用",
        "SOURCE_NOT_FOUND" => "音源不存在",
        "STALE_SOURCE" => "音源已变更，请重试",
        "SCRIPT_FAILURE" => "音源执行失败",
        "SCRIPT_CLEANUP" => "音源未能完全停止，请重启后重试",
        "MEDIA_UNAVAILABLE" or "INVALID_MEDIA_CANDIDATE" or "EXPIRED_MEDIA_CANDIDATE" => "音源未返回可用音频",
        "RECORDING_MISMATCH" => "音源返回的歌曲不匹配",
        "TRANSFER_FORMAT" => "账号文件格式无效",
        "INVALID_PHONE" => "手机号格式无效",
        "INVALID_CODE" => "验证码无效",
        "BUSY" => "操作正在进行中",
        "SMS_SEND_UNCONFIRMED" => "短信发送结果待确认",
        "QR_EXPIRED" => "二维码已过期",
        "ACCOUNT_SELECTION_REQUIRED" => "请选择账号",
        "HANDOFF_REJECTED" => "账号交接被拒绝",
        "UPSTREAM_HTTP" => "平台请求失败",
        "CLOUD_RESPONSE_UNCONFIRMED" => "云端响应待确认",
        "REMOTE_CHANGED" => "远端内容已变更",
        "START_UNCONFIRMED" => "启动结果待确认",
        "UPSTREAM_UNCONFIRMED" => "平台结果待确认",
        "TRANSPORT_ERROR" or "METHOD_UNAVAILABLE" => "传输服务不可用",
        "DB_UNAVAILABLE" => "本地数据库不可用",
        "CONFIRMATION_REQUIRED" or "FAVORITES_UNCONFIRMED" or "WRITE_UNCONFIRMED" or "DELETE_UNCONFIRMED" or "MEMBERS_UNCONFIRMED" => "同步结果待确认",
        "ACCOUNT_REPLACED" or "ACCOUNT_REBIND_REQUIRED" => "账号已变更，请重新绑定",
        "REMOTE_MISSING" or "SONG_NOT_FOUND" => "远端内容不存在",
        "REMOTE_ORDER_UNSUPPORTED" => "远端排序不受支持",
        "SYNC_CLOUD_TRANSPORT_REQUIRED" or "SYNC_FAILED" => "同步失败",
        "PENDING_WRITE" or "PENDING_TARGET_DISABLED" or "PENDING_ACCOUNT_CHANGED" => "同步写入待处理",
        "RECORDING_CONFLICT" => "歌曲版本冲突",
        "TRANSFER_FILE" => "账号文件读写失败",
        _ => "操作失败，请重试"
    };
}
