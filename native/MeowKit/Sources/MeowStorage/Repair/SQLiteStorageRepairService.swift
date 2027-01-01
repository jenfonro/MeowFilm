import Foundation
import MeowSQLite
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Only the maintenance shell owns a preview. All database work is confined to its staging directory.
public final class SQLiteStorageRepairService: Sendable {
    public init() {}

    private let companions = ["-wal", "-shm", "-journal"]

    private static let knownRootDirectories: Set<String> = [
        "storage-v1", "resources-v1", "tmp", "music", "cat"
    ]

    private static let knownStorageDirectories: Set<String> = [
        "repair-archive"
    ]

    private static let knownStorageFiles: Set<String> = [
        "meowfilm-data.sqlite3", "meowfilm-data.sqlite3-wal",
        "meowfilm-data.sqlite3-shm", "meowfilm-data.sqlite3-journal",
        "meowfilm-cache.sqlite3", "meowfilm-cache.sqlite3-wal",
        "meowfilm-cache.sqlite3-shm", "meowfilm-cache.sqlite3-journal"
    ]

    private static let knownResourceDirectories: Set<String> = [
        "artwork", "music-audio", "film-video"
    ]

    private static let knownMusicDirectories: Set<String> = ["sources"]
    private static let knownCatDirectories: Set<String> = ["sources", "volumes"]

    private static let protectedWhitelistDirectoryPaths: Set<String> = [
        "storage-v1", "storage-v1/repair-archive",
        "resources-v1", "resources-v1/artwork", "resources-v1/music-audio", "resources-v1/film-video",
        "tmp", "music", "music/sources", "cat", "cat/sources", "cat/volumes"
    ]

    private static let dataSafetyBoundaryTables: Set<String> = [
        "ios_music_feedback_outbox",
        "ios_music_sync_fences",
        "ios_music_sync_fence_members",
        "sync_outbox_events"
    ]

    /// Explicit extension allowlist aligned with `NativeMusicAudioCacheInspector.supportedContainers`
    /// without coupling `MeowStorage` to `MeowMusicPlatform`.
    private static let musicAudioExtensions: Set<String> = [
        "mp3", "flac", "m4a", "wav", "ogg", "audio"
    ]

    fileprivate enum ResourceNamespace: String, CaseIterable {
        case artwork = "artwork"
        case musicAudio = "music-audio"
        case filmVideo = "film-video"

        var relativeDirectory: String { "resources-v1/\(rawValue)" }

        var category: SQLiteStorageRepairCategory {
            switch self {
            case .artwork: return .common
            case .musicAudio: return .music
            case .filmVideo: return .film
            }
        }

        func isCommittedFilename(_ name: String) -> Bool {
            switch self {
            case .artwork:
                return SQLiteStorageRepairService.isLowercaseUUIDFilename(name, extensions: ["bin"])
            case .musicAudio:
                return SQLiteStorageRepairService.isLowercaseUUIDFilename(name, extensions: SQLiteStorageRepairService.musicAudioExtensions)
            case .filmVideo:
                return SQLiteStorageRepairService.isFilmVideoCommittedFilename(name)
            }
        }

        func isTransientFilename(_ name: String) -> Bool {
            switch self {
            case .artwork, .musicAudio:
                return SQLiteStorageRepairService.isLowercaseUUIDFilename(name, extensions: ["part"])
            case .filmVideo:
                return SQLiteStorageRepairService.isFilmVideoTransientFilename(name)
            }
        }
    }

    fileprivate enum PathEntryKind: Equatable {
        case absent
        case regularFile
        case directory
        case symlink
        case other
    }

    private func stageRoot(_ root: URL) -> URL {
        root.appendingPathComponent("tmp/storage-repair", isDirectory: true)
    }

    private func candidateURL(in stage: URL, role: SQLiteDatabaseRole) -> URL {
        stage.appendingPathComponent("candidate-\(role.rawValue).sqlite3", isDirectory: false)
    }

    private func sourceCopyURL(in stage: URL, role: SQLiteDatabaseRole) -> URL {
        stage.appendingPathComponent("source-\(role.rawValue).sqlite3", isDirectory: false)
    }

