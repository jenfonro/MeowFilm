import Foundation

public struct StorageStartupDiagnosis: Error, Equatable, Sendable {
    public let dataRoot: URL
    public let dataErrorCode: String?
    public let dataErrorDetail: String?
    public let cacheErrorCode: String?
    public let cacheErrorDetail: String?
    public var hasFault: Bool { dataErrorCode != nil || cacheErrorCode != nil }

    public init(dataRoot: URL, dataErrorCode: String? = nil, dataErrorDetail: String? = nil,
                cacheErrorCode: String? = nil, cacheErrorDetail: String? = nil) {
        self.dataRoot = dataRoot
        self.dataErrorCode = dataErrorCode
        self.dataErrorDetail = dataErrorDetail
        self.cacheErrorCode = cacheErrorCode
        self.cacheErrorDetail = cacheErrorDetail
    }
}

public enum SQLiteStorageRepairCategory: String, CaseIterable, Sendable, Equatable, Hashable {
    case music
    case film
    case novel
    case common
    case unknown

    public var displayTitle: String {
        switch self {
        case .music: return "音乐"
        case .film: return "影视"
        case .novel: return "小说"
        case .common: return "通用"
        case .unknown: return "未知"
        }
    }
}

public enum SQLiteStorageRepairItemKind: String, Sendable, Equatable, Hashable {
    case unrecognizedTable = "UNRECOGNIZED_TABLE"
    case unrecognizedColumn = "UNRECOGNIZED_COLUMN"
    case missingRequiredColumn = "MISSING_REQUIRED_COLUMN"
    case invalidRows = "INVALID_ROWS"
    case tableScanTruncated = "TABLE_SCAN_TRUNCATED"
    case walUnreadable = "WAL_UNREADABLE"
    case sourceUnreadable = "SOURCE_UNREADABLE"
    case unknownDirectory = "UNKNOWN_DIRECTORY"
    case unknownFile = "UNKNOWN_FILE"
    case orphanResourceDirectory = "ORPHAN_RESOURCE_DIRECTORY"

    public var displayTitle: String {
        switch self {
        case .unrecognizedTable: return "未知表"
        case .unrecognizedColumn: return "未知列"
        case .missingRequiredColumn: return "缺少必填列"
        case .invalidRows: return "无效记录"
        case .tableScanTruncated: return "读取中断"
        case .walUnreadable: return "日志损坏"
        case .sourceUnreadable: return "数据库不可读"
        case .unknownDirectory: return "未知目录"
        case .unknownFile: return "未知文件"
        case .orphanResourceDirectory: return "失索引缓存目录"
        }
    }
}

public struct SQLiteStorageRepairUnrecognizedItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let category: SQLiteStorageRepairCategory
    public let kind: SQLiteStorageRepairItemKind
    public let scope: String
    public let target: String
    public let affectedCount: Int?

    public init(
        scope: String,
        kind: SQLiteStorageRepairItemKind,
        target: String,
        category: SQLiteStorageRepairCategory,
        affectedCount: Int? = nil
    ) {
        self.id = "\(scope):\(kind.rawValue):\(target)"
        self.category = category
        self.kind = kind
        self.scope = scope
        self.target = target
        self.affectedCount = affectedCount
    }

    public var formattedDetail: String {
        guard let count = affectedCount, count > 0 else { return kind.displayTitle }
        switch kind {
        case .unrecognizedTable, .missingRequiredColumn, .invalidRows, .tableScanTruncated:
            return "\(kind.displayTitle) · \(count) 行"
        case .orphanResourceDirectory:
            return "\(kind.displayTitle) · \(count) 项"
        case .unrecognizedColumn, .walUnreadable, .sourceUnreadable, .unknownDirectory, .unknownFile:
            return kind.displayTitle
        }
    }
}

public struct SQLiteStorageRepairCategorySummary: Sendable, Equatable {
    public let category: SQLiteStorageRepairCategory
    public let items: [SQLiteStorageRepairUnrecognizedItem]
    public var count: Int { items.count }

    public init(category: SQLiteStorageRepairCategory, items: [SQLiteStorageRepairUnrecognizedItem]) {
        self.category = category
        self.items = items
    }
}

struct SQLiteStorageRepairCleanupPlan: Sendable, Equatable {
    var orphanResourceDirectories: [String] = []
    var orphanResourceFiles: [String] = []
    var transientCleanupPaths: [String] = []
    var unknownCleanupPaths: [String] = []
}

public struct SQLiteStorageRepairPreview: Sendable, Equatable {
    public let repairID: UUID
    public let dataAction: String
    public let cacheAction: String
    public let archiveHint: String?
    public let categories: [SQLiteStorageRepairCategorySummary]
    public let unrecognizedCount: Int
    let diagnosis: StorageStartupDiagnosis
    let cleanupPlan: SQLiteStorageRepairCleanupPlan
}

public struct SQLiteStorageRepairReport: Sendable, Equatable {
    public let repairID: UUID
    public let dataAction: String
    public let cacheAction: String
    public let unrecognizedCount: Int
}
