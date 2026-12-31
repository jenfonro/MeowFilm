import Foundation
import MeowSQLite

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

public struct SQLiteStorageRepairEntry: Sendable, Equatable {
    public let domain: String
    public let table: String
    public let reason: String
    public let rows: Int

    fileprivate init(_ table: String, _ reason: String, rows: Int = 0) {
        let name = table.hasPrefix("ios_") ? String(table.dropFirst(4)) : table
        switch name.prefix(while: { $0 != "_" }) {
        case "music": domain = "music"
        case "film", "cat", "douban", "tmdb", "playback": domain = "film"
        case "novel": domain = "novel"
        case "pan": domain = "pan"
        case "search": domain = "search"
        case "source": domain = "source"
        default: domain = "storage"
        }
        self.table = table
        self.reason = reason
        self.rows = rows
    }
}

public struct SQLiteStorageRepairPreview: Sendable, Equatable {
    public let repairID: UUID
    public let dataAction: String
    public let cacheAction: String
    public let restored: [SQLiteStorageRepairEntry]
    public let skipped: [SQLiteStorageRepairEntry]
    public let undetermined: [SQLiteStorageRepairEntry]
    public let archiveHint: String?
    fileprivate let diagnosis: StorageStartupDiagnosis
}

public struct SQLiteStorageRepairReport: Sendable, Equatable {
    public let repairID: UUID
    public let restored: [SQLiteStorageRepairEntry]
    public let skipped: [SQLiteStorageRepairEntry]
    public let undetermined: [SQLiteStorageRepairEntry]
}

/// Only the maintenance shell owns a preview. All database work is confined to its staging directory.
public final class SQLiteStorageRepairService: Sendable {
    public init() {}

    private let files = FileManager.default
    private let companions = ["-wal", "-shm", "-journal"]

    private func stageRoot(_ root: URL) -> URL {
        root.appendingPathComponent("tmp/storage-repair", isDirectory: true)
    }

    private func removeIfPresent(_ url: URL) throws {
        if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
    }

    public func preparePreview(dataRoot: URL, diagnosis: StorageStartupDiagnosis) throws -> SQLiteStorageRepairPreview {
        guard diagnosis.hasFault, dataRoot == diagnosis.dataRoot else { throw SQLiteStorageError.conflict }
        let base = stageRoot(dataRoot)
        try removeIfPresent(base)
        let id = UUID()
        let stage = base.appendingPathComponent(id.uuidString, isDirectory: true)
        do {
            try files.createDirectory(at: stage, withIntermediateDirectories: true)
            var summary = Summary()
            let action: String
            if diagnosis.dataErrorCode == nil {
                action = "keep_healthy"
            } else {
                let original = dataRoot.appendingPathComponent("storage-v1").appendingPathComponent(SQLiteDatabaseRole.data.fileName)
                let source = try copySource(original, into: stage, summary: &summary)
                defer { source?.connection.close() }
                action = source == nil ? "fresh_empty" : "restore_schema_known"
                try buildCandidate(stage.appendingPathComponent("candidate.sqlite3"), source: source, summary: &summary)
            }
            return SQLiteStorageRepairPreview(
                repairID: id, dataAction: action, cacheAction: "drop_and_rebuild",
                restored: summary.restored.sorted { $0.domain < $1.domain }, skipped: summary.skipped.sorted { $0.domain < $1.domain },
                undetermined: summary.undetermined.sorted { $0.domain < $1.domain },
                archiveHint: diagnosis.dataErrorCode == nil ? nil : "storage-v1/repair-archive",
                diagnosis: diagnosis
            )
        } catch {
            try removeIfPresent(stage)
            throw error
        }
    }

    public func cancelPreview(dataRoot: URL, repairID: UUID) throws {
        try removeIfPresent(stageRoot(dataRoot).appendingPathComponent(repairID.uuidString, isDirectory: true))
    }

    @discardableResult
    public func commitPreparedRepair(dataRoot: URL, diagnosis: StorageStartupDiagnosis,
                                     preview: SQLiteStorageRepairPreview) async throws -> SQLiteStorageRepairReport {
        let stage = stageRoot(dataRoot).appendingPathComponent(preview.repairID.uuidString, isDirectory: true)
        guard diagnosis == preview.diagnosis, diagnosis.dataRoot == dataRoot,
              files.fileExists(atPath: stage.path) else { throw SQLiteStorageError.conflict }
        let store = dataRoot.appendingPathComponent("storage-v1", isDirectory: true)
        do {
            if diagnosis.dataErrorCode != nil {
                let candidate = stage.appendingPathComponent("candidate.sqlite3")
                try verifyCandidate(candidate)
                try install(candidate, in: store, id: preview.repairID)
            }
            let cache = store.appendingPathComponent(SQLiteDatabaseRole.cache.fileName)
            for suffix in [""] + companions {
                try removeIfPresent(URL(fileURLWithPath: cache.path + suffix))
            }
            for name in ["artwork", "music-audio", "film-video"] {
                try removeIfPresent(dataRoot.appendingPathComponent("resources-v1").appendingPathComponent(name))
            }
        } catch {
            try removeIfPresent(stage)
            throw error
        }
        try files.removeItem(at: stage)
        return SQLiteStorageRepairReport(repairID: preview.repairID, restored: preview.restored,
                                         skipped: preview.skipped, undetermined: preview.undetermined)
    }

