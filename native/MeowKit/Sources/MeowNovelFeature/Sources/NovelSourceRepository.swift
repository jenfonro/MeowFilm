import Foundation
import MeowStorage
import MeowRuntime

enum NovelSourceRepository {
    static let owner = "novel.sources"
    static func list(_ db: SQLiteConnection) throws -> [NovelSource] {
        try db.query("SELECT installation_id,revision,name,source_url,source_group,sort_order,enabled,enabled_explore,protocol FROM novel_sources ORDER BY sort_order,position,installation_id") { c in
            NovelSource(installationId: try c.text(0), revision: try c.integer(1), name: try c.text(2),
                sourceUrl: try c.text(3), group: try c.text(4), order: try c.double(5), enabled: try c.bool(6),
                enabledExplore: try c.bool(7), protocol: try c.text(8), actions: [])
        }
    }
    static func capabilityHints(_ source: NovelSource, _ db: SQLiteConnection) throws -> NovelSource {
        let kind = try db.queryOne("SELECT kind FROM novel_source_definition_nodes WHERE installation_id=? AND node_id=0", [.text(source.id)]) { try $0.text(0) }
        guard kind == "object" else { throw NovelError.corruptStorage }
        let entries = try db.query("SELECT prop_key,kind,text_value FROM novel_source_definition_nodes WHERE installation_id=? AND parent_id=0", [.text(source.id)]) { c in
            (try c.text(0), try c.text(1), try c.optionalText(2))
        }
        let keys = Set(entries.filter { $0.1 != "null" && ($0.1 != "text" || $0.2?.isEmpty == false) }.map { $0.0 })
        var source = source
        source.actions = ["image", "loginStatus"]
        if source.protocol == "qysg" { source.actions += ["search", "exploreKinds", "explore", "bookInfo", "toc", "content", "login"] }
        else {
            if keys.contains("searchUrl") { source.actions.append("search") }
            if keys.contains("exploreUrl") { source.actions += ["exploreKinds", "explore"] }
            for (key, action) in [("ruleBookInfo", "bookInfo"), ("ruleToc", "toc"), ("ruleContent", "content")] { if keys.contains(key) { source.actions.append(action) } }
            if keys.contains("loginUrl") || keys.contains("loginUi") { source.actions.append("login") }
            let pay = try db.queryOne("SELECT 1 FROM novel_source_definition_nodes p JOIN novel_source_definition_nodes c ON c.installation_id=p.installation_id AND c.parent_id=p.node_id WHERE p.installation_id=? AND p.parent_id=0 AND p.prop_key='ruleContent' AND c.prop_key='payAction' AND c.kind='text' AND length(c.text_value)>0 LIMIT 1", [.text(source.id)]) { _ in true } == true
            if pay { source.actions.append("payAction") }
        }
        source.hasExplore = source.protocol == "qysg" || keys.contains("exploreUrl")
        return source
    }
    static func definition(_ id: String, _ db: SQLiteConnection) throws -> String {
        do {
            let rows = try db.query("SELECT \(SQLiteValueTree.selectColumns) FROM novel_source_definition_nodes WHERE installation_id=? ORDER BY node_id", [.text(id)]) {
                try SQLiteValueTree.readNodeRow($0)
            }
            let value = try RuntimeValue(storageTree: SQLiteValueTree.decode(rows))
            guard case .object = value else { throw NovelError.corruptStorage }
            return String(decoding: try RuntimeJSON.encode(value), as: UTF8.self)
        } catch { throw NovelError.corruptStorage }
    }
    static func require(_ source: NovelSource, _ db: SQLiteConnection) throws {
        let revision = try db.queryOne("SELECT revision FROM novel_sources WHERE installation_id=?", [.text(source.id)]) { try $0.integer(0) }
        guard revision == source.revision else { throw SQLiteStorageError.conflict }
    }
    static func save(_ item: ExportedNovelSourceItem, definition: Bool, _ db: SQLiteConnection, parsedDefinition: RuntimeValue? = nil) throws {
        let duplicate = try db.queryOne("SELECT installation_id FROM novel_sources WHERE source_url=? AND installation_id<>? LIMIT 1", [.text(item.sourceUrl), .text(item.installationId)]) { try $0.text(0) }
        guard duplicate == nil else { throw NovelError.invalidInput("SOURCE_INTEGRITY") }
        let position = try db.queryOne("SELECT position FROM novel_sources WHERE installation_id=?", [.text(item.installationId)]) { try $0.integer(0) }
            ?? db.queryOne("SELECT COALESCE(MAX(position)+1,0) FROM novel_sources") { try $0.integer(0) }!
        try db.upsert("novel_sources", columns: ["installation_id", "position", "revision", "name", "source_url", "source_group", "sort_order", "enabled", "enabled_explore", "protocol"],
            values: [.text(item.installationId), .integer(position), .integer(item.revision), .text(item.name), .text(item.sourceUrl), .text(item.group), .real(item.order), .bool(item.enabled), .bool(item.enabledExplore), .text(item.protocolName)], key: ["installation_id"])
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
