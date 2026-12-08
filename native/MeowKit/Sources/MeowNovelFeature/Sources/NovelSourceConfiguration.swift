import Foundation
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
    public let protocolName: String
    public let definition: String
    public init(installationId: String, revision: Int, name: String, sourceUrl: String, group: String,
                order: Double, enabled: Bool, enabledExplore: Bool, protocolName: String, definition: String) {
        self.installationId = installationId; self.revision = revision; self.name = name; self.sourceUrl = sourceUrl
        self.group = group; self.order = order; self.enabled = enabled; self.enabledExplore = enabledExplore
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
        try await database.snapshot { try NovelSourceRepository.list($0) }
    }
    /// Capability hints are decoded only when a consumer needs them; corrupt trees affect one source.
    public func resolvedSources() async throws -> [NovelSource] {
        return try await database.snapshot { db in
            try NovelSourceRepository.list(db).map { source in
                var result = source
                do { result = try NovelSourceRepository.capabilityHints(source, db) }
                catch { result.errorCode = "CORRUPT_STORAGE" }
                return result
            }
        }
    }
    public func definition(_ source: NovelSource) async throws -> (source: NovelSource, definition: String) {
        try await database.snapshot { db in
            try NovelSourceRepository.require(source, db)
            return (source, try NovelSourceRepository.definition(source.id, db))
        }
    }
    public func exportAllDefinitions() async throws -> [ExportedNovelSourceItem] {
        try await database.snapshot { db in
            try NovelSourceRepository.list(db).map { Self.exported($0, definition: try NovelSourceRepository.definition($0.id, db)) }
        }
    }
    public func replaceAllDefinitions(_ items: [ExportedNovelSourceItem]) async throws {
        let expectedRevision = try await database.snapshot { try $0.ownerRevision(NovelSourceRepository.owner) }
        var normalized: [ExportedNovelSourceItem] = []
        var identities = Set<String>()
        for item in items {
            let parsed = try Self.parse(item.definition, old: nil, order: item.order)
            guard item.order.isFinite, item.order > -1e308, item.order < 1e308,
                  item.revision > 0 else { throw NovelError.invalidInput("书源数据无效") }
            let proto = item.protocolName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard proto.isEmpty || proto == parsed.protocolName else { throw NovelError.invalidInput("书源数据无效") }
            let rawID = item.installationId.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = rawID.isEmpty ? parsed.installationId : rawID
            guard identities.insert(id).inserted else { throw NovelError.invalidInput("书源 ID 重复") }
            let rawURL = item.sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = rawURL.isEmpty ? parsed.sourceUrl : rawURL
            guard !url.isEmpty else { throw NovelError.invalidInput("书源地址无效") }
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.append(.init(installationId: id, revision: item.revision,
                name: name.isEmpty ? parsed.name : name, sourceUrl: url, group: item.group,
                order: item.order, enabled: item.enabled, enabledExplore: item.enabledExplore,
                protocolName: parsed.protocolName, definition: parsed.definition))
        }
        let definitions = normalized
        let changed = try await database.transaction { db in
            try db.commitOwnerRevision(NovelSourceRepository.owner, expectedRevision: expectedRevision)
            let ids = try NovelSourceRepository.list(db).map(\.id)
            try db.execute("DELETE FROM novel_sources")
            for item in definitions { try NovelSourceRepository.save(item, definition: true, db) }
            return Array(Set(ids + definitions.map(\.installationId))).sorted()
        }
        await notifySettingsChanged(.novelSources(sections: ["sources"], sources: changed))
    }
    public func save(_ source: NovelSource, definition: String) async throws -> NovelSource {
        let item = try Self.parse(definition, old: source, order: source.order)
        try await mutate(source, item: item, definition: true)
        return try Self.hints(Self.source(item), value: RuntimeJSON.decode(Data(item.definition.utf8)))
    }
    public func update(_ source: NovelSource, patch: RuntimeObject) async throws {
        var next = source
        if let value = patch["name"] { guard let text = value.string else { throw NovelError.invalidInput("名称无效") }; let name = text.trimmingCharacters(in: .whitespacesAndNewlines); next.name = name.isEmpty ? source.sourceUrl : name }
        if let value = patch["group"] { guard let text = value.string else { throw NovelError.invalidInput("分组无效") }; next.group = text }
        if let value = patch["order"] {
            guard case .number(let number) = value, number.isFinite, number > -1e308, number < 1e308 else { throw NovelError.invalidInput("排序无效") }; next.order = number
        }
        if let value = patch["enabled"] { guard case .bool(let flag) = value else { throw NovelError.invalidInput("启用状态无效") }; next.enabled = flag }
        if let value = patch["enabledExplore"] { guard case .bool(let flag) = value else { throw NovelError.invalidInput("发现状态无效") }; next.enabledExplore = flag }
        guard next != source else { return }; next.revision += 1
        try await mutate(source, item: Self.exported(next, definition: ""), definition: false)
    }
    private func mutate(_ source: NovelSource?, item: ExportedNovelSourceItem, definition: Bool) async throws {
        let expectedRevision = try await database.snapshot { try $0.ownerRevision(NovelSourceRepository.owner) }
        try await database.transaction { db in
            try db.commitOwnerRevision(NovelSourceRepository.owner, expectedRevision: expectedRevision)
            if let source { try NovelSourceRepository.require(source, db) }
            try NovelSourceRepository.save(item, definition: definition, db)
        }
        await notifySettingsChanged(.novelSources(sections: ["sources"], sources: [item.installationId]))
    }
    public func remove(_ source: NovelSource) async throws {
        let expectedRevision = try await database.snapshot { try $0.ownerRevision(NovelSourceRepository.owner) }
        try await database.transaction { db in
            try db.commitOwnerRevision(NovelSourceRepository.owner, expectedRevision: expectedRevision)
            try NovelSourceRepository.require(source, db)
            try db.execute("DELETE FROM novel_sources WHERE installation_id=?", [.text(source.id)])
        }
        await notifySettingsChanged(.novelSources(sections: ["sources"], sources: [source.id]))
    }
    public func export(_ sources: [NovelSource]) async throws -> String {
        var values: [RuntimeValue] = []
        for source in sources {
            let item = try await definition(source)
            values.append(try RuntimeJSON.decode(Data(item.definition.utf8)))
        }
        return String(decoding: try RuntimeJSON.encode(.array(values)), as: UTF8.self)
    }
    public func previewImport(text: String? = nil, url: String? = nil, fileName: String? = nil) async throws -> NovelSourceImportPreview {
        let input = try await input(text: text, url: url)
        let existing = try await list()
        var items: [NovelSourceImportItem] = [], failures: [NovelImportFailure] = []
        let entries = try Self.entries(input)
        for (index, entry) in entries.enumerated() {
            do {
                let item = try Self.parseValue(entry, old: nil, order: Double(existing.count + index), fileName: fileName, origin: url)
                items.append(.init(index: index, name: item.name, sourceUrl: item.sourceUrl, group: item.group,
                    protocol: item.protocolName, exists: existing.contains { $0.sourceUrl == item.sourceUrl }, definition: item.definition))
            } catch { failures.append(.init(index: index, name: fileName ?? "", code: error.localizedDescription)) }
        }
        return .init(items: items, failures: failures)
    }
    public func importSources(text: String? = nil, url: String? = nil, fileName: String? = nil) async throws -> NovelImportReceipt {
        let rawInput = try await input(text: text, url: url)
        return try await importDefinitions(Self.entries(rawInput), fileName: fileName, origin: url)
    }
    public func importPreviewItems(_ items: [NovelSourceImportItem]) async throws -> NovelImportReceipt {
        try await importDefinitions(try items.map { try Self.decodeDefinition($0.definition) }, fileName: nil, origin: nil)
    }
    private func importDefinitions(_ entries: [RuntimeValue], fileName: String?, origin: String?) async throws -> NovelImportReceipt {
        let (existing, expectedRevision) = try await database.snapshot { db in
            (try NovelSourceRepository.list(db), try db.ownerRevision(NovelSourceRepository.owner))
        }
        let byURL = Dictionary(uniqueKeysWithValues: existing.map { ($0.sourceUrl, $0) })
        var batchByURL: [String: (item: ExportedNovelSourceItem, value: RuntimeValue)] = [:]
        var order: [String] = []
        var failures: [NovelImportFailure] = []
        for (index, input) in entries.enumerated() {
            do {
                let value = Self.normalizeDefinition(input)
                let rawURL = value["bookSourceUrl"].string?.trimmingCharacters(in: .whitespacesAndNewlines)
                let old = rawURL.flatMap { batchByURL[$0].map { Self.source($0.item) } ?? byURL[$0] }
                var parsed = try Self.parseValue(value, old: old, order: Double(existing.count + index), fileName: fileName, origin: origin)
                let previous = batchByURL[parsed.sourceUrl]?.item
                if let previous {
                    parsed = .init(installationId: previous.installationId, revision: previous.revision,
                        name: parsed.name, sourceUrl: parsed.sourceUrl, group: parsed.group, order: parsed.order,
                        enabled: parsed.enabled, enabledExplore: parsed.enabledExplore,
                        protocolName: parsed.protocolName, definition: parsed.definition)
                } else { order.append(parsed.sourceUrl) }
                batchByURL[parsed.sourceUrl] = (parsed, value)
            } catch { failures.append(.init(index: index, name: fileName ?? "", code: error.localizedDescription)) }
        }
        let saves = order.compactMap { batchByURL[$0] }
        let imported = try saves.map { try Self.hints(Self.source($0.item), value: $0.value) }
        if !saves.isEmpty {
            try await database.transaction { db in
                try db.commitOwnerRevision(NovelSourceRepository.owner, expectedRevision: expectedRevision)
                for (item, value) in saves {
                    if let old = byURL[item.sourceUrl] { try NovelSourceRepository.require(old, db) }
                    try NovelSourceRepository.save(item, definition: true, db, parsedDefinition: value)
                }
            }
            await notifySettingsChanged(.novelSources(sections: ["sources"], sources: saves.map(\.item.installationId)))
        }
        return .init(sources: imported, failures: failures)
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
        guard var value = try? RuntimeJSON.decode(Data(text.utf8)) else {
            return try text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(decodeDefinition)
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
        else { throw NovelError.invalidInput("UNSUPPORTED_PROTOCOL") }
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
        func flag(_ key: String, _ fallback: Bool) -> Bool {
            let item = value[key]
            if item == .null { return fallback }
            return !["false", "0", ""].contains(NovelSourceDraft.text(item).lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return .init(installationId: old?.id ?? UUID().uuidString.lowercased(), revision: (old?.revision ?? 0) + 1,
            name: name.isEmpty ? sourceURL : name, sourceUrl: sourceURL, group: value["bookSourceGroup"].string ?? old?.group ?? "", order: sort,
            enabled: flag("enabled", old?.enabled ?? true), enabledExplore: flag("enabledExplore", old?.enabledExplore ?? (family == "qysg" || value["exploreUrl"] != .null)),
            protocolName: family, definition: String(decoding: try RuntimeJSON.encode(value), as: UTF8.self))
    }
    private static func source(_ item: ExportedNovelSourceItem) -> NovelSource {
        .init(installationId: item.installationId, revision: item.revision, name: item.name, sourceUrl: item.sourceUrl, group: item.group,
            order: item.order, enabled: item.enabled, enabledExplore: item.enabledExplore, protocol: item.protocolName, actions: [])
    }
    private static func exported(_ source: NovelSource, definition: String) -> ExportedNovelSourceItem {
        .init(installationId: source.id, revision: source.revision, name: source.name, sourceUrl: source.sourceUrl, group: source.group,
            order: source.order, enabled: source.enabled, enabledExplore: source.enabledExplore, protocolName: source.protocol, definition: definition)
    }
    private static func hints(_ source: NovelSource, definition: String) throws -> NovelSource {
        try hints(source, value: RuntimeJSON.decode(Data(definition.utf8)))
    }
    private static func hints(_ source: NovelSource, value: RuntimeValue) throws -> NovelSource {
        func has(_ key: String) -> Bool { value[key] != .null && value[key] != .string("") && value[key] != .object([:]) }
        var source = source
        source.actions = ["image", "loginStatus"]
        if source.protocol == "qysg" { source.actions += ["search", "exploreKinds", "explore", "bookInfo", "toc", "content", "login"] }
        else {
            if has("searchUrl") { source.actions.append("search") }
            if has("exploreUrl") { source.actions += ["exploreKinds", "explore"] }
            for (key, action) in [("ruleBookInfo", "bookInfo"), ("ruleToc", "toc"), ("ruleContent", "content")] { if has(key) { source.actions.append(action) } }
            if has("loginUrl") || has("loginUi") { source.actions.append("login") }
            if case .string(let action) = value["ruleContent"]["payAction"], !action.isEmpty { source.actions.append("payAction") }
        }
        source.hasExplore = source.protocol == "qysg" || has("exploreUrl")
        return source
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
                "protocol": source.protocolName,
                "definition": try JSONObject.decodeValue(Data(source.definition.utf8)),
            ]
        }
        return novelSourcesJSON
    }
    public func importTransferFields(_ sourcesArr: [Any]) async throws {
            var items: [ExportedNovelSourceItem] = []
            for (idx, raw) in sourcesArr.enumerated() {
                guard let obj = JSONObject.dict(raw), let defVal = obj["definition"] else { continue }
                let defText: String
                guard defVal is JSONObject.Fields else { continue }
                defText = String(decoding: try JSONObject.encode(defVal), as: UTF8.self)
                guard !defText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let id = JSONObject.str(obj["installationId"]) ?? ""
                let name = JSONObject.str(obj["name"]) ?? ""
                let url = JSONObject.str(obj["sourceUrl"]) ?? ""
                let grp = JSONObject.str(obj["group"]) ?? ""
                let ord: Double
                if let rawOrder = obj["order"] {
                    guard let number = rawOrder as? JSONNumber,
                          let order = Double(number.literal), order.isFinite else {
                        throw NovelError.invalidInput("书源排序无效")
                    }
                    ord = order
                } else {
                    ord = Double(idx)
                }
                let en = JSONObject.bool(obj["enabled"]) ?? true
                let exp = JSONObject.bool(obj["enabledExplore"]) ?? true
                let proto = JSONObject.str(obj["protocol"]) ?? ""
                items.append(ExportedNovelSourceItem(
                    installationId: id,
                    revision: 1,
                    name: name,
                    sourceUrl: url,
                    group: grp,
                    order: ord,
                    enabled: en,
                    enabledExplore: exp,
                    protocolName: proto,
                    definition: defText
                ))
            }
            try await replaceAllDefinitions(items)
    }
}
