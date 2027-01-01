import Foundation
import Combine
import MeowRuntime

public struct FilmAvailableSourceItem: Equatable, Sendable {
    public let sourceKey: String
    public let installationID: String
    public let siteID: String
    public let name: String
    public let enabled: Bool
    public let searchable: Bool
    public let live: Bool
}

public struct FilmTargetMeta: Equatable, Sendable {
    public let targetID: String
    public let title: String
    public let poster: String
    public let kind: String?
    public let year: Int?
    public let tmdbKind: String?
    public let tmdbID: Int?
}

public struct FilmTMDBSearchCandidate: Equatable, Sendable {
    public let targetID: String
    public let title: String
    public let originalTitle: String
    public let poster: String
    public let kind: String
    public let year: Int?
    public let tmdbID: Int
}

public struct FilmSiteSearchCandidate: Equatable, Sendable {
    public let sourceKey: String
    public let sourceName: String
    public let detailID: FilmPlaybackIdentifier
    public let title: String
    public let remark: String
    public let poster: String
}

public struct FilmPlaybackLibraryMetadata: Equatable, Sendable {
    public var sourceNames: [String: String] = [:]
    public var availableSources: [FilmAvailableSourceItem] = []
    public var targets: [String: FilmTargetMeta] = [:]
    public static let empty = FilmPlaybackLibraryMetadata()
}

/// Native preference drafts and a read-only presentation of the Node-owned
/// business library. Matching facts and business history remain in Node.
@MainActor
public final class FilmPlaybackSettingsModel: ObservableObject {
    @Published public private(set) var preferences: FilmPlaybackPreferences?
    @Published public private(set) var draft: FilmPlaybackPreferences?
    @Published public private(set) var library: FilmPlaybackLibrary?
    @Published public private(set) var libraryMeta = FilmPlaybackLibraryMetadata.empty
    @Published public private(set) var busy = false
    @Published public private(set) var preferencesBusy = false
    public let libraryDidMutate = PassthroughSubject<Void, Never>()
    private var preferencesWaiters: [CheckedContinuation<Void, Never>] = []
    private var libraries: [(FilmPlaybackLibrary.Area, FilmPlaybackLibrary)] = []
    private var dirtyLibraries: [FilmPlaybackLibrary.Area] = []
    private let transport: FilmPlaybackTransport
    private let settingsRepository: FilmSettingsRepository
    public var playbackSnapshot: (@MainActor () -> FilmPlaybackSnapshot?)?

    public init(transport: FilmPlaybackTransport, settingsRepository: FilmSettingsRepository) {
        self.transport = transport; self.settingsRepository = settingsRepository
    }

    public func loadPreferences() async throws {
        if draft != nil, !preferencesBusy { return }
        try beginPreferences(); defer { finishPreferences() }
        try await reloadPreferences()
    }

    public func reloadAfterImport() async throws {
        if preferencesBusy { await withCheckedContinuation { preferencesWaiters.append($0) } }
        draft = nil
        try await loadPreferences()
    }

    func reloadPreferences() async throws {
        let record = try await settingsRepository.readPreferences().value
        let value = record ?? .defaults
        try Task.checkCancellation()
        if preferences != value { preferences = value }
        if draft == nil { draft = value }
    }


    public func loadLibrary(area: FilmPlaybackLibrary.Area = .manual, force: Bool = false) async throws {
        if !force, let cached = libraries.first(where: { $0.0 == area })?.1, !dirtyLibraries.contains(where: { $0 == area }) {
            library = cached
            return
        }
        try begin(); defer { busy = false }
        var parameters: RuntimeObject = [:]
        if area == .manual { parameters["historyTargetLimit"] = .number(200); parameters["includeFavorites"] = .bool(true) }
        let page = try await transport.call("library.get", parameters: .object(parameters)).filmRequiredObject()
        try Task.checkCancellation()
        libraryMeta = Self.parseMetadata(page)
        let value = try FilmPlaybackLibrary(.object(page), area: area)
        cache(value, area: area)
        dirtyLibraries.removeAll { $0 == area }
        library = value
    }

    public func notifyLibraryMutated() {
        dirtyLibraries = [.manual, .blocks]
        libraryDidMutate.send()
    }

    public func edit(_ transform: (inout FilmPlaybackPreferences) -> Void) {
        guard !preferencesBusy, var draft else { return }
        transform(&draft); self.draft = draft
    }