    private func install(_ candidate: URL, in store: URL, id: UUID) throws {
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "")
        let archive = store.appendingPathComponent("repair-archive", isDirectory: true)
            .appendingPathComponent("\(stamp)-\(id.uuidString.prefix(8))", isDirectory: true)
        try files.createDirectory(at: archive, withIntermediateDirectories: true)
        let name = SQLiteDatabaseRole.data.fileName
        var moved: [String] = []
        do {
            for suffix in [""] + companions {
                let original = store.appendingPathComponent(name + suffix)
                if files.fileExists(atPath: original.path) {
                    try files.moveItem(at: original, to: archive.appendingPathComponent(name + suffix))
                    moved.append(name + suffix)
                }
            }
            try files.moveItem(at: candidate, to: store.appendingPathComponent(name))
        } catch {
            // Keep any files that cannot be put back in the archive for manual recovery.
            for file in moved.reversed() {
                try? files.moveItem(at: archive.appendingPathComponent(file), to: store.appendingPathComponent(file))
            }
            throw error
        }
    }
}

// Repair handles never enter the app's strict two-lane startup path, even for candidate verification.
private extension SQLiteStorageRepairService {
    final class Handle {
        let db: SQLiteConnection

        init(_ url: URL, readOnly: Bool) throws {
            var raw: OpaquePointer?
            let mode = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
            let status = sqlite3_open_v2(url.path, &raw, mode | SQLITE_OPEN_FULLMUTEX, nil)
            guard status == SQLITE_OK, let raw else {
                if let raw { sqlite3_close_v2(raw) }
                throw SQLiteConnection.failure(status)
            }
            db = SQLiteConnection(raw, isReadOnly: readOnly)
            do {
                try db.scan("PRAGMA busy_timeout=5000") { _ in }
                try db.scan("PRAGMA trusted_schema=OFF") { _ in }
                if readOnly { try db.scan("PRAGMA query_only=ON") { _ in } }
            } catch {
                close()
                throw error
            }
        }

        func close() {
            db.releaseStatements()
            sqlite3_close_v2(db.handle)
        }
    }

    struct Source {
        let connection: Handle
        let tables: [String]

        init(_ url: URL) throws {
            let handle = try Handle(url, readOnly: true)
            do {
                tables = try SQLiteStorageRepairService.tables(in: handle.db)
                connection = handle
            } catch {
                handle.close()
                throw error
            }
        }
    }

    func copySource(_ original: URL, into stage: URL, summary: inout Summary) throws -> Source? {
        guard files.fileExists(atPath: original.path),
              try original.resourceValues(forKeys: [.fileSizeKey]).fileSize != 0 else {
            summary.undetermined.append(.init(SQLiteDatabaseRole.data.fileName, "SOURCE_UNREADABLE"))
            return nil
        }
        let copy = stage.appendingPathComponent("source.sqlite3")
        try files.copyItem(at: original, to: copy)
        let wal = URL(fileURLWithPath: original.path + "-wal")
        switch try SQLiteDatabase.walStatus(at: wal) {
        case .valid:
            let copiedWAL = URL(fileURLWithPath: copy.path + "-wal")
            try files.copyItem(at: wal, to: copiedWAL)
            do { return try Source(copy) }
            catch {
                try removeIfPresent(copiedWAL)
                try removeIfPresent(URL(fileURLWithPath: copy.path + "-shm"))
                summary.undetermined.append(.init(SQLiteDatabaseRole.data.fileName, "WAL_UNREADABLE"))
            }
        case .invalid:
            summary.undetermined.append(.init(SQLiteDatabaseRole.data.fileName, "WAL_UNREADABLE"))
        case .absentOrEmpty: break
        }
        do { return try Source(copy) }
        catch {
            summary.undetermined.append(.init(SQLiteDatabaseRole.data.fileName, "SOURCE_UNREADABLE"))
            return nil
        }
    }