    public func preparePreview(dataRoot: URL, diagnosis: StorageStartupDiagnosis) throws -> SQLiteStorageRepairPreview {
        guard diagnosis.hasFault, dataRoot == diagnosis.dataRoot else { throw SQLiteStorageError.conflict }
        guard try lstatKind(at: dataRoot) == .directory else { throw SQLiteStorageError.invalidPath }

        let base = stageRoot(dataRoot)
        try removePathSafelyIfPresent(base)
        let id = UUID()
        let stage = base.appendingPathComponent(id.uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            var collector = PreviewCollector()
            var cleanupPlan = SQLiteStorageRepairCleanupPlan()

            let dataAction: String
            if diagnosis.dataErrorCode == nil {
                dataAction = "keep_healthy"
            } else {
                let original = dataRoot
                    .appendingPathComponent("storage-v1", isDirectory: true)
                    .appendingPathComponent(SQLiteDatabaseRole.data.fileName, isDirectory: false)
                let source = try copySource(original, role: .data, into: stage, collector: &collector)
                defer { source?.connection.close() }
                dataAction = source == nil ? "fresh_empty" : "restore_schema_known"
                try buildCandidate(
                    candidateURL(in: stage, role: .data),
                    role: .data,
                    dataRoot: dataRoot,
                    source: source,
                    collector: &collector,
                    cleanupPlan: &cleanupPlan
                )
            }

            let cacheAction: String
            if diagnosis.cacheErrorCode == nil {
                cacheAction = "keep_healthy"
            } else {
                let original = dataRoot
                    .appendingPathComponent("storage-v1", isDirectory: true)
                    .appendingPathComponent(SQLiteDatabaseRole.cache.fileName, isDirectory: false)
                let source = try copySource(original, role: .cache, into: stage, collector: &collector)
                defer { source?.connection.close() }
                cacheAction = source == nil ? "fresh_empty" : "restore_schema_known"
                try buildCandidate(
                    candidateURL(in: stage, role: .cache),
                    role: .cache,
                    dataRoot: dataRoot,
                    source: source,
                    collector: &collector,
                    cleanupPlan: &cleanupPlan
                )
                if source == nil {
                    try collectAllNonEmptyResourceDirectories(
                        dataRoot: dataRoot,
                        collector: &collector,
                        cleanupPlan: &cleanupPlan
                    )
                }
            }

            try scanUnknownFilesystemEntries(
                dataRoot: dataRoot,
                cacheAction: cacheAction,
                collector: &collector,
                cleanupPlan: &cleanupPlan
            )

            let categories = collector.buildCategorySummaries()
            let total = categories.reduce(0) { $0 + $1.count }
            return SQLiteStorageRepairPreview(
                repairID: id,
                dataAction: dataAction,
                cacheAction: cacheAction,
                archiveHint: dataAction == "keep_healthy" ? nil : "storage-v1/repair-archive",
                categories: categories,
                unrecognizedCount: total,
                diagnosis: diagnosis,
                cleanupPlan: cleanupPlan
            )
        } catch {
            try? removePathSafelyIfPresent(stage)
            throw error
        }
    }

    public func cancelPreview(dataRoot: URL, repairID: UUID) throws {
        try removePathSafelyIfPresent(stageRoot(dataRoot).appendingPathComponent(repairID.uuidString, isDirectory: true))
    }

    @discardableResult
    public func commitPreparedRepair(
        dataRoot: URL,
        diagnosis: StorageStartupDiagnosis,
        preview: SQLiteStorageRepairPreview
    ) async throws -> SQLiteStorageRepairReport {
        let stage = stageRoot(dataRoot).appendingPathComponent(preview.repairID.uuidString, isDirectory: true)
        guard diagnosis == preview.diagnosis,
              diagnosis.dataRoot == dataRoot,
              try lstatKind(at: stage) == .directory else {
            throw SQLiteStorageError.conflict
        }
        let store = dataRoot.appendingPathComponent("storage-v1", isDirectory: true)
        let dataCandidate = candidateURL(in: stage, role: .data)
        let cacheCandidate = candidateURL(in: stage, role: .cache)

        // Step 1: Verify candidates completely before mutating any live file.
        do {
            if preview.dataAction != "keep_healthy" {
                try verifyCandidate(dataCandidate, role: .data)
            }
            if preview.cacheAction != "keep_healthy" {
                try verifyCandidate(cacheCandidate, role: .cache)
            }
        } catch {
            try? removePathSafelyIfPresent(stage)
            throw error
        }

        // Steps 2-4: Install databases with rollback boundaries, then clean resources & unknown paths.
        do {
            if preview.dataAction != "keep_healthy" || preview.cacheAction != "keep_healthy" {
                try ensureLiveDirectory(store)
            }
            if preview.dataAction != "keep_healthy" {
                try installDataDatabase(dataCandidate, in: store, id: preview.repairID)
            }
            if preview.cacheAction != "keep_healthy" {
                try installCacheDatabase(cacheCandidate, in: store, stage: stage)
            }
            try applyCleanupPlan(preview.cleanupPlan, dataRoot: dataRoot)
        } catch {
            try? removePathSafelyIfPresent(stage)
            throw error
        }

        try removePathSafelyIfPresent(stage)
        return SQLiteStorageRepairReport(
            repairID: preview.repairID,
            dataAction: preview.dataAction,
            cacheAction: preview.cacheAction,
            unrecognizedCount: preview.unrecognizedCount
        )
    }
}

// MARK: - Installation & Filesystem Cleanup

