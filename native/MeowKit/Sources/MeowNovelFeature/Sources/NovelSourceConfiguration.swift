import Foundation
import MeowContracts
import MeowJSON
import CryptoKit
import MeowStorage
import MeowRuntime

public struct ExportedNovelSourceItem: Sendable, Equatable {
    public let installationId: String
    public let revision: Int
    public let name: String
    public let sourceUrl: String
    public let group: String
    public let order: Double
    public let enabled: Bool
    public let enabledExplore: Bool
    public let enabledSearch: Bool?
    public let protocolName: String
    public let definition: String
    public init(installationId: String, revision: Int, name: String, sourceUrl: String, group: String,
                order: Double, enabled: Bool, enabledExplore: Bool, enabledSearch: Bool? = nil, protocolName: String, definition: String) {
        self.installationId = installationId; self.revision = revision; self.name = name; self.sourceUrl = sourceUrl
        self.group = group; self.order = order; self.enabled = enabled; self.enabledExplore = enabledExplore; self.enabledSearch = enabledSearch
        self.protocolName = protocolName; self.definition = definition
    }
}

/// Native configuration owns metadata. Definition trees retain the imported rules verbatim.
public actor NovelSourceConfiguration {
    private let database: SQLiteDatabase
    private let notifySettingsChanged: @Sendable (RuntimeSettingsChange) async -> Void
    public init(database: SQLiteDatabase, notifySettingsChanged: @escaping @Sendable (RuntimeSettingsChange) async -> Void) {
        self.database = database; self.notifySettingsChanged = notifySettingsChanged
    }
    public func list() async throws -> [NovelSource] {
        try await database.snapshot { try Self.list($0) }
    }
    /// Capability hints are decoded only when a consumer needs them; corrupt trees affect one source.
    public func resolvedSources() async throws -> [NovelSource] {
        try await database.snapshot { db in
            let sources = try Self.list(db)
            guard !sources.isEmpty else { return [] }
            let (roots, allValues) = try Self.allHintValues(db)
            return sources.map { source in
                guard roots[source.id] == "object" else {
                    var corrupt = source
                    corrupt.errorCode = "CORRUPT_STORAGE"
                    return corrupt
                }
                return Self.hints(source, values: allValues[source.id] ?? [:])
            }
        }
    }
    public func definition(_ source: NovelSource, includeCustomOrder: Bool = false) async throws -> (source: NovelSource, definition: String) {
        try await database.snapshot { db in
            guard let row = try Self.findOne(source.id, db), row.revision == source.revision else {
                throw SQLiteStorageError.conflict
            }
            return (row, try Self.definition(row, db, includeCustomOrder: includeCustomOrder))
        }
    }
    public func exportAllDefinitions() async throws -> [ExportedNovelSourceItem] {
        try await database.snapshot { db in
            try Self.list(db).map { Self.exported($0, definition: try Self.definition($0, db, includeCustomOrder: true)) }
        }
    }
    public func replaceAllDefinitions(_ items: [ExportedNovelSourceItem]) async throws {
        var normalized: [ExportedNovelSourceItem] = []
        var identities = Set<String>()
        var sourceUrls = Set<String>()
        for item in items {
            let parsed = try Self.parse(item.definition, old: nil, order: item.order)
            guard item.order.isFinite, item.order > -1e308, item.order < 1e308,
                  item.revision > 0 else { throw NovelError.invalidInput("书源数据无效") }
            let proto = item.protocolName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard proto.isEmpty || proto == parsed.protocolName else { throw NovelError.invalidInput("书源数据无效") }
            let rawURL = item.sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = rawURL.isEmpty ? parsed.sourceUrl : rawURL
            guard !url.isEmpty else { throw NovelError.invalidInput("书源地址无效") }
            guard sourceUrls.insert(url).inserted else { throw NovelError.invalidInput("书源地址重复") }
            let rawID = item.installationId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawID.isEmpty { guard identities.insert(rawID).inserted else { throw NovelError.invalidInput("书源 ID 重复") } }
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.append(.init(installationId: rawID, revision: item.revision,
                name: name.isEmpty ? parsed.name : name, sourceUrl: url, group: item.group,
                order: item.order, enabled: item.enabled, enabledExplore: item.enabledExplore, enabledSearch: item.enabledSearch ?? parsed.enabledSearch,
                protocolName: parsed.protocolName, definition: parsed.definition))
        }
        let definitions = normalized
        let changed = try await database.transaction { db in
            let expectedRevision = try db.ownerRevision(Self.owner)
            try db.commitOwnerRevision(Self.owner, expectedRevision: expectedRevision)
            let prior = try Self.list(db)
            let priorByID = Dictionary(uniqueKeysWithValues: prior.map { ($0.id, $0) })
            let priorByURL = Dictionary(uniqueKeysWithValues: prior.map { ($0.sourceUrl, $0) })
            var assignedIDs = Set<String>()
            try db.execute("DELETE FROM novel_sources")
            var changed = prior.map(\.id)
            for (index, item) in definitions.enumerated() {
                let inherited = item.installationId.isEmpty ? priorByURL[item.sourceUrl] : nil
                let id: String
                let revision: Int
                if let inherited, !assignedIDs.contains(inherited.id) {
                    id = inherited.id; revision = max(item.revision, inherited.revision + 1)
                } else if !item.installationId.isEmpty {
                    id = item.installationId; revision = max(item.revision, priorByID[id].map { $0.revision + 1 } ?? item.revision)
                } else {
                    id = UUID().uuidString.lowercased(); revision = item.revision
                }
                guard assignedIDs.insert(id).inserted else { throw NovelError.invalidInput("书源 ID 重复") }
                try Self.save(.init(installationId: id, revision: revision, name: item.name, sourceUrl: item.sourceUrl,
                    group: item.group, order: item.order, enabled: item.enabled, enabledExplore: item.enabledExplore, enabledSearch: item.enabledSearch,
                    protocolName: item.protocolName, definition: item.definition), definition: true, db, position: index, validateDuplicate: false)
                try SyncOutboxWriter.recordUpsert(db, domain: "novel_sources", entityKey: id)
                changed.append(id)
            }
            for old in prior where !assignedIDs.contains(old.id) {
                try SyncOutboxWriter.recordDelete(db, domain: "novel_sources", entityKey: old.id)
            }
            return Array(Set(changed)).sorted()
        }
        await notifySettingsChanged(.novelSources(sections: ["sources"], sources: changed))
        SyncOutboxWriter.notifyReady(domain: "novel_sources")
    }

    private struct ParsedRemoteUpsert: Sendable {
        let item: ExportedNovelSourceItem
        let parsedEnabledSearch: Bool?
        let parsedDefinition: RuntimeValue
    }

    /// Applies remotely synced novel sources atomically with in-transaction `sync_outbox_events` dirty-key protection.
    public func applyRemoteDefinitions(
        upserts: [ExportedNovelSourceItem],
        deletes: Set<String>,
        fullReplace: Bool,
        forceOverwrite: Bool,
        dirtySeqLimits: [String: Int64]
    ) async throws {
        var parsedUpserts: [ParsedRemoteUpsert] = []
        for item in upserts {
            let decoded = Self.normalizeDefinition(try Self.decodeDefinition(item.definition))
            let parsed = try Self.parseValue(decoded, old: nil, order: item.order)
            guard item.order.isFinite, item.order > -1e308, item.order < 1e308, item.revision > 0 else { continue }
            let rawURL = item.sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = rawURL.isEmpty ? parsed.sourceUrl : rawURL
            guard !url.isEmpty else { continue }
            let rawID = item.installationId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawID.isEmpty else { continue }
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            parsedUpserts.append(ParsedRemoteUpsert(
                item: .init(
                    installationId: rawID,
                    revision: item.revision,
                    name: name.isEmpty ? parsed.name : name,
                    sourceUrl: url,
                    group: item.group,
                    order: item.order,
                    enabled: item.enabled,
                    enabledExplore: item.enabledExplore,
                    enabledSearch: item.enabledSearch,
                    protocolName: parsed.protocolName,
                    definition: parsed.definition
                ),
                parsedEnabledSearch: parsed.enabledSearch,
                parsedDefinition: decoded
            ))
        }
        let remoteUpserts = parsedUpserts
        let changed = try await database.transaction { db -> [String] in
            var dirty: [String: Int64] = [:]
            if !forceOverwrite {
                try db.scan("SELECT entity_key, MAX(seq) FROM sync_outbox_events WHERE domain = 'novel_sources' GROUP BY entity_key") { c in
                    dirty[try c.text(0)] = try c.int64(1)
                }
            }
            let prior = try Self.list(db)
            let priorByID = Dictionary(uniqueKeysWithValues: prior.map { ($0.id, $0) })
            var retainedPriorIDs = Set(prior.map(\.id))
            var acceptedUpserts: [String: (item: ExportedNovelSourceItem, parsedDefinition: RuntimeValue)] = [:]
            var remoteIDs = Set<String>()
            for delID in deletes {
                if !forceOverwrite, let maxSeq = dirty[delID], maxSeq > (dirtySeqLimits[delID] ?? 0) { continue }
                retainedPriorIDs.remove(delID)
            }
            for entry in remoteUpserts {
                let item = entry.item
                remoteIDs.insert(item.installationId)
                if !forceOverwrite, let maxSeq = dirty[item.installationId], maxSeq > (dirtySeqLimits[item.installationId] ?? 0) { continue }
                let resolved = ExportedNovelSourceItem(
                    installationId: item.installationId,
                    revision: item.revision,
                    name: item.name,
                    sourceUrl: item.sourceUrl,
                    group: item.group,
                    order: item.order,
                    enabled: item.enabled,
                    enabledExplore: item.enabledExplore,
                    enabledSearch: item.enabledSearch ?? priorByID[item.installationId]?.enabledSearch ?? entry.parsedEnabledSearch ?? true,
                    protocolName: item.protocolName,
                    definition: item.definition
                )
                acceptedUpserts[item.installationId] = (resolved, entry.parsedDefinition)
                retainedPriorIDs.remove(item.installationId)
            }
            if fullReplace {
                for id in Array(retainedPriorIDs) where !remoteIDs.contains(id) {
                    if !forceOverwrite && dirty[id] != nil { continue }
                    retainedPriorIDs.remove(id)
                }
            }
            // Deduplicate by sourceUrl (incoming overwrites prior non-dirty conflict)
            var surviving: [(id: String, sourceUrl: String, order: Double)] = []
            surviving.reserveCapacity(retainedPriorIDs.count + acceptedUpserts.count)
            for id in retainedPriorIDs {
                if let old = priorByID[id] {
                    surviving.append((id: old.id, sourceUrl: old.sourceUrl, order: old.order))
                }
            }
            for (id, entry) in acceptedUpserts {
                surviving.append((id: id, sourceUrl: entry.item.sourceUrl, order: entry.item.order))
            }
            var seenURLs = Set<String>()
            let finalEntries = surviving
                .sorted { $0.order == $1.order ? $0.id < $1.id : $0.order < $1.order }
                .filter { seenURLs.insert($0.sourceUrl).inserted }
            let finalIDSet = Set(finalEntries.map(\.id))
            let removedIDs = prior.map(\.id).filter { !finalIDSet.contains($0) }

            var writes: [(item: ExportedNovelSourceItem, definitionChanged: Bool, parsedDefinition: RuntimeValue, notifyRuntime: Bool)] = []
            for entry in finalEntries {
                guard let upsert = acceptedUpserts[entry.id] else { continue }
                let item = upsert.item
                let resolvedEnabledSearch = item.enabledSearch ?? true
                if let old = priorByID[entry.id] {
                    let oldDef = try? Self.definitionValue(old, db, includeCustomOrder: true)
                    let definitionChanged = oldDef.map { Self.ruleDefinition($0) != Self.ruleDefinition(upsert.parsedDefinition) } ?? true
                    let metadataChanged = old.name != item.name || old.sourceUrl != item.sourceUrl || old.group != item.group ||
                        old.enabled != item.enabled || old.enabledExplore != item.enabledExplore ||
                        old.enabledSearch != resolvedEnabledSearch || old.protocol != item.protocolName
                    let orderChanged = old.order != item.order
                    guard definitionChanged || metadataChanged || orderChanged else { continue }
                    let contentChanged = definitionChanged || metadataChanged
                    let nextRevision = contentChanged ? max(item.revision, old.revision + 1) : max(item.revision, old.revision)
                    let revised = ExportedNovelSourceItem(
                        installationId: item.installationId,
                        revision: nextRevision,
                        name: item.name,
                        sourceUrl: item.sourceUrl,
                        group: item.group,
                        order: item.order,
                        enabled: item.enabled,
                        enabledExplore: item.enabledExplore,
                        enabledSearch: resolvedEnabledSearch,
                        protocolName: item.protocolName,
                        definition: item.definition
                    )
                    writes.append((revised, definitionChanged, upsert.parsedDefinition, contentChanged))
                } else {
                    writes.append((item, true, upsert.parsedDefinition, true))
                }
            }

            guard !removedIDs.isEmpty || !writes.isEmpty else { return [] }
            let expectedRevision = try db.ownerRevision(Self.owner)
            for id in removedIDs {
                try db.execute("DELETE FROM novel_sources WHERE installation_id=?", [.text(id)])
            }
            var touched = removedIDs
            for write in writes {
                try Self.save(write.item, definition: write.definitionChanged, db, parsedDefinition: write.parsedDefinition, validateDuplicate: false)
                if write.notifyRuntime {
                    touched.append(write.item.installationId)
                }
            }
            try db.commitOwnerRevision(Self.owner, expectedRevision: expectedRevision)
            return Array(Set(touched)).sorted()
        }
        if !changed.isEmpty {
            await notifySettingsChanged(.novelSources(sections: ["sources"], sources: changed))
        }
    }
    public func recordDetection(_ source: NovelSource, detection: NovelSourceDetection) async throws -> (source: NovelSource, switchesChanged: Bool) {
        let supportsExplore = source.actions.contains("exploreKinds") && source.actions.contains("explore")
        let supportsSearch = source.actions.contains("search")
        var enabled = source.enabled, enabledExplore = source.enabledExplore, enabledSearch = source.enabledSearch
        switch detection.result {
        case "valid": enabled = true; enabledExplore = supportsExplore; enabledSearch = supportsSearch
        case "explore_error": enabled = true; enabledExplore = false; enabledSearch = supportsSearch
        case "search_error": enabled = true; enabledExplore = supportsExplore; enabledSearch = false
        case "invalid": enabled = false; enabledExplore = false; enabledSearch = false
        default: throw NovelError.invalidResponse
        }
        let finalEnabled = enabled
        let finalEnabledExplore = enabledExplore
        let finalEnabledSearch = enabledSearch
        let switchesChanged = finalEnabled != source.enabled || finalEnabledExplore != source.enabledExplore || finalEnabledSearch != source.enabledSearch
        let updated = try await database.transaction { db -> NovelSource in
            guard let current = try Self.findOne(source.id, db), current.revision == source.revision else { throw SQLiteStorageError.conflict }
            let revision = try db.ownerRevision(Self.owner)
            let nextRevision = switchesChanged ? source.revision + 1 : source.revision
            let count = try db.execute("UPDATE novel_sources SET revision=?,enabled=?,enabled_explore=?,enabled_search=?,detection_result=?,detection_checked_at_ms=? WHERE installation_id=? AND revision=?",
                [.integer(nextRevision), .bool(finalEnabled), .bool(finalEnabledExplore), .bool(finalEnabledSearch), .text(detection.result), .integer(detection.checkedAt), .text(source.id), .integer(source.revision)])
            guard count == 1 else { throw SQLiteStorageError.conflict }
            try db.execute("DELETE FROM novel_source_probe_steps WHERE installation_id=?", [.text(source.id)])
            for (index, step) in detection.steps.enumerated() {
                try db.execute("INSERT INTO novel_source_probe_steps(installation_id,position,operation,state,error) VALUES(?,?,?,?,?)",
                    [.text(source.id), .integer(index), .text(step.operation), .text(step.state), step.error.map(SQLiteValue.text) ?? .null])
            }
            try db.commitOwnerRevision(Self.owner, expectedRevision: revision)
            if switchesChanged { try SyncOutboxWriter.recordUpsert(db, domain: "novel_sources", entityKey: source.id) }
            guard let refreshed = try Self.findOne(source.id, db) else { throw SQLiteStorageError.conflict }
            return try Self.hints(refreshed, values: Self.hintValues(source.id, db))
        }
        if switchesChanged {
            await notifySettingsChanged(.novelSources(sections: ["sources"], sources: [source.id]))
            SyncOutboxWriter.notifyReady(domain: "novel_sources")
        }
        return (updated, switchesChanged)
    }

    public func save(_ source: NovelSource, definition: String) async throws -> NovelSource {
        let item = try Self.parse(definition, old: source, order: source.order)
        try await mutate(source, item: item, definition: true)
        return try Self.hints(Self.source(item), value: RuntimeJSON.decode(Data(item.definition.utf8)))
    }
    public func update(_ source: NovelSource, patch: RuntimeObject) async throws {
        try await updateBatch([(source, patch)])
    }
    public func updateBatch(_ updates: [(NovelSource, RuntimeObject)]) async throws {
        let changes = try updates.compactMap { source, patch -> (NovelSource, NovelSource, Bool)? in
            var next = try Self.applying(patch, to: source)
            guard next != source else { return nil }
            let order = next.order
            next.order = source.order
            let contentChanged = next != source
            next.order = order
            return (source, next, contentChanged)
        }
        guard !changes.isEmpty else { return }
        try await database.transaction { db in
            let revision = try db.ownerRevision(Self.owner)
            for (source, next, contentChanged) in changes {
                let count: Int
                if contentChanged {
                    count = try db.execute("UPDATE novel_sources SET revision=?,name=?,source_group=?,sort_order=?,enabled=?,enabled_explore=?,enabled_search=? WHERE installation_id=? AND revision=?",
                        [.integer(source.revision + 1), .text(next.name), .text(next.group), .real(next.order), .bool(next.enabled), .bool(next.enabledExplore), .bool(next.enabledSearch), .text(source.id), .integer(source.revision)])
                } else {
                    count = try db.execute("UPDATE novel_sources SET sort_order=? WHERE installation_id=? AND revision=?",
                        [.real(next.order), .text(source.id), .integer(source.revision)])
                }
                guard count == 1 else { throw SQLiteStorageError.conflict }
                try SyncOutboxWriter.recordUpsert(db, domain: "novel_sources", entityKey: source.id)
            }
            try db.commitOwnerRevision(Self.owner, expectedRevision: revision)
        }
        let changedIDs = changes.compactMap { $0.2 ? $0.0.id : nil }
        if !changedIDs.isEmpty { await notifySettingsChanged(.novelSources(sections: ["sources"], sources: changedIDs)) }
        SyncOutboxWriter.notifyReady(domain: "novel_sources")
    }
    private static func applying(_ patch: RuntimeObject, to source: NovelSource) throws -> NovelSource {
        var next = source
        if let value = patch["name"] { guard let text = value.string else { throw NovelError.invalidInput("名称无效") }; let name = text.trimmingCharacters(in: .whitespacesAndNewlines); next.name = name.isEmpty ? source.sourceUrl : name }
        if let value = patch["group"] { guard let text = value.string else { throw NovelError.invalidInput("分组无效") }; next.group = text }
        if let value = patch["order"] {
            guard case .number(let number) = value, number.isFinite, number > -1e308, number < 1e308 else { throw NovelError.invalidInput("排序无效") }; next.order = number
        }
        if let value = patch["enabled"] { guard case .bool(let flag) = value else { throw NovelError.invalidInput("启用状态无效") }; next.enabled = flag }
        if let value = patch["enabledExplore"] { guard case .bool(let flag) = value else { throw NovelError.invalidInput("发现状态无效") }; next.enabledExplore = flag }
        if let value = patch["enabledSearch"] { guard case .bool(let flag) = value else { throw NovelError.invalidInput("搜索状态无效") }; next.enabledSearch = flag }
        return next
    }
    private func mutate(_ source: NovelSource?, item: ExportedNovelSourceItem, definition: Bool) async throws {
        try await database.transaction { db in
            let expectedRevision = try db.ownerRevision(Self.owner)
            try db.commitOwnerRevision(Self.owner, expectedRevision: expectedRevision)
            if let source { try Self.require(source, db) }
            try Self.save(item, definition: definition, db)
            try SyncOutboxWriter.recordUpsert(db, domain: "novel_sources", entityKey: item.installationId)
        }
        await notifySettingsChanged(.novelSources(sections: ["sources"], sources: [item.installationId]))
        SyncOutboxWriter.notifyReady(domain: "novel_sources")
    }
    public func remove(_ source: NovelSource) async throws { try await removeBatch([source]) }
    public func removeBatch(_ sources: [NovelSource]) async throws {
        guard !sources.isEmpty else { return }
        try await database.transaction { db in
            let revision = try db.ownerRevision(Self.owner)
            for source in sources {
                let count = try db.execute("DELETE FROM novel_sources WHERE installation_id=? AND revision=?", [.text(source.id), .integer(source.revision)])
                guard count == 1 else { throw SQLiteStorageError.conflict }
                try SyncOutboxWriter.recordDelete(db, domain: "novel_sources", entityKey: source.id)
            }
            try db.commitOwnerRevision(Self.owner, expectedRevision: revision)
        }
        await notifySettingsChanged(.novelSources(sections: ["sources"], sources: sources.map(\.id)))
        SyncOutboxWriter.notifyReady(domain: "novel_sources")
    }
    public func export(_ sources: [NovelSource]) async throws -> String {
        let values = try await database.snapshot { db -> [RuntimeValue] in
            try sources.map { source in
                guard let row = try Self.findOne(source.id, db), row.revision == source.revision else {
                    throw SQLiteStorageError.conflict
                }
                return try Self.definitionValue(row, db, includeCustomOrder: true)
            }
        }
        return String(decoding: try RuntimeJSON.encode(.array(values)), as: UTF8.self)
    }
    public func previewImport(text: String? = nil, url: String? = nil, fileName: String? = nil) async throws -> NovelSourceImportPreview {
        let input = try await input(text: text, url: url)
        let existing = try await list()
        let existingURLs = Set(existing.map(\.sourceUrl))
        var items: [NovelSourceImportItem] = [], failures: [NovelImportFailure] = []
        let entries = try Self.entries(input)
        for (index, entry) in entries.enumerated() {
            do {
                let item = try Self.parseValue(entry, old: nil, order: Double(existing.count + index), fileName: fileName, origin: url)
                items.append(.init(index: index, name: item.name, sourceUrl: item.sourceUrl, group: item.group,
                    protocol: item.protocolName, exists: existingURLs.contains(item.sourceUrl), definition: item.definition))
            } catch { failures.append(.init(index: index, name: fileName ?? "", code: error.localizedDescription)) }
        }
        return .init(items: items, failures: failures)
    }
    public func previewImport(urls: [String]) async throws -> NovelSourceImportPreview {
        var addresses: [String] = []
        var seen = Set<String>()
        for line in urls.flatMap({ $0.components(separatedBy: .newlines) }) {
            let address = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.isEmpty else { continue }
            guard let parsed = URL(string: address), ["http", "https"].contains(parsed.scheme?.lowercased() ?? "") else {
                throw NovelError.invalidInput("书源地址无效")
            }
            if seen.insert(address).inserted { addresses.append(address) }
        }
        guard !addresses.isEmpty else { throw NovelError.invalidInput("书源地址无效") }
        let urls = addresses
        var previews = Array<NovelSourceImportPreview?>(repeating: nil, count: urls.count)
        var next = 0
        var requestFailures: [Int: String] = [:]
        await withTaskGroup(of: (Int, NovelSourceImportPreview?, String?).self) { group in
            for _ in 0..<min(4, urls.count) where next < urls.count {
                let index = next; next += 1; let address = urls[index]
                group.addTask { do { return (index, try await self.previewImport(url: address), nil) } catch { return (index, nil, error.localizedDescription) } }
            }
            while let (index, preview, failure) = await group.next() {
                previews[index] = preview
                if let failure { requestFailures[index] = failure }
                if next < urls.count {
                    let current = next; next += 1; let address = urls[current]
                    group.addTask { do { return (current, try await self.previewImport(url: address), nil) } catch { return (current, nil, error.localizedDescription) } }
                }
            }
        }
        var items: [NovelSourceImportItem] = [], failures: [NovelImportFailure] = [], seenSourceURLs = Set<String>()
        var successfulRequests = 0
        for (index, preview) in previews.enumerated() {
            guard let preview else { failures.append(.init(index: index, name: urls[index], code: requestFailures[index] ?? "网络导入失败")); continue }
            successfulRequests += 1
            for item in preview.items where seenSourceURLs.insert(item.sourceUrl).inserted {
                items.append(.init(index: items.count, name: item.name, sourceUrl: item.sourceUrl, group: item.group,
                    protocol: item.protocol, exists: item.exists, definition: item.definition))
            }
            failures += preview.failures.map { .init(index: index, name: urls[index], code: $0.code) }
        }
        if successfulRequests == 0 { throw NovelError.invalidResponse }
        return .init(items: items, failures: failures)
    }
    public func importSources(text: String? = nil, url: String? = nil, fileName: String? = nil) async throws -> NovelImportReceipt {
        let rawInput = try await input(text: text, url: url)
        return try await importDefinitions(Self.entries(rawInput), fileName: fileName, origin: url)
    }
    public func importPreviewItems(_ items: [NovelSourceImportItem]) async throws -> NovelImportReceipt {
        let entries = try items.map { item -> RuntimeValue in
            var value = Self.normalizeDefinition(try Self.decodeDefinition(item.definition))
            if case .object(var fields) = value, fields["bookSourceUrl"] == nil,
               !item.sourceUrl.isEmpty {
                fields["bookSourceUrl"] = .string(item.sourceUrl)
                value = .object(fields)
            }
            return value
        }
        return try await importDefinitions(entries, fileName: nil, origin: nil)
    }
    private func importDefinitions(_ entries: [RuntimeValue], fileName: String?, origin: String?) async throws -> NovelImportReceipt {
        let result = try await database.transaction { db -> (sources: [NovelSource], failures: [NovelImportFailure], ids: [String]) in
            let existing = try Self.list(db)
            let expectedRevision = try db.ownerRevision(Self.owner)
            let byURL = Dictionary(uniqueKeysWithValues: existing.map { ($0.sourceUrl, $0) })
            var batchByURL: [String: (item: ExportedNovelSourceItem, value: RuntimeValue)] = [:]
            let positions = Dictionary(uniqueKeysWithValues: try db.query("SELECT installation_id,position FROM novel_sources") { (try $0.text(0), try $0.integer(1)) })
            var usedIDs = Set(existing.map(\.id)); var nextPosition = try db.queryOne("SELECT COALESCE(MAX(position)+1,0) FROM novel_sources") { try $0.integer(0) } ?? 0
            var failures: [NovelImportFailure] = []
            for (index, input) in entries.enumerated() {
                do {
                    let value = Self.normalizeDefinition(input)
                    let rawURL = value["bookSourceUrl"].string?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let old = rawURL.flatMap { batchByURL[$0].map { Self.source($0.item) } ?? byURL[$0] }
                    var parsed = try Self.parseValue(value, old: old, order: Double(existing.count + index), fileName: fileName, origin: origin)
                    if let previous = batchByURL[parsed.sourceUrl]?.item {
                        parsed = .init(installationId: previous.installationId, revision: previous.revision, name: parsed.name,
                            sourceUrl: parsed.sourceUrl, group: parsed.group, order: parsed.order, enabled: parsed.enabled,
                            enabledExplore: parsed.enabledExplore, enabledSearch: parsed.enabledSearch, protocolName: parsed.protocolName, definition: parsed.definition)
                    } else if old == nil {
                        var installationId = parsed.installationId
                        while usedIDs.contains(installationId) { installationId = UUID().uuidString.lowercased() }
                        if installationId != parsed.installationId {
                            parsed = .init(installationId: installationId, revision: parsed.revision, name: parsed.name,
                                sourceUrl: parsed.sourceUrl, group: parsed.group, order: parsed.order, enabled: parsed.enabled,
                                enabledExplore: parsed.enabledExplore, enabledSearch: parsed.enabledSearch, protocolName: parsed.protocolName, definition: parsed.definition)
                        }
                        usedIDs.insert(installationId)
                    }
                    batchByURL[parsed.sourceUrl] = (parsed, value)
                } catch { failures.append(.init(index: index, name: fileName ?? "", code: error.localizedDescription)) }
            }
            let saves = batchByURL.values.sorted { $0.item.order < $1.item.order }
            guard !saves.isEmpty else { return ([], failures, []) }
            try db.commitOwnerRevision(Self.owner, expectedRevision: expectedRevision)
            var imported: [NovelSource] = []; var ids: [String] = []
            for (item, value) in saves {
                let position = positions[item.installationId] ?? nextPosition
                nextPosition = max(nextPosition, position + 1)
                try Self.save(item, definition: true, db, parsedDefinition: value, position: position, validateDuplicate: false)
                try SyncOutboxWriter.recordUpsert(db, domain: "novel_sources", entityKey: item.installationId)
                imported.append(Self.hints(Self.source(item), value: value)); ids.append(item.installationId)
            }
            return (imported, failures, ids)
        }
        if !result.ids.isEmpty {
            await notifySettingsChanged(.novelSources(sections: ["sources"], sources: result.ids))
            SyncOutboxWriter.notifyReady(domain: "novel_sources")
        }
        return .init(sources: result.sources, failures: result.failures)
    }
    private func input(text: String?, url: String?) async throws -> String {
        if let text { return text }
        guard let url, let address = URL(string: url), ["http", "https"].contains(address.scheme ?? "") else { throw NovelError.invalidInput("书源地址无效") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60; configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: address)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode), let text = String(data: data, encoding: .utf8) else { throw NovelError.invalidResponse }
        return text
    }
    private static func entries(_ text: String) throws -> [RuntimeValue] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        if text.hasPrefix("<") { return [.object(["html": .string(text)])] }
        var value: RuntimeValue
        do { value = try RuntimeJSON.decode(Data(text.utf8)) }
        catch {
            let lines = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard lines.count > 1 else { throw error }
            return try lines.map(decodeDefinition)
        }
        for key in ["sources", "bookSources", "data"] { if case .array = value[key] { value = value[key]; break } }
        return value.array ?? [value]
    }
    private static func decodeDefinition(_ text: String) throws -> RuntimeValue {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<") { return .object(["html": .string(trimmed)]) }
        return try RuntimeJSON.decode(Data(trimmed.utf8))
    }
    private static func parse(_ text: String, old: NovelSource?, order: Double, fileName: String? = nil, origin: String? = nil) throws -> ExportedNovelSourceItem {
        try parseValue(decodeDefinition(text), old: old, order: order, fileName: fileName, origin: origin)
    }
    private static func normalizeDefinition(_ input: RuntimeValue) -> RuntimeValue {
        var value = input
        if let values = value.array, values.count == 1 { value = values[0] }
        if let html = value.string, html.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") {
            value = .object(["html": .string(html)])
        }
        return value
    }
    private static func parseValue(_ input: RuntimeValue, old: NovelSource?, order: Double, fileName: String? = nil, origin: String? = nil) throws -> ExportedNovelSourceItem {
        let value = normalizeDefinition(input)
        guard case .object = value else { throw NovelError.invalidInput("书源定义无效") }
        let html = value["html"].string
        let remote = html?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
        let family: String
        if let html, html.range(of: "<script\\b", options: [.regularExpression, .caseInsensitive]) != nil { family = "qysg" }
        else if ["ruleSearch", "ruleBookInfo", "ruleToc", "ruleContent"].contains(where: { value[$0] != .null }) { family = "legado" }
        else if !remote.isEmpty, remote.allSatisfy({ URL(string: $0).map { ["http", "https"].contains($0.scheme ?? "") } == true }),
                value["bookSourceName"].string?.isEmpty == false, value["bookSourceUrl"].string?.isEmpty == false { family = "qysg" }
        else { throw NovelError.invalidInput("不支持的书源协议") }
        let digest = SHA256.hash(data: try RuntimeJSON.encode(value)).map { String(format: "%02x", $0) }.joined()
        let sourceURL = (value["bookSourceUrl"].string ?? old?.sourceUrl ?? (family == "qysg" ? origin ?? "qysg:\(fileName ?? digest)" : "")).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sourceURL.isEmpty else { throw NovelError.invalidInput("请填写源 URL") }
        let name = (value["bookSourceName"].string ?? old?.name ?? fileName ?? sourceURL).trimmingCharacters(in: .whitespacesAndNewlines)
        let sort: Double
        switch value["customOrder"] {
        case .null: sort = old?.order ?? order
        case .number(let number): sort = number
        case .exactNumber(let number): guard let parsed = Double(number.literal) else { throw NovelError.invalidInput("排序无效") }; sort = parsed
        case .string(let text): guard let number = Double(text) else { throw NovelError.invalidInput("排序无效") }; sort = number
        default: throw NovelError.invalidInput("排序无效")
        }
        guard sort.isFinite, sort > -1e308, sort < 1e308 else { throw NovelError.invalidInput("排序无效") }
        func flag(_ key: String, _ fallback: Bool) throws -> Bool {
            let item = value[key]
            if item == .null { return fallback }
            return !["false", "0", ""].contains(try NovelSourceDraft.text(item).lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return .init(installationId: old?.id ?? UUID().uuidString.lowercased(), revision: (old?.revision ?? 0) + 1,
            name: name.isEmpty ? sourceURL : name, sourceUrl: sourceURL, group: value["bookSourceGroup"].string ?? old?.group ?? "", order: sort,
            enabled: try flag("enabled", old?.enabled ?? true), enabledExplore: try flag("enabledExplore", old?.enabledExplore ?? (family == "qysg" || value["exploreUrl"] != .null)),
            enabledSearch: try flag("enabledSearch", old?.enabledSearch ?? (family == "qysg" || value["searchUrl"] != .null)),
            protocolName: family, definition: String(decoding: try RuntimeJSON.encode(value), as: UTF8.self))
    }
    private static func source(_ item: ExportedNovelSourceItem) -> NovelSource {
        .init(installationId: item.installationId, revision: item.revision, name: item.name, sourceUrl: item.sourceUrl, group: item.group,
            order: item.order, enabled: item.enabled, enabledExplore: item.enabledExplore, enabledSearch: item.enabledSearch ?? true, protocol: item.protocolName, actions: [])
    }
    private static func exported(_ source: NovelSource, definition: String) -> ExportedNovelSourceItem {
        .init(installationId: source.id, revision: source.revision, name: source.name, sourceUrl: source.sourceUrl, group: source.group,
            order: source.order, enabled: source.enabled, enabledExplore: source.enabledExplore, enabledSearch: source.enabledSearch, protocolName: source.protocol, definition: definition)
    }
    private static let hintKeys = ["searchUrl", "exploreUrl", "ruleBookInfo", "ruleToc", "ruleContent", "ruleContent.payAction", "loginUrl", "loginUi", "login", "bookSourceUrl", "html", "weight", "lastUpdateTime", "respondTime"]
    private static func hints(_ source: NovelSource, value: RuntimeValue) -> NovelSource {
        let values = RuntimeObject(uniqueKeysWithValues: hintKeys.map { key in
            (key, key == "ruleContent.payAction" ? value["ruleContent"]["payAction"] : value[key])
        })
        return hints(source, values: values)
    }
    private static func hints(_ source: NovelSource, values: RuntimeObject) -> NovelSource {
        func has(_ key: String) -> Bool { guard let value = values[key] else { return false }; return value != .null && value != .string("") && value != .object([:]) }
        func metric(_ key: String) -> Double? {
            switch values[key] {
            case .number(let number): return number
            case .exactNumber(let number): return Double(number.literal)
            case .string(let text): return Double(text)
            default: return nil
            }
        }
        var source = source
        source.actions = ["image", "loginStatus"]
        if source.protocol == "qysg" { source.actions += ["search", "exploreKinds", "explore", "bookInfo", "toc", "content"]; if truthy("login") || has("bookSourceUrl") || hasQysgLoginScript(values["html"]) { source.actions.append("login") } }
        else {
            if has("searchUrl") { source.actions.append("search") }
            if has("exploreUrl") { source.actions += ["exploreKinds", "explore"] }
            for (key, action) in [("ruleBookInfo", "bookInfo"), ("ruleToc", "toc"), ("ruleContent", "content")] { if has(key) { source.actions.append(action) } }
            if truthy("login") || has("loginUrl") || has("loginUi") || has("bookSourceUrl") { source.actions.append("login") }
            if case .string(let action) = values["ruleContent.payAction"], !action.isEmpty { source.actions.append("payAction") }
        }
        source.hasExplore = source.protocol == "qysg" || has("exploreUrl")
        source.hasSearch = source.protocol == "qysg" || has("searchUrl")
        source.weight = metric("weight"); source.lastUpdateTime = metric("lastUpdateTime"); source.respondTime = metric("respondTime")
        return source
        func truthy(_ key: String) -> Bool {
            switch values[key] {
            case .bool(let value): return value
            case .number(let value): return value != 0
            case .exactNumber(let value): return Double(value.literal) != 0
            case .string(let value): return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            default: return false
            }
        }
        func hasQysgLoginScript(_ value: RuntimeValue?) -> Bool { guard case .string(let html) = value else { return false }; return html.range(of: "login", options: [.caseInsensitive]) != nil }
    }
    private static func allHintValues(_ db: SQLiteConnection) throws -> (roots: [String: String], values: [String: RuntimeObject]) {
        let topLevelKeys = hintKeys.filter { !$0.contains(".") }
        let placeholders = topLevelKeys.map { _ in "?" }.joined(separator: ",")
        var roots: [String: String] = [:]
        var values: [String: RuntimeObject] = [:]
        try db.scan("""
            SELECT n.installation_id,n.node_id,n.prop_key,n.kind,n.text_value,n.int_value,n.real_value,n.bool_value,
                   EXISTS(SELECT 1 FROM novel_source_definition_nodes c WHERE c.installation_id=n.installation_id AND c.parent_id=n.node_id),
                   p.prop_key
            FROM novel_source_definition_nodes n
            LEFT JOIN novel_source_definition_nodes p ON p.installation_id=n.installation_id AND p.node_id=n.parent_id
            WHERE n.node_id=0
               OR (n.parent_id=0 AND n.prop_key IN (\(placeholders)))
               OR (p.parent_id=0 AND p.prop_key='ruleContent' AND n.prop_key='payAction')
            """, topLevelKeys.map(SQLiteValue.text)) { c in
            let id = try c.text(0)
            let nodeID = try c.integer(1)
            let kind = try c.text(3)
            if nodeID == 0 {
                roots[id] = kind
                return
            }
            let key = try c.text(2)
            let path = try c.optionalText(9) == "ruleContent" ? "ruleContent." + key : key
            let value: RuntimeValue
            switch kind {
            case "text": value = .string(try c.text(4))
            case "integer": value = .number(Double(try c.int64(5)))
            case "real": value = .number(try c.double(6))
            case "number_text": value = .string(try c.text(4))
            case "boolean": value = .bool(try c.bool(7))
            case "object": value = .object(try c.bool(8) ? ["present": .bool(true)] : [:])
            case "array": value = .array([])
            default: value = .null
            }
            var object = values[id] ?? [:]
            object[path] = value
            values[id] = object
        }
        return (roots, values)
    }
    private static func hintValues(_ id: String, _ db: SQLiteConnection) throws -> RuntimeObject {
        let root = try db.queryOne("SELECT kind FROM novel_source_definition_nodes WHERE installation_id=? AND node_id=0", [.text(id)]) { try $0.text(0) }
        guard root == "object" else { throw NovelError.corruptStorage }
        let keys = hintKeys.filter { !$0.contains(".") }.map { _ in "?" }.joined(separator: ",")
        let rows = try db.query("SELECT n.prop_key,n.kind,n.text_value,n.int_value,n.real_value,n.bool_value,EXISTS(SELECT 1 FROM novel_source_definition_nodes c WHERE c.installation_id=n.installation_id AND c.parent_id=n.node_id),p.prop_key FROM novel_source_definition_nodes n LEFT JOIN novel_source_definition_nodes p ON p.installation_id=n.installation_id AND p.node_id=n.parent_id WHERE n.installation_id=? AND ((n.parent_id=0 AND n.prop_key IN (\(keys))) OR (p.parent_id=0 AND p.prop_key='ruleContent' AND n.prop_key='payAction'))", [.text(id)] + hintKeys.filter { !$0.contains(".") }.map(SQLiteValue.text)) { c -> (String, RuntimeValue) in
            let key = try c.text(0)
            let path = try c.optionalText(7) == "ruleContent" ? "ruleContent." + key : key
            let value: RuntimeValue
            switch try c.text(1) {
            case "text": value = .string(try c.text(2))
            case "integer": value = .number(Double(try c.int64(3)))
            case "real": value = .number(try c.double(4))
            case "number_text": value = .string(try c.text(2))
            case "boolean": value = .bool(try c.bool(5))
            case "object": value = .object(try c.bool(6) ? ["present": .bool(true)] : [:])
            case "array": value = .array([])
            default: value = .null
            }
            return (path, value)
        }
        return RuntimeObject(uniqueKeysWithValues: rows)
    }

}

extension NovelSourceConfiguration {
    public func exportTransferFields() async throws -> [[String: Any]] {
        let sources = try await exportAllDefinitions()
        let novelSourcesJSON: [[String: Any]] = try sources.map { source in
            [
                "installationId": source.installationId,
                "name": source.name,
                "sourceUrl": source.sourceUrl,
                "group": source.group,
                "order": source.order,
                "enabled": source.enabled,
                "enabledExplore": source.enabledExplore,
                "enabledSearch": source.enabledSearch,
                "protocol": source.protocolName,
                "definition": try JSONObject.decodeValue(Data(source.definition.utf8)),
            ]
        }
        return novelSourcesJSON
    }
    public func importTransferFields(_ sourcesArr: [Any]) async throws -> SettingsTransferGroupResult {
        let items: [RuntimeValue?] = sourcesArr.map { try? RuntimeJSON.decode(JSONObject.encode($0)) }
        let (receipt, changedIDs) = try await database.transaction { db in
            let sources = try Self.list(db)
            let existing = try sources.map { Self.exported($0, definition: try Self.definition($0, db, includeCustomOrder: true)) }
            let byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.installationId, $0) })
            let byURL = Dictionary(uniqueKeysWithValues: existing.map { ($0.sourceUrl, $0) })
            var valid: [(Int, ExportedNovelSourceItem)] = [], rejected: [Int] = []
            var ids = Set<String>(), urls = Set<String>()
            for (index, item) in items.enumerated() {
                if let item, let parsed = try? Self.transferSource(item, index: index, byID: byID, byURL: byURL),
                   !ids.contains(parsed.installationId), !urls.contains(parsed.sourceUrl) {
                    ids.insert(parsed.installationId); urls.insert(parsed.sourceUrl)
                    valid.append((index, parsed))
                } else { rejected.append(index) }
            }
            if !rejected.isEmpty {
                // Partial imports cannot take the address of a retained installation.
                // Re-evaluate when a rejected move leaves its original address occupied.
                while true {
                    let moving = Dictionary(uniqueKeysWithValues: valid.map { ($0.1.installationId, $0.1.sourceUrl) })
                    let conflicts = Set(valid.compactMap { index, item -> Int? in
                        guard let occupant = byURL[item.sourceUrl], occupant.installationId != item.installationId,
                              moving[occupant.installationId] == nil else { return nil }
                        return index
                    })
                    if conflicts.isEmpty { break }
                    rejected.append(contentsOf: conflicts)
                    valid.removeAll { conflicts.contains($0.0) }
                }
            }
            let plan = SettingsTransferListPlanner.plan(inputWasEmpty: items.isEmpty, validItems: valid.map(\.1),
                unadoptedCount: rejected.count, transferableExisting: byID, keyOf: { $0.installationId }, contentEquals: { before, after in
                    before.name == after.name && before.sourceUrl == after.sourceUrl && before.group == after.group &&
                        before.order == after.order && before.enabled == after.enabled && before.enabledExplore == after.enabledExplore &&
                        before.protocolName == after.protocolName &&
                        (try? RuntimeJSON.decode(Data(before.definition.utf8))) == (try? RuntimeJSON.decode(Data(after.definition.utf8)))
                })
            let applied = plan.added.count + plan.updated.count
            let touched = applied + plan.removed.count > 0
            let receipt = SettingsTransferGroupResult(domain: "novel", group: "sources", applied: applied,
                removed: plan.removed.count, unchanged: plan.unchanged.count, unadopted: plan.unadopted,
                unadoptedReasons: rejected.sorted().map { "sources[\($0)]" }, explicitlyCleared: plan.explicitlyCleared,
                touched: touched)
            guard touched else { return (receipt, [String]()) }
            let expectedRevision = try db.ownerRevision(Self.owner)
            for id in plan.removed {
                try db.execute("DELETE FROM novel_sources WHERE installation_id=?", [.text(id)])
            }
            var changedIDs = plan.removed
            for item in plan.updated + plan.added {
                let prior = byID[item.installationId]
                let definition = try RuntimeJSON.decode(Data(item.definition.utf8))
                let definitionChanged = try prior.map {
                    try Self.ruleDefinition(RuntimeJSON.decode(Data($0.definition.utf8))) != Self.ruleDefinition(definition)
                } ?? true
                let contentChanged = prior.map {
                    definitionChanged || $0.name != item.name || $0.group != item.group || $0.sourceUrl != item.sourceUrl ||
                        $0.enabled != item.enabled || $0.enabledExplore != item.enabledExplore || $0.enabledSearch != item.enabledSearch || $0.protocolName != item.protocolName
                } ?? true
                let revised = ExportedNovelSourceItem(installationId: item.installationId,
                    revision: prior.map { $0.revision + (contentChanged ? 1 : 0) } ?? 1, name: item.name, sourceUrl: item.sourceUrl,
                    group: item.group, order: item.order, enabled: item.enabled, enabledExplore: item.enabledExplore, enabledSearch: item.enabledSearch,
                    protocolName: item.protocolName, definition: item.definition)
                try Self.save(revised, definition: definitionChanged, db, parsedDefinition: definition, validateDuplicate: false)
                if contentChanged { changedIDs.append(item.installationId) }
            }
            try db.commitOwnerRevision(Self.owner, expectedRevision: expectedRevision)
            return (receipt, changedIDs)
        }
        if !changedIDs.isEmpty {
            await notifySettingsChanged(.novelSources(sections: ["sources"], sources: changedIDs))
        }
        return receipt
    }

    private static func ruleDefinition(_ value: RuntimeValue) -> RuntimeValue {
        guard case .object(var fields) = value else { return value }
        for key in ["bookSourceName", "bookSourceUrl", "bookSourceGroup", "enabled", "enabledExplore", "enabledSearch", "customOrder"] {
            fields[key] = nil
        }
        return .object(fields)
    }

    private static func transferSource(_ item: RuntimeValue, index: Int, byID: [String: ExportedNovelSourceItem],
                                       byURL: [String: ExportedNovelSourceItem]) throws -> ExportedNovelSourceItem {
        guard case .object(let fields) = item, case .object(var definition) = item["definition"] else {
            throw NovelError.invalidInput("书源定义无效")
        }
        func string(_ key: String) throws -> String? {
            guard let raw = fields[key] else { return nil }
            guard let value = raw.string else { throw NovelError.invalidInput("书源数据无效") }
            return value
        }
        func flag(_ key: String) throws -> Bool? {
            guard let raw = fields[key] else { return nil }
            guard case .bool(let value) = raw else { throw NovelError.invalidInput("书源启用状态无效") }
            return value
        }
        let id = try string("installationId")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let importedURL = try string("sourceUrl")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceURL = importedURL.flatMap { $0.isEmpty ? nil : $0 } ?? definition["bookSourceUrl"]?.string
        let prior = byID[id] ?? sourceURL.flatMap { byURL[$0] }
        if let sourceURL { definition["bookSourceUrl"] = .string(sourceURL) }
        let parsed = try parseValue(.object(definition), old: prior.map(source), order: Double(index))
        let order: Double
        if let raw = fields["order"] {
            switch raw {
            case .number(let value): order = value
            case .exactNumber(let value): guard let number = Double(value.literal) else { throw NovelError.invalidInput("排序无效") }; order = number
            default: throw NovelError.invalidInput("排序无效")
            }
            guard order.isFinite, order > -1e308, order < 1e308 else { throw NovelError.invalidInput("排序无效") }
        } else { order = prior?.order ?? parsed.order }
        let protocolName = try string("protocol") ?? parsed.protocolName
        guard protocolName.isEmpty || protocolName == parsed.protocolName else { throw NovelError.invalidInput("书源协议无效") }
        let name = try string("name")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? prior?.name ?? parsed.name
        let group = try string("group") ?? prior?.group ?? parsed.group
        let enabled = try flag("enabled") ?? prior?.enabled ?? parsed.enabled
        let enabledExplore = try flag("enabledExplore") ?? prior?.enabledExplore ?? parsed.enabledExplore
        let url = parsed.sourceUrl
        let normalizedName = name.isEmpty ? url : name
        definition["bookSourceName"] = .string(normalizedName); definition["bookSourceUrl"] = .string(url)
        definition["bookSourceGroup"] = .string(group); definition["enabled"] = .bool(enabled)
        let enabledSearch = try flag("enabledSearch") ?? prior?.enabledSearch ?? parsed.enabledSearch ?? true
        definition["enabledExplore"] = .bool(enabledExplore); definition["enabledSearch"] = .bool(enabledSearch); definition["customOrder"] = .number(order)
        return .init(installationId: prior?.installationId ?? (id.isEmpty ? parsed.installationId : id), revision: prior?.revision ?? 1,
            name: normalizedName, sourceUrl: url, group: group, order: order, enabled: enabled, enabledExplore: enabledExplore, enabledSearch: enabledSearch,
            protocolName: parsed.protocolName, definition: String(decoding: try RuntimeJSON.encode(.object(definition)), as: UTF8.self))
    }

}