    func buildCandidate(_ url: URL, source: Source?, summary: inout Summary) throws {
        let definition = try SQLiteSchema.load(role: .data)
        let handle = try Handle(url, readOnly: false)
        defer { handle.close() }
        let db = handle.db
        try db.scan("PRAGMA foreign_keys=ON") { _ in }
        try db.scan("PRAGMA auto_vacuum=INCREMENTAL") { _ in }
        guard try db.queryOne("PRAGMA journal_mode=WAL", map: { try $0.text(0) }) == "wal" else {
            throw SQLiteStorageError.io
        }
        try db.scan("PRAGMA synchronous=FULL") { _ in }
        try db.scan("PRAGMA temp_store=MEMORY") { _ in }
        try db.scan("PRAGMA cache_size=-16384") { _ in }
        try SQLiteDatabase.transaction(db) { target in
            try SQLiteSchema.install(definition, in: target)
            if let source { try importTables(source, into: target, summary: &summary) }
            try target.execute("UPDATE ios_music_sync_selections SET overwrite_favorites_digest=NULL, overwrite_playlists_digest=NULL, approved_confirmation_token=NULL")
            try target.execute("UPDATE ios_music_sync_state SET phase='idle', confirmation_token=NULL, confirmation_code=NULL, confirmation_count=NULL, confirmation_platform=NULL, confirmation_account_id=NULL, confirmation_account_scope=NULL")
            try check(target, full: true)
        }
        guard try db.queryOne("PRAGMA wal_checkpoint(TRUNCATE)", map: { try $0.integer(0) }) == 0,
              try db.queryOne("PRAGMA journal_mode=DELETE", map: { try $0.text(0) }) == "delete" else {
            throw SQLiteStorageError.io
        }
    }

    func verifyCandidate(_ url: URL) throws {
        guard files.fileExists(atPath: url.path),
              !companions.contains(where: { files.fileExists(atPath: url.path + $0) }) else {
            throw SQLiteStorageError.corrupt
        }
        let handle = try Handle(url, readOnly: true)
        defer { handle.close() }
        let db = handle.db
        guard try db.queryOne("PRAGMA application_id", map: { try $0.integer(0) }) == SQLiteSchema.dataApplicationID,
              try db.queryOne("PRAGMA user_version", map: { try $0.integer(0) }) == SQLiteSchema.version else {
            throw SQLiteStorageError.invalidSchema
        }
        try SQLiteSchema.verifyStructure(of: db, against: SQLiteSchema.load(role: .data))
        try check(db, full: false)
    }

    func check(_ db: SQLiteConnection, full: Bool) throws {
        let sql = full ? "PRAGMA integrity_check" : "PRAGMA quick_check"
        guard try db.queryOne(sql, map: { try $0.text(0) }) == "ok" else { throw SQLiteStorageError.corrupt }
        try db.scan("PRAGMA foreign_key_check") { _ in throw SQLiteStorageError.corrupt }
    }
}

private extension SQLiteStorageRepairService {
    struct Summary {
        var restored: [SQLiteStorageRepairEntry] = []
        var skipped: [SQLiteStorageRepairEntry] = []
        var undetermined: [SQLiteStorageRepairEntry] = []

        mutating func skip(_ table: String, reason: String, in source: SQLiteConnection) {
            let sql = "SELECT count(*) FROM \(SQLiteConnection.identifier(table))"
            if let count = try? source.queryOne(sql, map: { try $0.integer(0) }) {
                skipped.append(.init(table, reason, rows: count))
            } else {
                skipped.append(.init(table, reason))
                undetermined.append(.init(table, "TABLE_SCAN_TRUNCATED"))
            }
        }
    }

    static func tables(in db: SQLiteConnection) throws -> [String] {
        try db.query("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT GLOB 'sqlite_*' ORDER BY rowid") {
            try $0.text(0)
        }
    }

    /// Kahn's ready set uses schema order for ties; self-edges are handled by the row scan.
    func tableOrder(_ db: SQLiteConnection) throws -> [String] {
        let tables = try Self.tables(in: db)
        var parents: [String: Set<String>] = [:]
        for table in tables {
            let references = try db.query("PRAGMA foreign_key_list(\(SQLiteConnection.identifier(table)))") {
                try $0.text(2)
            }
            parents[table] = Set(references).subtracting([table])
        }
        var order: [String] = []
        while !parents.isEmpty {
            guard let next = tables.first(where: { parents[$0]?.isEmpty == true }) else {
                throw SQLiteStorageError.invalidSchema
            }
            order.append(next)
            parents.removeValue(forKey: next)
            for child in tables { parents[child]?.remove(next) }
        }
        return order
    }

    struct Column {
        let name: String
        let required: Bool
    }