private extension SQLiteStorageRepairService {
    func ensureLiveDirectory(_ url: URL) throws {
        switch try lstatKind(at: url) {
        case .directory:
            return
        case .absent:
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        case .regularFile, .symlink, .other:
            try unlinkNonDirectory(at: url)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    func installDataDatabase(_ candidate: URL, in store: URL, id: UUID) throws {
        let fm = FileManager.default
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
        let archiveRoot = store.appendingPathComponent("repair-archive", isDirectory: true)
        try ensureLiveDirectory(archiveRoot)
        let archive = archiveRoot.appendingPathComponent("\(stamp)-\(id.uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        let name = SQLiteDatabaseRole.data.fileName
        var moved: [String] = []
        do {
            for suffix in [""] + companions {
                let original = store.appendingPathComponent(name + suffix, isDirectory: false)
                switch try lstatKind(at: original) {
                case .absent:
                    continue
                case .regularFile:
                    try fm.moveItem(at: original, to: archive.appendingPathComponent(name + suffix, isDirectory: false))
                    moved.append(name + suffix)
                case .symlink, .other:
                    try unlinkNonDirectory(at: original)
                case .directory:
                    try removeDirectoryRecursivelyNoFollow(at: original)
                }
            }
            try fm.moveItem(at: candidate, to: store.appendingPathComponent(name, isDirectory: false))
        } catch {
            for file in moved.reversed() {
                try? fm.moveItem(
                    at: archive.appendingPathComponent(file, isDirectory: false),
                    to: store.appendingPathComponent(file, isDirectory: false)
                )
            }
            throw error
        }
    }

    func installCacheDatabase(_ candidate: URL, in store: URL, stage: URL) throws {
        let fm = FileManager.default
        let backup = stage.appendingPathComponent("old-cache-backup", isDirectory: true)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        let name = SQLiteDatabaseRole.cache.fileName
        var moved: [String] = []
        do {
            for suffix in [""] + companions {
                let original = store.appendingPathComponent(name + suffix, isDirectory: false)
                switch try lstatKind(at: original) {
                case .absent:
                    continue
                case .regularFile:
                    try fm.moveItem(at: original, to: backup.appendingPathComponent(name + suffix, isDirectory: false))
                    moved.append(name + suffix)
                case .symlink, .other:
                    try unlinkNonDirectory(at: original)
                case .directory:
                    try removeDirectoryRecursivelyNoFollow(at: original)
                }
            }
            try fm.moveItem(at: candidate, to: store.appendingPathComponent(name, isDirectory: false))
        } catch {
            for file in moved.reversed() {
                try? fm.moveItem(
                    at: backup.appendingPathComponent(file, isDirectory: false),
                    to: store.appendingPathComponent(file, isDirectory: false)
                )
            }
            throw error
        }
    }

    func applyCleanupPlan(_ plan: SQLiteStorageRepairCleanupPlan, dataRoot: URL) throws {
        let allowedOrphanDirs = Set(ResourceNamespace.allCases.map(\.relativeDirectory))
        for relative in plan.orphanResourceDirectories {
            guard allowedOrphanDirs.contains(relative) else { throw SQLiteStorageError.invalidPath }
            let dirURL = try resolveSafeChildURL(dataRoot: dataRoot, relativePath: relative)
            guard try lstatKind(at: dirURL) == .directory else { continue }
            let entries = try FileManager.default.contentsOfDirectory(atPath: dirURL.path)
            for entry in entries {
                let childURL = dirURL.appendingPathComponent(entry, isDirectory: false)
                try removePathSafelyIfPresent(childURL)
            }
            #if os(iOS)
            Self.excludeFromBackup(dirURL)
            #endif
        }

        for relative in plan.orphanResourceFiles + plan.transientCleanupPaths {
            let targetURL = try resolveSafeChildURL(dataRoot: dataRoot, relativePath: relative)
            guard !Self.protectedWhitelistDirectoryPaths.contains(relative) else {
                throw SQLiteStorageError.invalidPath
            }
            try removePathSafelyIfPresent(targetURL)
        }

        for relative in plan.unknownCleanupPaths {
            let targetURL = try resolveSafeChildURL(dataRoot: dataRoot, relativePath: relative)
            let kind = try lstatKind(at: targetURL)
            if Self.protectedWhitelistDirectoryPaths.contains(relative) {
                // Only remove when the whitelisted slot was corrupted into a non-directory entry (file/symlink).
                switch kind {
                case .absent, .directory:
                    continue
                case .regularFile, .symlink, .other:
                    try unlinkNonDirectory(at: targetURL)
                }
            } else if relative.hasPrefix("storage-v1/"),
                      Self.knownStorageFiles.contains(String(relative.dropFirst("storage-v1/".count))),
                      kind == .regularFile {
                // Never delete a valid regular database file installed at a known storage-v1 slot.
                continue
            } else {
                try removePathSafelyIfPresent(targetURL)
            }
        }
    }

    func resolveSafeChildURL(dataRoot: URL, relativePath: String) throws -> URL {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.utf8.contains(0) else {
            throw SQLiteStorageError.invalidPath
        }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty else { throw SQLiteStorageError.invalidPath }
        for component in components {
            if component.isEmpty || component == "." || component == ".." {
                throw SQLiteStorageError.invalidPath
            }
        }
        var current = dataRoot
        for component in components {
            current.appendPathComponent(String(component), isDirectory: false)
        }
        let rootPath = dataRoot.standardizedFileURL.path
        let childPath = current.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard childPath.hasPrefix(prefix) else { throw SQLiteStorageError.invalidPath }
        return current
    }

    func lstatKind(at url: URL) throws -> PathEntryKind {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT || errno == ENOTDIR { return .absent }
            throw SQLiteStorageError.io
        }
        switch info.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFLNK): return .symlink
        case mode_t(S_IFDIR): return .directory
        case mode_t(S_IFREG): return .regularFile
        default: return .other
        }
    }