    public enum Group: Sendable { case ruleOrder, panOrder, keywords, siteClean, autoPrepare }
    public func restoreDraft(_ group: Group) {
        edit {
            switch group {
            case .ruleOrder: $0.ruleOrder = FilmPlaybackPreferences.defaults.ruleOrder
            case .panOrder: $0.panOrder = FilmPlaybackPreferences.defaults.panOrder
            case .keywords: $0.keywords = FilmPlaybackPreferences.defaults.keywords
            case .siteClean: $0.siteCleanKeywords = FilmPlaybackPreferences.defaults.siteCleanKeywords
            case .autoPrepare: $0.iosAutoPrepare = FilmPlaybackPreferences.defaults.iosAutoPrepare
            }
        }
    }

    public func setHistoryFastStart(_ enabled: Bool) async throws {
        let saved = try await settingsRepository.updatePreferences { current in
            var next = current ?? .defaults
            next.historyFastStart = enabled
            return next
        }
        preferences = saved.value
        draft?.historyFastStart = saved.value.historyFastStart
    }

    public func savePreferences() async throws {
        guard let draft else { throw FilmPlaybackError(code: "INVALID_REQUEST") }
        try beginPreferences(); defer { finishPreferences() }
        let normalized = try Self.normalize(draft)
        let savedRecord = try await settingsRepository.updatePreferences { current in
            let currentPrefs = current ?? .defaults
            // The settings form does not own the independently saved directory view.
            var merged = normalized
            merged.metadataViewProvider = currentPrefs.metadataViewProvider
            return merged
        }
        let saved = savedRecord.value
        // The native CAS is the publication boundary, not a runtime receipt.
        preferences = saved; self.draft = saved
    }

    static func trimInput(_ value: String) -> String { FilmInputWhitespace.trim(value) }

    nonisolated private static func normalize(_ draft: FilmPlaybackPreferences) throws -> FilmPlaybackPreferences {
        guard Set(draft.ruleOrder).count == draft.ruleOrder.count,
              draft.ruleOrder.count == FilmPreferenceDimension.allCases.count,
              Set(draft.panOrder).count == draft.panOrder.count else {
            throw FilmPlaybackError(code: "INVALID_PREFERENCES")
        }
        var panOrder = draft.panOrder
        panOrder += FilmPanProvider.allCases.filter { !panOrder.contains($0) }
        func normalizeStrings(_ rows: [String]) throws -> [String] {
            let items = rows.map(FilmInputWhitespace.trim)
            guard !items.contains(where: \.isEmpty),
                  Set(items.map { Data($0.lowercased().utf8) }).count == items.count else {
                throw FilmPlaybackError(code: "INVALID_PREFERENCES")
            }
            return items
        }
        return FilmPlaybackPreferences(
            ruleOrder: draft.ruleOrder,
            panOrder: panOrder,
            keywords: try normalizeStrings(draft.keywords),
            siteCleanKeywords: try normalizeStrings(draft.siteCleanKeywords),
            iosAutoPrepare: draft.iosAutoPrepare,
            historyFastStart: draft.historyFastStart,
            metadataViewProvider: draft.metadataViewProvider
        )
    }

    public func saveManual(_ item: FilmManualMatch) async throws {
        try begin(); defer { busy = false }
        let result = try await transport.call("manual.update", parameters: .object([
            "action": .string("save"), "item": .object(item.value),
        ]))
        guard let values = result.filmArray else { throw FilmPlaybackError.invalidResponse }
        let saved = try FilmPlaybackLibrary.items(values, kind: "manual", transform: FilmManualMatch.init)
        if library?.area == .manual { library?.manual = saved; if let library { cache(library, area: .manual) } }
        dirtyLibraries.removeAll { $0 == .manual }
        try await refreshLibraryMetadata()
    }

    public func removeManual(id: String) async throws {
        try begin(); defer { busy = false }
        let result = try await transport.call("manual.update", parameters: .object([
            "action": .string("remove"), "id": .string(id),
        ]))
        guard let values = result.filmArray else { throw FilmPlaybackError.invalidResponse }
        let saved = try FilmPlaybackLibrary.items(values, kind: "manual", transform: FilmManualMatch.init)
        if library?.area == .manual { library?.manual = saved; if let library { cache(library, area: .manual) } }
        dirtyLibraries.removeAll { $0 == .manual }
        try await refreshLibraryMetadata()
    }

    public func removeBlock(_ block: FilmPlaybackBlock? = nil) async throws {
        var fields: RuntimeObject = ["kind": .string("blocks")]
        fields["block"] = block.map { .object($0.value) }
        try await remove(fields)
    }

