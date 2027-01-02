import Foundation
import MeowRuntime
import MeowUI

struct CatFilmCategoryDescriptor: Sendable {
    let id: String
    let title: String
    let filterRows: [FilmCategoryFilter]
    let cat: FilmCatSource
    let video: FilmVideoSource
}

struct CatFilmHomeSource: Sendable {
    struct Home: Sendable {
        let sections: [FilmHomeSection]
        let categories: [CatFilmCategoryDescriptor]
        let error: FilmHomeError?
    }

    private let transport: CatScriptTransport
    static let previewCount = 6

    init(connection: @escaping @Sendable () async throws -> RuntimeHTTPClient) {
        transport = CatScriptTransport(connectionProvider: connection)
    }

    func loadHome(cat: FilmCatSource, video: FilmVideoSource,
                  canSchedule: @escaping @MainActor @Sendable () -> Bool) async throws -> Home {
        let fields = try await invoke("home", cat: cat, video: video)
        let filters = fields["filters"]?.filmObject
        let categories: [CatFilmCategoryDescriptor] = (fields["class"]?.filmArray ?? []).compactMap { row in
            guard let id = row["type_id"].filmScalar, let title = row["type_name"].filmText else {
                return nil
            }
            return CatFilmCategoryDescriptor(id: id, title: title, filterRows: filterRows(filters?[id]),
                                             cat: cat, video: video)
        }
        var recommendations = fields["list"]?.filmArray ?? []
        var error: FilmHomeError?
        if recommendations.isEmpty, video.actions.contains("homeVod") {
            guard await canSchedule() else { throw CancellationError() }
            let result = try await invoke("homeVod", cat: cat, video: video)
            guard let list = result["list"]?.filmArray else { throw FilmHomeError.invalidResponse }
            recommendations = list
        }
        var sections: [FilmHomeSection] = []
        if !recommendations.isEmpty {
            sections.append(FilmHomeSection(id: "recommend", title: "推荐", items: items(recommendations, video: video)))
        }
        let previews = try await withThrowingTaskGroup(of: (Int, Result<[FilmItem], FilmHomeError>).self) { group in
            for (index, category) in categories.prefix(Self.previewCount).enumerated() {
                group.addTask {
                    guard await canSchedule() else { throw CancellationError() }
                    do {
                        let page = try await loadCategory(category, filters: [:], page: 1)
                        return (index, .success(Array(page.items.prefix(12))))
                    } catch let failure as FilmHomeError {
                        return (index, .failure(failure))
                    }
                }
            }
            var pages: [Int: [FilmItem]] = [:]
            for try await (index, result) in group {
                switch result {
                case .success(let items): pages[index] = items
                case .failure(let failure): error = error ?? failure
                }
            }
            return pages
        }
        for (index, category) in categories.enumerated() {
            sections.append(FilmHomeSection(id: category.id, title: category.title, items: previews[index] ?? []))
        }
        return Home(sections: sections, categories: categories, error: error)
    }

    func loadCategory(_ category: CatFilmCategoryDescriptor, filters: [String: String], page: Int) async throws -> FilmCategoryPage {
        let active = filters.filter { !$0.value.isEmpty }
        let fields = try await invoke("category", cat: category.cat, video: category.video, payload: [
            "id": .string(category.id), "page": .string(String(page)), "filter": .bool(!active.isEmpty),
            "filters": .object(RuntimeObject(active.mapValues(RuntimeValue.string)))
        ])
        guard let list = fields["list"]?.filmArray else { throw FilmHomeError.invalidResponse }
        let videos = items(list, video: category.video)
        let current = fields["page"]?.filmScalar.flatMap(Int.init) ?? page
        let count = fields["pagecount"]?.filmScalar.flatMap(Int.init)
        let hasMore = count.map { current < $0 } ?? !videos.isEmpty
        return FilmCategoryPage(items: videos, nextOffset: hasMore ? current + 1 : nil)
    }

    private func invoke(_ operation: String, cat: FilmCatSource, video: FilmVideoSource,
                        payload: RuntimeObject = [:]) async throws -> RuntimeObject {
        guard cat.canDetect else { throw FilmHomeError.runtime(code: "NOT_READY") }
        do {
            var result = try await transport.call("invoke", [
                "installationId": .string(cat.installationId), "generation": .number(Double(cat.generation)),
                "siteId": .string(video.key.siteKey), "operation": .string(operation), "payload": .object(payload)
            ])
            if case .string(let json) = result { result = try RuntimeJSON.decode(Data(json.utf8)) }
            guard let fields = result.filmObject else { throw FilmHomeError.invalidResponse }
            return fields
        } catch let error as FilmSourceError {
            throw FilmHomeError.runtime(code: error.code)
        } catch is RuntimeJSONError {
            throw FilmHomeError.invalidResponse
        }
    }

    private func filterRows(_ value: RuntimeValue?) -> [FilmCategoryFilter] {
        (value?.filmArray ?? []).compactMap { row in
            guard let key = row["key"].filmText, let title = row["name"].filmText,
                  let options = row["value"].filmArray else { return nil }
            let tags: [FilterTag] = options.compactMap { option in
                guard let id = option["v"].filmScalar, let name = option["n"].filmText else {
                    return nil
                }
                return FilterTag(id: id, title: name)
            }
            return FilmCategoryFilter(id: key, title: title, options: tags)
        }
    }

    private func items(_ list: [RuntimeValue], video: FilmVideoSource) -> [FilmItem] {
        let sourceKey = "\(video.key.installationId):\(video.key.siteKey)"
        var seen = Set<FilmItemIdentity>()
        return list.compactMap { row in
            guard let name = row["vod_name"].filmText else { return nil }
            guard let vodID = try? FilmPlaybackIdentifier(row["vod_id"]) else { return nil }
            let poster = row["vod_pic"].filmText ?? ""
            let remark = row["vod_remarks"].filmText ?? ""
            let ref = FilmSiteEntryRef(sourceKey: sourceKey, installationId: video.key.installationId,
                siteKey: video.key.siteKey, detailId: vodID, rawTitle: name, remark: remark, poster: poster)
            let entry = FilmEntry(targetId: FilmWorkIdentity.workTargetID(keyword: name), keyword: name, title: name,
                poster: poster, textBadge: remark, siteLabel: video.name, siteEntry: ref)
            let item = FilmItem(sourceID: sourceKey, id: vodID.display, title: name,
                posterURL: poster.isEmpty ? nil : URL(string: poster), subtitle: remark, entry: entry)
            return seen.insert(item.identity).inserted ? item : nil
        }
    }
}