    func unlinkNonDirectory(at url: URL) throws {
        if unlink(url.path) != 0 && errno != ENOENT {
            throw SQLiteStorageError.io
        }
    }

    func removeDirectoryRecursivelyNoFollow(at url: URL) throws {
        let entries = try FileManager.default.contentsOfDirectory(atPath: url.path)
        for entry in entries {
            let child = url.appendingPathComponent(entry, isDirectory: false)
            switch try lstatKind(at: child) {
            case .absent:
                continue
            case .directory:
                try removeDirectoryRecursivelyNoFollow(at: child)
            case .regularFile, .symlink, .other:
                try unlinkNonDirectory(at: child)
            }
        }
        if rmdir(url.path) != 0 && errno != ENOENT {
            throw SQLiteStorageError.io
        }
    }

    func removePathSafelyIfPresent(_ url: URL) throws {
        switch try lstatKind(at: url) {
        case .absent:
            return
        case .directory:
            try removeDirectoryRecursivelyNoFollow(at: url)
        case .regularFile, .symlink, .other:
            try unlinkNonDirectory(at: url)
        }
    }

    #if os(iOS)
    static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }
    #endif
}

// MARK: - Staging Database Build & Verification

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

    func copySource(
        _ original: URL,
        role: SQLiteDatabaseRole,
        into stage: URL,
        collector: inout PreviewCollector
    ) throws -> Source? {
        let target = "storage-v1/\(role.fileName)"
        let scope = role.rawValue
        guard try lstatKind(at: original) == .regularFile,
              let size = try original.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0 else {
            collector.add(scope: scope, kind: .sourceUnreadable, target: target, category: .common)
            return nil
        }
        let copy = sourceCopyURL(in: stage, role: role)
        try FileManager.default.copyItem(at: original, to: copy)
        let wal = URL(fileURLWithPath: original.path + "-wal")
        if try lstatKind(at: wal) == .regularFile {
            switch try SQLiteDatabase.walStatus(at: wal) {
            case .valid:
                let copiedWAL = URL(fileURLWithPath: copy.path + "-wal")
                try FileManager.default.copyItem(at: wal, to: copiedWAL)
                do { return try Source(copy) }
                catch {
                    try removePathSafelyIfPresent(copiedWAL)
                    try removePathSafelyIfPresent(URL(fileURLWithPath: copy.path + "-shm"))
                    collector.add(scope: scope, kind: .walUnreadable, target: target, category: .common)
                }
            case .invalid:
                collector.add(scope: scope, kind: .walUnreadable, target: target, category: .common)
            case .absentOrEmpty:
                break
            }
        }
        do { return try Source(copy) }
        catch {
            collector.add(scope: scope, kind: .sourceUnreadable, target: target, category: .common)
            return nil
        }
    }

    func buildCandidate(
        _ url: URL,
        role: SQLiteDatabaseRole,
        dataRoot: URL,
        source: Source?,
        collector: inout PreviewCollector,
        cleanupPlan: inout SQLiteStorageRepairCleanupPlan
    ) throws {
        let definition = try SQLiteSchema.load(role: role)
        let handle = try Handle(url, readOnly: false)
        defer { handle.close() }
        let db = handle.db
        try db.scan("PRAGMA foreign_keys=ON") { _ in }
        try db.scan("PRAGMA auto_vacuum=INCREMENTAL") { _ in }
        guard try db.queryOne("PRAGMA journal_mode=WAL", map: { try $0.text(0) }) == "wal" else {
            throw SQLiteStorageError.io
        }
        try db.scan("PRAGMA synchronous=\(role.synchronousSQL)") { _ in }
        try db.scan("PRAGMA temp_store=MEMORY") { _ in }
        try db.scan("PRAGMA cache_size=-16384") { _ in }

        try SQLiteDatabase.transaction(db) { target in
            try SQLiteSchema.install(definition, in: target)
            var lostIndexTables: Set<String> = []
            if let source {
                lostIndexTables = try importTables(source, into: target, role: role, collector: &collector)
            }
            if role == .data {
                try target.execute("UPDATE ios_music_sync_selections SET overwrite_favorites_digest=NULL, overwrite_playlists_digest=NULL, approved_confirmation_token=NULL")
                try target.execute("UPDATE ios_music_sync_state SET phase='idle', confirmation_token=NULL, confirmation_code=NULL, confirmation_count=NULL, confirmation_platform=NULL, confirmation_account_id=NULL, confirmation_account_scope=NULL")
            } else if role == .cache, source != nil {
                try reconcileCacheResources(
                    candidateDB: target,
                    dataRoot: dataRoot,
                    lostIndexTables: lostIndexTables,
                    collector: &collector,
                    cleanupPlan: &cleanupPlan
                )
            }
            try check(target, full: true)
        }
        guard try db.queryOne("PRAGMA wal_checkpoint(TRUNCATE)", map: { try $0.integer(0) }) == 0,
              try db.queryOne("PRAGMA journal_mode=DELETE", map: { try $0.text(0) }) == "delete" else {
            throw SQLiteStorageError.io
        }
    }

    func verifyCandidate(_ url: URL, role: SQLiteDatabaseRole) throws {
        guard try lstatKind(at: url) == .regularFile else {
            throw SQLiteStorageError.corrupt
        }
        for suffix in companions {
            if try lstatKind(at: URL(fileURLWithPath: url.path + suffix)) != .absent {
                throw SQLiteStorageError.corrupt
            }
        }
        let handle = try Handle(url, readOnly: true)
        defer { handle.close() }
        let db = handle.db
        guard try db.queryOne("PRAGMA application_id", map: { try $0.integer(0) }) == role.applicationID,
              try db.queryOne("PRAGMA user_version", map: { try $0.integer(0) }) == SQLiteSchema.version else {
            throw SQLiteStorageError.invalidSchema
        }
        try SQLiteSchema.verifyStructure(of: db, against: SQLiteSchema.load(role: role))
        try check(db, full: false)
    }

    func check(_ db: SQLiteConnection, full: Bool) throws {
        let sql = full ? "PRAGMA integrity_check" : "PRAGMA quick_check"
        guard try db.queryOne(sql, map: { try $0.text(0) }) == "ok" else { throw SQLiteStorageError.corrupt }
        try db.scan("PRAGMA foreign_key_check") { _ in throw SQLiteStorageError.corrupt }
    }
}