    func importTables(_ source: Source, into target: SQLiteConnection, summary: inout Summary) throws {
        let order = try tableOrder(target)
        let db = source.connection.db
        let known = Set(order)
        let available = Set(source.tables)
        for table in source.tables where !known.contains(table) {
            summary.skip(table, reason: "UNRECOGNIZED_TABLE", in: db)
        }
        for table in order where available.contains(table) && table != "storage_identity" {
            try Task.checkCancellation()
            switch table {
            case "ios_music_feedback_outbox", "ios_music_sync_fences", "ios_music_sync_fence_members", "sync_outbox_events":
                summary.skip(table, reason: "DISCARDED_SAFETY_BOUNDARY", in: db)
                continue
            default: break
            }
            let quoted = SQLiteConnection.identifier(table)
            let info = "PRAGMA table_info(\(quoted))"
            let columns = try target.query(info) { row in
                Column(name: try row.text(1), required: try row.bool(3) && row.isNull(4))
            }
            let sourceNames: Set<String>
            do { sourceNames = Set(try db.query(info) { try $0.text(1) }) }
            catch SQLiteStorageError.corrupt {
                summary.undetermined.append(.init(table, "TABLE_SCAN_TRUNCATED"))
                continue
            }
            let names = columns.map(\.name)
            for unknown in sourceNames.subtracting(names).sorted() {
                summary.skipped.append(.init("\(table).\(unknown)", "UNRECOGNIZED_COLUMN"))
            }
            let common = names.filter(sourceNames.contains)
            if common.isEmpty || columns.contains(where: { $0.required && !sourceNames.contains($0.name) }) {
                summary.skip(table, reason: "MISSING_REQUIRED_COLUMN", in: db)
                continue
            }
            let seeded = try target.queryOne("SELECT count(*) FROM \(quoted)") { try $0.int64(0) > 0 }
            let verb = seeded == true ? "INSERT OR REPLACE" : "INSERT"
            let fields = common.map(SQLiteConnection.identifier).joined(separator: ",")
            let bindings = Array(repeating: "?", count: common.count).joined(separator: ",")
            let insert = "\(verb) INTO \(quoted)(\(fields)) VALUES(\(bindings))"
            let sort = common.contains("node_id") ? " ORDER BY node_id ASC" : ""
            let select = "SELECT \(fields) FROM \(quoted)\(sort)"
            let counts = try transfer(select, from: db, insert: insert, into: target)
            summary.restored.append(.init(table, "IMPORTED", rows: counts.copied))
            if counts.invalid > 0 { summary.skipped.append(.init(table, "INVALID_ROWS", rows: counts.invalid)) }
            if counts.truncated { summary.undetermined.append(.init(table, "TABLE_SCAN_TRUNCATED", rows: counts.copied)) }
        }
    }

    struct Counts {
        var copied = 0
        var invalid = 0
        var truncated = false
    }

    /// Step the source separately from the writes. A corrupt source page ends this table,
    /// not the transaction, while a destination I/O failure must abort the entire preview.
    func transfer(_ select: String, from source: SQLiteConnection, insert: String,
                  into target: SQLiteConnection) throws -> Counts {
        var counts = Counts()
        let statement: OpaquePointer
        do { statement = try source.prepareUncached(select, []) }
        catch SQLiteStorageError.corrupt {
            counts.truncated = true
            return counts
        }
        defer { sqlite3_finalize(statement) }
        let cursor = SQLiteCursor(statement, columnCount: sqlite3_column_count(statement))
        var batch: [[SQLiteValue]] = []
        batch.reserveCapacity(256)
        var finished = false
        while !finished {
            try Task.checkCancellation()
            batch.removeAll(keepingCapacity: true)
            do {
                while batch.count < 256 {
                    let status = sqlite3_step(statement)
                    if status == SQLITE_DONE { finished = true; break }
                    guard status == SQLITE_ROW else { throw SQLiteConnection.failure(status) }
                    batch.append(try (0..<cursor.columnCount).map { try cursor.value($0) })
                }
            } catch SQLiteStorageError.corrupt {
                counts.truncated = true
                finished = true
            }
            if batch.isEmpty { break }
            try target.execute("SAVEPOINT sp_batch")
            do {
                for row in batch { try target.execute(insert, row) }
            } catch SQLiteStorageError.constraint, SQLiteStorageError.invalidValue {
                try target.execute("ROLLBACK TO sp_batch")
                try target.execute("RELEASE sp_batch")
                for row in batch {
                    try target.execute("SAVEPOINT sp_row")
                    do {
                        try target.execute(insert, row)
                        counts.copied += 1
                    } catch SQLiteStorageError.constraint, SQLiteStorageError.invalidValue {
                        try target.execute("ROLLBACK TO sp_row")
                        counts.invalid += 1
                    }
                    try target.execute("RELEASE sp_row")
                }
                continue
            }
            try target.execute("RELEASE sp_batch")
            counts.copied += batch.count
        }
        return counts
    }
}
