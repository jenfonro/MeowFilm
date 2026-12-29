namespace MeowFilm.Platform.Storage;

public sealed record StorageStartupFault(string? ErrorCode, string? ErrorDetail);
public sealed record StorageStartupDiagnosis(string DataRoot, StorageStartupFault Data, StorageStartupFault Cache)
{
    public bool HasFault => Data.ErrorCode is not null || Cache.ErrorCode is not null;
}

public sealed record StorageRepairEntry(string Domain, string Table, string Reason, long Rows);
public sealed record StorageRepairPreview(string RepairId, string DataAction, string CacheAction,
    IReadOnlyList<StorageRepairEntry> Restored, IReadOnlyList<StorageRepairEntry> Skipped,
    IReadOnlyList<StorageRepairEntry> Undetermined, string? ArchiveHint);