// MARK: - Table Import & Resource Reconciliation

private extension SQLiteStorageRepairService {
    struct PreviewCollector {
        private var seenIDs: Set<String> = []
        private var items: [SQLiteStorageRepairUnrecognizedItem] = []

        mutating func add(
            scope: String,
            kind: SQLiteStorageRepairItemKind,
            target: String,
            category: SQLiteStorageRepairCategory,
            affectedCount: Int? = nil
        ) {
            let item = SQLiteStorageRepairUnrecognizedItem(
                scope: scope,
                kind: kind,
                target: target,
                category: category,
                affectedCount: affectedCount
            )
            if seenIDs.insert(item.id).inserted {
                items.append(item)
            }
        }

        mutating func recordSkippedTable(
            _ table: String,
            scope: String,
            kind: SQLiteStorageRepairItemKind,
            in source: SQLiteConnection
        ) {
            let category = SQLiteStorageRepairClassifier.classifyTable(table)
            let sql = "SELECT count(*) FROM \(SQLiteConnection.identifier(table))"
            if let count = try? source.queryOne(sql, map: { try $0.integer(0) }) {
                add(scope: scope, kind: kind, target: table, category: category, affectedCount: count)
            } else {
                add(scope: scope, kind: kind, target: table, category: category, affectedCount: nil)
                add(scope: scope, kind: .tableScanTruncated, target: table, category: category, affectedCount: nil)
            }
        }