    public func removeBlocks(targetID: String) async throws {
        let fields: RuntimeObject = ["kind": .string("blocks"), "targetId": .string(targetID)]
        try await remove(fields)
    }

    public func removeManuals(targetID: String) async throws {
        try begin(); defer { busy = false }
        let result = try await transport.call("manual.update", parameters: .object([
            "action": .string("removeTarget"), "targetId": .string(targetID),
        ]))
        guard let values = result.filmArray else { throw FilmPlaybackError.invalidResponse }
        let saved = try FilmPlaybackLibrary.items(values, kind: "manual", transform: FilmManualMatch.init)
        if library?.area == .manual { library?.manual = saved; if let library { cache(library, area: .manual) } }
        dirtyLibraries.removeAll { $0 == .manual }
        try await refreshLibraryMetadata()
    }

    public func setManualEnabled(_ item: FilmManualMatch, enabled: Bool) async throws {
        var updated = item
        updated.value["enabled"] = .bool(enabled)
        try await saveManual(updated)
    }

    public func searchTMDBTargets(query: String) async throws -> [FilmTMDBSearchCandidate] {
        let result: RuntimeValue
        do {
            result = try await transport.call("data.metadata.entry", parameters: .object([
                "provider": .string("tmdb"), "path": .string("/3/search/multi"),
                "query": .object(["query": .string(query), "page": .number(1)]), "imageSize": .string("w500"),
            ]))
        } catch let error as FilmPlaybackError where error.code == "NOT_CONFIGURED" {
            throw FilmPlaybackError(code: error.code, detail: "未配置 TMDB 接口")
        }
        guard let entries = result.filmObject?["value"]?.filmObject?["results"]?.filmArray else { throw FilmPlaybackError.invalidResponse }
        return try entries.compactMap { entry in
            guard let card = entry.filmObject?["card"]?.filmObject else { return nil }
            let target = try card.filmString("targetId")
            let title = try card.filmString("title")
            let tmdb = card["tmdb"]?.filmObject
            let id = tmdb?["id"]?.filmInteger ?? 0
            let kind = tmdb?["kind"]?.filmText ?? card["kind"]?.filmText ?? "movie"
            return FilmTMDBSearchCandidate(targetID: target, title: title,
                originalTitle: card["originalTitle"]?.filmText ?? title, poster: card["poster"]?.filmText ?? "",
                kind: kind, year: card["year"]?.filmInteger, tmdbID: Int(id))
        }
    }

    public func searchSiteDetails(sourceKey: String, query: String, page: Int = 1) async throws -> (items: [FilmSiteSearchCandidate], hasMore: Bool) {
        let result = try await transport.call("source.search", parameters: .object([
            "sourceKey": .string(sourceKey), "query": .string(query), "page": .number(Double(page)),
        ]))
        let fields = try result.filmRequiredObject()
        let name = fields["sourceName"]?.filmText ?? displaySourceName(for: sourceKey)
        let items = try fields.filmArray("items").compactMap { raw -> FilmSiteSearchCandidate? in
            let item = try raw.filmRequiredObject()
            guard let rawID = item["detailId"] else { throw FilmPlaybackError.invalidResponse }
            return FilmSiteSearchCandidate(sourceKey: sourceKey, sourceName: name,
                detailID: try FilmPlaybackIdentifier(rawID), title: try item.filmString("title"),
                remark: item["remark"]?.filmText ?? "", poster: item["poster"]?.filmText ?? "")
        }
        return (items, fields["hasMore"] == .bool(true))
    }

    public func displayTarget(for targetID: String) -> String {
        if let title = libraryMeta.targets[targetID]?.title, !title.isEmpty { return title }
        if let title = library?.manual.first(where: { $0.targetID == targetID })?.value["title"]?.filmText, !title.isEmpty { return title }
        return targetID.replacingOccurrences(of: "^(work:|tmdb:)", with: "", options: .regularExpression)
    }

    public func displaySourceName(for sourceKey: String) -> String {
        if let name = libraryMeta.sourceNames[sourceKey], !name.isEmpty { return name }
        if let name = libraryMeta.availableSources.first(where: { $0.sourceKey == sourceKey })?.name, !name.isEmpty { return name }
        return "已移除站点"
    }