extension NovelSourceConfiguration {
    static let owner = "novel.sources"
    static func list(_ db: SQLiteConnection) throws -> [NovelSource] {
        let stepRows = try db.query("SELECT installation_id,operation,state,error FROM novel_source_probe_steps ORDER BY installation_id,position") { row in
            (installationId: try row.text(0), step: NovelSourceProbeStep(operation: try row.text(1), state: try row.text(2), error: try row.optionalText(3)))
        }
        let stepsByID = Dictionary(grouping: stepRows, by: \.installationId).mapValues { $0.map(\.step) }
        return try db.query("SELECT installation_id,revision,name,source_url,source_group,sort_order,enabled,enabled_explore,enabled_search,protocol,detection_result,detection_checked_at_ms FROM novel_sources ORDER BY sort_order,position,installation_id") { c in
            let id = try c.text(0)
            let result = try c.optionalText(10)
            let checkedAt = try c.optionalInt64(11)
            let detection = result.flatMap { result in checkedAt.map { NovelSourceDetection(result: result, checkedAt: $0, steps: stepsByID[id] ?? []) } }
            return NovelSource(installationId: id, revision: try c.integer(1), name: try c.text(2),
                sourceUrl: try c.text(3), group: try c.text(4), order: try c.double(5), enabled: try c.bool(6),
                enabledExplore: try c.bool(7), enabledSearch: try c.bool(8), protocol: try c.text(9), actions: [], detection: detection)
        }
    }
    static func findOne(_ id: String, _ db: SQLiteConnection) throws -> NovelSource? {
        guard let row = try db.queryOne(
            "SELECT installation_id,revision,name,source_url,source_group,sort_order,enabled,enabled_explore,enabled_search,protocol,detection_result,detection_checked_at_ms FROM novel_sources WHERE installation_id=?",
            [.text(id)],
            map: { c in
                (
                    id: try c.text(0), revision: try c.integer(1), name: try c.text(2),
                    sourceUrl: try c.text(3), group: try c.text(4), order: try c.double(5),
                    enabled: try c.bool(6), enabledExplore: try c.bool(7), enabledSearch: try c.bool(8),
                    protocolName: try c.text(9), result: try c.optionalText(10), checkedAt: try c.optionalInt64(11)
                )
            }
        ) else { return nil }
        let detection: NovelSourceDetection?
        if let result = row.result, let checkedAt = row.checkedAt {
            let steps = try db.query(
                "SELECT operation,state,error FROM novel_source_probe_steps WHERE installation_id=? ORDER BY position",
                [.text(id)]
            ) { c in
                NovelSourceProbeStep(operation: try c.text(0), state: try c.text(1), error: try c.optionalText(2))
            }
            detection = NovelSourceDetection(result: result, checkedAt: checkedAt, steps: steps)
        } else {
            detection = nil
        }
        return NovelSource(
            installationId: row.id, revision: row.revision, name: row.name,
            sourceUrl: row.sourceUrl, group: row.group, order: row.order,
            enabled: row.enabled, enabledExplore: row.enabledExplore, enabledSearch: row.enabledSearch,
            protocol: row.protocolName, actions: [], detection: detection
        )
    }
    static func definitionValue(_ source: NovelSource, _ db: SQLiteConnection, includeCustomOrder: Bool = false) throws -> RuntimeValue {
        do {
            let rows = try db.query("SELECT \(SQLiteValueTree.selectColumns) FROM novel_source_definition_nodes WHERE installation_id=? ORDER BY node_id", [.text(source.id)]) {
                try SQLiteValueTree.readNodeRow($0)
            }
            let value = try RuntimeValue(storageTree: SQLiteValueTree.decode(rows))
            guard case .object(var object) = value else { throw NovelError.corruptStorage }
            object["bookSourceName"] = .string(source.name); object["bookSourceUrl"] = .string(source.sourceUrl); object["bookSourceGroup"] = .string(source.group); object["enabled"] = .bool(source.enabled); object["enabledExplore"] = .bool(source.enabledExplore); object["enabledSearch"] = .bool(source.enabledSearch)
            if includeCustomOrder || source.protocol == "qysg" || object["customOrder"] != nil { object["customOrder"] = .number(source.order) }
            return .object(object)
        } catch { throw NovelError.corruptStorage }
    }
    static func definition(_ source: NovelSource, _ db: SQLiteConnection, includeCustomOrder: Bool = false) throws -> String {
        let value = try definitionValue(source, db, includeCustomOrder: includeCustomOrder)
        do { return String(decoding: try RuntimeJSON.encode(value), as: UTF8.self) }
        catch { throw NovelError.corruptStorage }
    }
    static func require(_ source: NovelSource, _ db: SQLiteConnection) throws {
        let revision = try db.queryOne("SELECT revision FROM novel_sources WHERE installation_id=?", [.text(source.id)]) { try $0.integer(0) }
        guard revision == source.revision else { throw SQLiteStorageError.conflict }
    }
    static func save(_ item: ExportedNovelSourceItem, definition: Bool, _ db: SQLiteConnection, parsedDefinition: RuntimeValue? = nil,
                     position explicitPosition: Int? = nil, validateDuplicate: Bool = true) throws {
        if validateDuplicate {
            let duplicate = try db.queryOne("SELECT installation_id FROM novel_sources WHERE source_url=? AND installation_id<>? LIMIT 1", [.text(item.sourceUrl), .text(item.installationId)]) { try $0.text(0) }
            guard duplicate == nil else { throw NovelError.invalidInput("书源地址与已有书源重复") }
        }
        let position: Int
        if let explicitPosition {
            position = explicitPosition
        } else if let existing = try db.queryOne("SELECT position FROM novel_sources WHERE installation_id=?", [.text(item.installationId)]) { try $0.integer(0) } {
            position = existing
        } else {
            position = try db.queryOne("SELECT COALESCE(MAX(position)+1,0) FROM novel_sources") { try $0.integer(0) } ?? 0
        }
        try db.upsert("novel_sources", columns: ["installation_id", "position", "revision", "name", "source_url", "source_group", "sort_order", "enabled", "enabled_explore", "enabled_search", "protocol"],
            values: [.text(item.installationId), .integer(position), .integer(item.revision), .text(item.name), .text(item.sourceUrl), .text(item.group), .real(item.order), .bool(item.enabled), .bool(item.enabledExplore), .bool(item.enabledSearch ?? true), .text(item.protocolName)], key: ["installation_id"])
        if definition {
            let value: RuntimeValue
            if let parsedDefinition { value = parsedDefinition }
            else { value = try RuntimeJSON.decode(Data(item.definition.utf8)) }
            try db.execute("DELETE FROM novel_source_definition_nodes WHERE installation_id=?", [.text(item.installationId)])
            let columns = ["installation_id"] + SQLiteValueTree.columns
            let sql = "INSERT INTO novel_source_definition_nodes(\(columns.joined(separator: ","))) VALUES(\(Array(repeating: "?", count: columns.count).joined(separator: ",")))"
            for row in try SQLiteValueTree.rows(value.storageTree) { try db.execute(sql, [.text(item.installationId)] + row) }
        }
    }
}