        func buildCategorySummaries() -> [SQLiteStorageRepairCategorySummary] {
            var grouped: [SQLiteStorageRepairCategory: [SQLiteStorageRepairUnrecognizedItem]] = [:]
            for item in items {
                grouped[item.category, default: []].append(item)
            }
            return SQLiteStorageRepairCategory.allCases.compactMap { category in
                guard let group = grouped[category], !group.isEmpty else { return nil }
                let sorted = group.sorted { lhs, rhs in
                    if lhs.scope != rhs.scope { return lhs.scope < rhs.scope }
                    if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
                    return lhs.target < rhs.target
                }
                return SQLiteStorageRepairCategorySummary(category: category, items: sorted)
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

    func importTables(
        _ source: Source,
        into target: SQLiteConnection,
        role: SQLiteDatabaseRole,
        collector: inout PreviewCollector
    ) throws -> Set<String> {
        let order = try tableOrder(target)
        let db = source.connection.db
        let scope = role.rawValue
        let known = Set(order)
        let available = Set(source.tables)
        var lostIndexTables: Set<String> = []

        for table in source.tables where !known.contains(table) {
            collector.recordSkippedTable(table, scope: scope, kind: .unrecognizedTable, in: db)
        }

        let resourceIndexTables: Set<String> = [
            "cached_images",
            "ios_music_audio_files",
            "film_video_cache_entities",
            "film_video_episode_entities",
            "film_video_cache_blocks"
        ]

        for table in order where table != "storage_identity" {
            guard available.contains(table) else {
                if role == .cache && resourceIndexTables.contains(table) {
                    lostIndexTables.insert(table)
                }
                continue
            }
            try Task.checkCancellation()
            if role == .data && Self.dataSafetyBoundaryTables.contains(table) {
                continue
            }
            let quoted = SQLiteConnection.identifier(table)
            let info = "PRAGMA table_info(\(quoted))"
            let columns = try target.query(info) { row in
                Column(name: try row.text(1), required: try row.bool(3) && row.isNull(4))
            }
            let sourceNames: Set<String>
            do { sourceNames = Set(try db.query(info) { try $0.text(1) }) }
            catch SQLiteStorageError.corrupt {
                lostIndexTables.insert(table)
                collector.add(
                    scope: scope,
                    kind: .tableScanTruncated,
                    target: table,
                    category: SQLiteStorageRepairClassifier.classifyTable(table)
                )
                continue
            }
            let names = columns.map(\.name)
            for unknown in sourceNames.subtracting(names).sorted() {
                collector.add(
                    scope: scope,
                    kind: .unrecognizedColumn,
                    target: "\(table).\(unknown)",
                    category: SQLiteStorageRepairClassifier.classifyColumn(table: table, column: unknown)
                )
            }
            let common = names.filter(sourceNames.contains)
            if common.isEmpty || columns.contains(where: { $0.required && !sourceNames.contains($0.name) }) {
                lostIndexTables.insert(table)
                collector.recordSkippedTable(table, scope: scope, kind: .missingRequiredColumn, in: db)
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
            let tableCategory = SQLiteStorageRepairClassifier.classifyTable(table)
            if counts.invalid > 0 {
                collector.add(
                    scope: scope,
                    kind: .invalidRows,
                    target: table,
                    category: tableCategory,
                    affectedCount: counts.invalid
                )
            }
            if counts.truncated {
                if counts.copied == 0 {
                    lostIndexTables.insert(table)
                }
                collector.add(
                    scope: scope,
                    kind: .tableScanTruncated,
                    target: table,
                    category: tableCategory,
                    affectedCount: counts.copied > 0 ? counts.copied : nil
                )
            }
        }
        return lostIndexTables
    }

    struct Counts {
        var copied = 0
        var invalid = 0
        var truncated = false
    }

    /// Step the source separately from the writes. A corrupt source page ends this table,
    /// not the transaction, while a destination I/O failure must abort the entire preview.
    func transfer(
        _ select: String,
        from source: SQLiteConnection,
        insert: String,
        into target: SQLiteConnection
    ) throws -> Counts {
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

    func collectAllNonEmptyResourceDirectories(
        dataRoot: URL,
        collector: inout PreviewCollector,
        cleanupPlan: inout SQLiteStorageRepairCleanupPlan
    ) throws {
        let resourcesURL = dataRoot.appendingPathComponent("resources-v1", isDirectory: true)
        guard try lstatKind(at: resourcesURL) == .directory else { return }
        for ns in ResourceNamespace.allCases {
            let dirURL = resourcesURL.appendingPathComponent(ns.rawValue, isDirectory: true)
            guard try lstatKind(at: dirURL) == .directory else { continue }
            let entries = try FileManager.default.contentsOfDirectory(atPath: dirURL.path)
            guard !entries.isEmpty else { continue }
            cleanupPlan.orphanResourceDirectories.append(ns.relativeDirectory)
            collector.add(
                scope: "filesystem",
                kind: .orphanResourceDirectory,
                target: ns.relativeDirectory,
                category: ns.category,
                affectedCount: entries.count
            )
        }
    }

    func reconcileCacheResources(
        candidateDB: SQLiteConnection,
        dataRoot: URL,
        lostIndexTables: Set<String>,
        collector: inout PreviewCollector,
        cleanupPlan: inout SQLiteStorageRepairCleanupPlan
    ) throws {
        let resourcesURL = dataRoot.appendingPathComponent("resources-v1", isDirectory: true)
        let resourcesIsDir = try lstatKind(at: resourcesURL) == .directory

        for ns in ResourceNamespace.allCases {
            let nsURL = resourcesURL.appendingPathComponent(ns.rawValue, isDirectory: true)
            let nsIsDir: Bool
            if resourcesIsDir {
                nsIsDir = try lstatKind(at: nsURL) == .directory
            } else {
                nsIsDir = false
            }

            let isLost: Bool
            switch ns {
            case .artwork:
                isLost = lostIndexTables.contains("cached_images")
            case .musicAudio:
                isLost = lostIndexTables.contains("ios_music_audio_files")
            case .filmVideo:
                isLost = lostIndexTables.contains("film_video_cache_entities")
                    || lostIndexTables.contains("film_video_episode_entities")
                    || lostIndexTables.contains("film_video_cache_blocks")
            }

            if isLost {
                if ns == .filmVideo {
                    try candidateDB.execute("DELETE FROM film_video_route_entities")
                    try candidateDB.execute("DELETE FROM film_video_cache_blocks")
                    try candidateDB.execute("DELETE FROM film_video_episode_entities")
                    try candidateDB.execute("DELETE FROM film_video_cache_entities")
                }
                if nsIsDir {
                    let entries = try FileManager.default.contentsOfDirectory(atPath: nsURL.path)
                    if !entries.isEmpty {
                        cleanupPlan.orphanResourceDirectories.append(ns.relativeDirectory)
                        collector.add(
                            scope: "filesystem",
                            kind: .orphanResourceDirectory,
                            target: ns.relativeDirectory,
                            category: ns.category,
                            affectedCount: entries.count
                        )
                    }
                }
                continue
            }

            var referencedDiskNames: Set<String> = []
            switch ns {
            case .artwork:
                let rows = try candidateDB.query("SELECT resource_key, filename FROM cached_images") { row in
                    (try row.text(0), try row.text(1))
                }
                for (key, filename) in rows {
                    let valid: Bool
                    if nsIsDir && ns.isCommittedFilename(filename) {
                        valid = try lstatKind(at: nsURL.appendingPathComponent(filename, isDirectory: false)) == .regularFile
                    } else {
                        valid = false
                    }
                    if valid {
                        referencedDiskNames.insert(filename)
                    } else {
                        try candidateDB.execute("DELETE FROM cached_images WHERE resource_key = ?", [.text(key)])
                    }
                }

            case .musicAudio:
                let rows = try candidateDB.query("SELECT cache_key, file FROM ios_music_audio_files") { row in
                    (try row.text(0), try row.text(1))
                }
                for (key, file) in rows {
                    let valid: Bool
                    if nsIsDir && ns.isCommittedFilename(file) {
                        valid = try lstatKind(at: nsURL.appendingPathComponent(file, isDirectory: false)) == .regularFile
                    } else {
                        valid = false
                    }
                    if valid {
                        referencedDiskNames.insert(file)
                    } else {
                        try candidateDB.execute("DELETE FROM ios_music_audio_files WHERE cache_key = ?", [.text(key)])
                    }
                }

            case .filmVideo:
                let rows = try candidateDB.query("SELECT entity_id, block_index, filename FROM film_video_cache_blocks") { row in
                    (try row.text(0), try row.int64(1), try row.text(2))
                }
                for (entityID, blockIndex, filename) in rows {
                    let valid: Bool
                    if nsIsDir && ns.isCommittedFilename(filename) {
                        valid = try lstatKind(at: nsURL.appendingPathComponent(filename, isDirectory: false)) == .regularFile
                    } else {
                        valid = false
                    }
                    if valid {
                        referencedDiskNames.insert(filename)
                    } else {
                        try candidateDB.execute(
                            "DELETE FROM film_video_cache_blocks WHERE entity_id = ? AND block_index = ?",
                            [.text(entityID), .integer(blockIndex)]
                        )
                    }
                }
                try candidateDB.execute("""
                    UPDATE film_video_cache_entities
                    SET stored_bytes = COALESCE(
                        (SELECT SUM(byte_length) FROM film_video_cache_blocks
                         WHERE film_video_cache_blocks.entity_id = film_video_cache_entities.entity_id),
                        0
                    )
                    """)
                try candidateDB.execute("""
                    DELETE FROM film_video_cache_entities
                    WHERE NOT EXISTS (
                        SELECT 1 FROM film_video_cache_blocks b
                        WHERE b.entity_id = film_video_cache_entities.entity_id
                    )
                    """)
            }

            guard nsIsDir else { continue }
            let diskNames = try FileManager.default.contentsOfDirectory(atPath: nsURL.path).sorted()
            for name in diskNames {
                let relative = "\(ns.relativeDirectory)/\(name)"
                let kind = try lstatKind(at: nsURL.appendingPathComponent(name, isDirectory: false))
                switch kind {
                case .regularFile:
                    if referencedDiskNames.contains(name) {
                        continue
                    } else if ns.isTransientFilename(name) {
                        cleanupPlan.transientCleanupPaths.append(relative)
                    } else if ns.isCommittedFilename(name) {
                        cleanupPlan.orphanResourceFiles.append(relative)
                    } else {
                        cleanupPlan.unknownCleanupPaths.append(relative)
                        collector.add(scope: "filesystem", kind: .unknownFile, target: relative, category: ns.category)
                    }
                case .directory:
                    cleanupPlan.unknownCleanupPaths.append(relative)
                    collector.add(scope: "filesystem", kind: .unknownDirectory, target: relative, category: ns.category)
                case .symlink, .other:
                    cleanupPlan.unknownCleanupPaths.append(relative)
                    collector.add(scope: "filesystem", kind: .unknownFile, target: relative, category: ns.category)
                case .absent:
                    continue
                }
            }
        }
    }

    func scanUnknownFilesystemEntries(
        dataRoot: URL,
        cacheAction: String,
        collector: inout PreviewCollector,
        cleanupPlan: inout SQLiteStorageRepairCleanupPlan
    ) throws {
        let fm = FileManager.default

        func recordUnknown(_ relative: String, kind: PathEntryKind, categoryOverride: SQLiteStorageRepairCategory? = nil) {
            let itemKind: SQLiteStorageRepairItemKind = (kind == .directory) ? .unknownDirectory : .unknownFile
            cleanupPlan.unknownCleanupPaths.append(relative)
            collector.add(
                scope: "filesystem",
                kind: itemKind,
                target: relative,
                category: categoryOverride ?? SQLiteStorageRepairClassifier.classifyPath(relative)
            )
        }

        // 1. <dataRoot>/
        for name in try fm.contentsOfDirectory(atPath: dataRoot.path).sorted() {
            let child = dataRoot.appendingPathComponent(name, isDirectory: false)
            let kind = try lstatKind(at: child)
            if kind == .absent { continue }
            if Self.knownRootDirectories.contains(name) && kind == .directory { continue }
            recordUnknown(name, kind: kind)
        }

        // 2. <dataRoot>/storage-v1/
        let storageURL = dataRoot.appendingPathComponent("storage-v1", isDirectory: true)
        if try lstatKind(at: storageURL) == .directory {
            for name in try fm.contentsOfDirectory(atPath: storageURL.path).sorted() {
                let child = storageURL.appendingPathComponent(name, isDirectory: false)
                let kind = try lstatKind(at: child)
                if kind == .absent { continue }
                if Self.knownStorageDirectories.contains(name) && kind == .directory { continue }
                if Self.knownStorageFiles.contains(name) && kind == .regularFile { continue }
                recordUnknown("storage-v1/\(name)", kind: kind)
            }
        }

        // 3. <dataRoot>/resources-v1/
        let resourcesURL = dataRoot.appendingPathComponent("resources-v1", isDirectory: true)
        if try lstatKind(at: resourcesURL) == .directory {
            for name in try fm.contentsOfDirectory(atPath: resourcesURL.path).sorted() {
                let child = resourcesURL.appendingPathComponent(name, isDirectory: false)
                let kind = try lstatKind(at: child)
                if kind == .absent { continue }
                if Self.knownResourceDirectories.contains(name) && kind == .directory { continue }
                recordUnknown("resources-v1/\(name)", kind: kind)
            }

            if cacheAction == "keep_healthy" {
                for ns in ResourceNamespace.allCases {
                    let nsURL = resourcesURL.appendingPathComponent(ns.rawValue, isDirectory: true)
                    guard try lstatKind(at: nsURL) == .directory else { continue }
                    for name in try fm.contentsOfDirectory(atPath: nsURL.path).sorted() {
                        let child = nsURL.appendingPathComponent(name, isDirectory: false)
                        let kind = try lstatKind(at: child)
                        if kind == .absent { continue }
                        if kind == .regularFile && (ns.isCommittedFilename(name) || ns.isTransientFilename(name)) {
                            continue
                        }
                        recordUnknown("\(ns.relativeDirectory)/\(name)", kind: kind, categoryOverride: ns.category)
                    }
                }
            }
        }

        // 4. <dataRoot>/music/
        let musicURL = dataRoot.appendingPathComponent("music", isDirectory: true)
        if try lstatKind(at: musicURL) == .directory {
            for name in try fm.contentsOfDirectory(atPath: musicURL.path).sorted() {
                let child = musicURL.appendingPathComponent(name, isDirectory: false)
                let kind = try lstatKind(at: child)
                if kind == .absent { continue }
                if Self.knownMusicDirectories.contains(name) && kind == .directory { continue }
                recordUnknown("music/\(name)", kind: kind, categoryOverride: .music)
            }
        }

        // 5. <dataRoot>/cat/
        let catURL = dataRoot.appendingPathComponent("cat", isDirectory: true)
        if try lstatKind(at: catURL) == .directory {
            for name in try fm.contentsOfDirectory(atPath: catURL.path).sorted() {
                let child = catURL.appendingPathComponent(name, isDirectory: false)
                let kind = try lstatKind(at: child)
                if kind == .absent { continue }
                if Self.knownCatDirectories.contains(name) && kind == .directory { continue }
                recordUnknown("cat/\(name)", kind: kind, categoryOverride: .film)
            }
        }
    }

    // MARK: - Filename Format Validators

    static func isLowercaseUUIDFilename(_ name: String, extensions: Set<String>) -> Bool {
        guard !name.contains("/"), !name.contains("\\") else { return false }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2,
              extensions.contains(String(parts[1])),
              let id = UUID(uuidString: String(parts[0])) else {
            return false
        }
        return id.uuidString.lowercased() == parts[0]
    }

    static func isFilmVideoCommittedFilename(_ name: String) -> Bool {
        guard !name.contains("/"), !name.contains("\\"), name.hasSuffix(".block") else { return false }
        let stem = name.dropLast(".block".count)
        let parts = stem.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let hash = parts[0]
        let indexStr = parts[1]
        guard hash.utf8.count == 64,
              hash.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }),
              !indexStr.isEmpty,
              indexStr.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              Int64(indexStr) != nil else {
            return false
        }
        return true
    }

    /// Matches `.<UUID>.tmp` (accepting both uppercase and lowercase UUIDs as written by `FilmVideoDiskCache`).
    static func isFilmVideoTransientFilename(_ name: String) -> Bool {
        guard !name.contains("/"), !name.contains("\\"),
              name.hasPrefix("."), name.hasSuffix(".tmp") else {
            return false
        }
        let middle = name.dropFirst(1).dropLast(".tmp".count)
        guard middle.utf8.count == 36, UUID(uuidString: String(middle)) != nil else {
            return false
        }
        return true
    }
}