    public func displayBlockLine(_ lineID: FilmPlaybackIdentifier?) -> String {
        guard let lineID else { return "全部线路" }
        let raw = lineID.display
        return ["baidu": "百度网盘", "quark": "夸克网盘", "uc": "UC网盘", "tianyi": "天翼云盘", "yidong": "移动云盘"][raw.lowercased()] ?? raw
    }

    private static func parseMetadata(_ fields: RuntimeObject) -> FilmPlaybackLibraryMetadata {
        var value = FilmPlaybackLibraryMetadata.empty
        if let namesValue = fields["sourceNames"], case .object(let names) = namesValue {
            for (key, rawName) in names {
                if let name = rawName.filmText { value.sourceNames[key] = name }
            }
        }
        value.availableSources = (fields["availableSources"]?.filmArray ?? []).compactMap { raw in
            guard let item = raw.filmObject,
                  let key = item["sourceKey"]?.filmText, let name = item["name"]?.filmText else { return nil }
            return FilmAvailableSourceItem(sourceKey: key, installationID: item["installationId"]?.filmText ?? "",
                siteID: item["siteId"]?.filmText ?? "", name: name, enabled: item["enabled"] == .bool(true),
                searchable: item["searchable"] == .bool(true), live: item["live"] == .bool(true))
        }
        if let targetsValue = fields["targets"], case .object(let targets) = targetsValue {
            for (targetID, raw) in targets {
                guard let item = raw.filmObject, let title = item["title"]?.filmText else { continue }
                let tmdb = item["tmdb"]?.filmObject
                value.targets[targetID] = FilmTargetMeta(targetID: item["targetId"]?.filmText ?? targetID, title: title,
                    poster: item["poster"]?.filmText ?? "", kind: item["kind"]?.filmText, year: item["year"]?.filmInteger,
                    tmdbKind: tmdb?["kind"]?.filmText, tmdbID: tmdb?["id"]?.filmInteger)
            }
        }
        return value
    }

    public func clearMetadataCache(_ scope: FilmMetadataCacheScope) async throws {
        try begin(); defer { busy = false }
        // Both invalidations settle before this operation publishes a result.
        let results = await withTaskGroup(of: Result<Void, Error>.self) { group in
            for provider in scope.providers {
                group.addTask { [transport] in
                    do {
                        _ = try await transport.call("data.invalidate", parameters: .object(["domain": .string(provider)]))
                        return .success(())
                    } catch { return .failure(error) }
                }
            }
            var results: [Result<Void, Error>] = []
            for await result in group { results.append(result) }
            return results
        }
        for result in results {
            do { try result.get() }
            catch { if FilmPlaybackError.isCancelled(error) { throw CancellationError() }; throw error }
        }
    }

    private func remove(_ fields: RuntimeObject) async throws {
        try begin(); defer { busy = false }
        let response = try await transport.call("library.remove", parameters: .object(fields))
        if let metadata = response.filmObject { libraryMeta = Self.parseMetadata(metadata) }
        else { try await refreshLibraryMetadata() }
        let value = try FilmPlaybackLibrary(response, area: .blocks)
        cache(value, area: .blocks)
        dirtyLibraries.removeAll { $0 == .blocks }
        library = value
    }

    private func refreshLibraryMetadata() async throws {
        let result = try await transport.call("library.get", parameters: .object([
            "historyTargetLimit": .number(200), "includeFavorites": .bool(true),
        ]))
        libraryMeta = Self.parseMetadata(try result.filmRequiredObject())
    }

    private func cache(_ value: FilmPlaybackLibrary, area: FilmPlaybackLibrary.Area) {
        if let index = libraries.firstIndex(where: { $0.0 == area }) { libraries[index] = (area, value) }
        else { libraries.append((area, value)) }
    }

    private func begin() throws {
        guard !busy else { throw FilmPlaybackError(code: "BUSY") }
        try Task.checkCancellation()
        busy = true
    }

    private func beginPreferences() throws {
        guard !preferencesBusy else { throw FilmPlaybackError(code: "BUSY") }
        try Task.checkCancellation()
        preferencesBusy = true
    }

    private func finishPreferences() {
        preferencesBusy = false
        let waiters = preferencesWaiters
        preferencesWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

public enum FilmMetadataCacheScope: String, CaseIterable, Sendable {
    case douban, tmdb, both
    public var title: String {
        switch self {
        case .douban: return "清空豆瓣缓存"
        case .tmdb: return "清空 TMDB 缓存"
        case .both: return "清空豆瓣与 TMDB 缓存"
        }
    }
    var providers: [String] { self == .both ? ["douban", "tmdb"] : [rawValue] }
}
