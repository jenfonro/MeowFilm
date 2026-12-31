namespace MeowFilm.Platform.Storage;

public sealed record StorageStartupFault(string? ErrorCode, string? ErrorDetail);

public sealed record StorageStartupDiagnosis(string DataRoot, StorageStartupFault Data, StorageStartupFault Cache)
{
    public bool HasFault => Data.ErrorCode is not null || Cache.ErrorCode is not null;
}

public enum StorageRepairCategory
{
    Music,
    Film,
    Novel,
    Common,
    Unknown
}

public static class StorageRepairItemKinds
{
    public const string UnrecognizedTable = "UNRECOGNIZED_TABLE";
    public const string UnrecognizedColumn = "UNRECOGNIZED_COLUMN";
    public const string MissingRequiredColumn = "MISSING_REQUIRED_COLUMN";
    public const string InvalidRows = "INVALID_ROWS";
    public const string TableScanTruncated = "TABLE_SCAN_TRUNCATED";
    public const string WalUnreadable = "WAL_UNREADABLE";
    public const string SourceUnreadable = "SOURCE_UNREADABLE";
    public const string UnknownDirectory = "UNKNOWN_DIRECTORY";
    public const string UnknownFile = "UNKNOWN_FILE";
    public const string OrphanResourceDirectory = "ORPHAN_RESOURCE_DIRECTORY";
}

public static class StorageRepairDisplay
{
    public static IReadOnlyList<string> CategoryOrder { get; } = ["music", "film", "novel", "common", "unknown"];

    public static bool IsValidCategory(string? category) => category is "music" or "film" or "novel" or "common" or "unknown";

    public static string CategoryId(StorageRepairCategory category) => category switch
    {
        StorageRepairCategory.Music => "music",
        StorageRepairCategory.Film => "film",
        StorageRepairCategory.Novel => "novel",
        StorageRepairCategory.Common => "common",
        _ => "unknown"
    };

    public static string CategoryTitle(string category) => category switch
    {
        "music" => "音乐",
        "film" => "影视",
        "novel" => "小说",
        "common" => "通用",
        _ => "未知"
    };

    public static string KindTitle(string kind) => kind switch
    {
        StorageRepairItemKinds.UnrecognizedTable => "未知表",
        StorageRepairItemKinds.UnrecognizedColumn => "未知列",
        StorageRepairItemKinds.MissingRequiredColumn => "缺少必填列",
        StorageRepairItemKinds.InvalidRows => "无效记录",
        StorageRepairItemKinds.TableScanTruncated => "读取中断",
        StorageRepairItemKinds.WalUnreadable => "日志损坏",
        StorageRepairItemKinds.SourceUnreadable => "数据库不可读",
        StorageRepairItemKinds.UnknownDirectory => "未知目录",
        StorageRepairItemKinds.UnknownFile => "未知文件",
        StorageRepairItemKinds.OrphanResourceDirectory => "失索引缓存目录",
        _ => kind
    };

    public static string FormatItemDetail(StorageRepairUnrecognizedItem item)
    {
        string title = KindTitle(item.Kind);
        if (item.AffectedCount is not > 0) return title;
        return item.Kind switch
        {
            StorageRepairItemKinds.UnrecognizedTable
                or StorageRepairItemKinds.MissingRequiredColumn
                or StorageRepairItemKinds.InvalidRows
                or StorageRepairItemKinds.TableScanTruncated => $"{title} · {item.AffectedCount.Value} 行",
            StorageRepairItemKinds.OrphanResourceDirectory => $"{title} · {item.AffectedCount.Value} 项",
            _ => title
        };
    }
}

public sealed record StorageRepairUnrecognizedItem(
    string Id,
    string Category,
    string Kind,
    string Scope,
    string Target,
    long? AffectedCount);

public sealed record StorageRepairCategorySummary(
    string Category,
    string Title,
    IReadOnlyList<StorageRepairUnrecognizedItem> Items)
{
    public int Count => Items.Count;
}

public sealed record StorageRepairPreview(
    string RepairId,
    string DataAction,
    string CacheAction,
    string? ArchiveHint,
    IReadOnlyList<StorageRepairCategorySummary> Categories,
    int UnrecognizedCount);
