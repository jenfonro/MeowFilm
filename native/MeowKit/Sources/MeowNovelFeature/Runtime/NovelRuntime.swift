import Foundation
import MeowContracts
import MeowDebug
import MeowJSON
import MeowRuntime

/// Borrows the App HTTP client. This owner drains its accepted operations,
/// but never shuts down the client used by music and film.
public actor NovelRuntime {
    private let connection: @Sendable () async throws -> RuntimeHTTPClient
    private var pending: [UUID: (operation: String, task: Task<RuntimeValue, Error>)] = [:]
    private var images: [UUID: Task<Data, Error>] = [:]
    private var references: Set<String> = []
    private var releases: [String: Task<RuntimeValue, Error>] = [:]
    private var closing: Task<Void, Error>?
    private var callOwners: [String: UUID] = [:]
    private var activeCalls: Set<UUID> = []
    private var activityHandler: (@Sendable (Bool) -> Void)?
    private var closed = false
    public init(connection: @escaping @Sendable () async throws -> RuntimeHTTPClient) { self.connection = connection }
    func registerCallOwner(_ callId: String, ownerID: UUID) { callOwners[callId] = ownerID }
    func unregisterCallOwner(_ callId: String) { callOwners[callId] = nil }
    func ownerID(forCallId callId: String) -> UUID? { callOwners[callId] }
    public func hasActiveCalls() -> Bool { !activeCalls.isEmpty }
    public func events(sessionID: UUID) async throws -> RuntimeHTTPEvents {
        try await connection().events(moduleID: "source", sessionID: sessionID, after: -1)
    }
    public func setActivityHandler(_ handler: (@Sendable (Bool) -> Void)?) {
        activityHandler = handler; handler?(!activeCalls.isEmpty)
    }
    public func call(_ operation: String, _ parameters: RuntimeValue = .object([:]),
                     timeout: RuntimeCallTimeout = .standard,
                     channel: RuntimeHTTPChannel = .rpc) async throws -> RuntimeValue {
        let releasing = operation == "library.releaseImage"
        let reference = parameters["reference"].string
        if releasing, let reference {
            if let task = releases[reference] { return try await task.value }
            if closed, !references.contains(reference) { throw NovelError.closed }
        }
        guard !closed || releasing else { throw NovelError.closed }
        if !releasing { try Task.checkCancellation() }
        let id = UUID(), connection = connection
        let task = Task {
            let idempotent = operation == "rules.process" || operation == "library.releaseImage" ||
                (operation == "library.invoke" && ["search", "exploreKinds", "explore", "bookInfo", "toc", "content"].contains(parameters["action"].string ?? ""))
            let value = try await runtimeRead(idempotent: idempotent) {
                try await connection().call(module: .source, operation: operation, parameters: parameters,
                                            timeout: timeout, channel: channel)
            }
            // Once HTTP has returned an accepted receipt, the lease must become
            // owned before cancellation or close can discard the caller.
            if operation == "library.image", let reference = value["reference"].string { references.insert(reference) }
            if releasing, value["released"] == .bool(true), let reference {
                references.remove(reference)
            }
            return value
        }
        pending[id] = (operation, task)
        if releasing, let reference { releases[reference] = task }
        if !operation.hasPrefix("web.") { activeCalls.insert(id); activityHandler?(true) }
        defer {
            pending[id] = nil
            // During shutdown, a late image consumer reuses this exact receipt,
            // including failure, rather than starting work after close returned.
            if releasing, !closed, let reference { releases[reference] = nil }
            if activeCalls.remove(id) != nil, activeCalls.isEmpty { activityHandler?(false) }
        }
        let value = try await task.value
        return value
    }
    public func image(_ reference: String) async throws -> Data {
        guard !closed else { throw NovelError.closed }
        let id = UUID(), connection = connection
        let task = Task { try await connection().readSourceImage(reference) }
        images[id] = task; defer { images[id] = nil }
        let value = try await task.value
        return value
    }
    public func close() async throws {
        if let closing { try await closing.value; return }
        closed = true
        let accepted = Array(pending.values), acceptedImages = Array(images.values)
        let task = Task {
            for item in accepted { _ = await item.task.result }
            for task in acceptedImages { _ = await task.result }
            var failed = false
            for reference in Array(references) {
                do {
                    let value = try await call("library.releaseImage", .object(["reference": .string(reference)]))
                    guard value["released"] == .bool(true) else { throw NovelError.invalidResponse }
                } catch { failed = true }
            }
            pending.removeAll(); images.removeAll(); activeCalls.removeAll()
            activityHandler?(false); activityHandler = nil
            if failed { throw NovelError.imageReleaseFailed }
        }
        closing = task; try await task.value
    }
}

public struct NovelExploreKind: Equatable, Sendable {
    public var title: String
    public var url: String
}
public struct NovelImportFailure: Codable, Equatable, Sendable {
    public var index: Int
    public var name: String
    public var code: String
}
public struct NovelImportReceipt: Codable, Sendable {
    public var sources: [NovelSource]
    public var failures: [NovelImportFailure]
}
public struct NovelSourceImportItem: Codable, Sendable {
    public var index: Int
    public var name: String
    public var sourceUrl: String
    public var group: String
    public var `protocol`: String
    public var exists: Bool
    public var definition: String
}
public struct NovelSourceImportPreview: Codable, Sendable {
    public var items: [NovelSourceImportItem]
    public var failures: [NovelImportFailure]
}
public struct NovelCatalog: Sendable {
    public var book: NovelBook
    public var chapters: [NovelChapter]
}
public struct NovelChapterResponse: Sendable {
    public var chapter: NovelChapter
    public var content: NovelContent
}

public struct NovelSourceClient: Sendable {
    public let runtime: NovelRuntime
    public init(runtime: NovelRuntime) { self.runtime = runtime }
    public func invoke(_ source: NovelSource, action: String, payload: RuntimeValue = .object([:])) async throws -> RuntimeValue {
        guard source.enabled else { throw NovelError.noSource }
        var fields: RuntimeObject = ["installationId": .string(source.id),
            "revision": .number(Double(source.revision)), "action": .string(action), "payload": payload]
        let owner = await MainActor.run { NovelWebBroker.currentOwner }
        guard let owner else { return try await runtime.call("library.invoke", .object(fields)) }
        let callId = UUID().uuidString.lowercased()
        fields["callId"] = .string(callId)
        await runtime.registerCallOwner(callId, ownerID: owner)
        defer { Task { await runtime.unregisterCallOwner(callId) } }
        return try await runtime.call("library.invoke", .object(fields))
    }
    public func probe(_ source: NovelSource) async throws -> NovelSourceDetection {
        var fields: RuntimeObject = ["installationId": .string(source.id), "revision": .number(Double(source.revision)),
            "actions": .array(source.actions.map(RuntimeValue.string))]
        let owner = await MainActor.run { NovelWebBroker.currentOwner }
        let callId = UUID().uuidString.lowercased()
        fields["callId"] = .string(callId)
        if let owner { await runtime.registerCallOwner(callId, ownerID: owner) }
        defer { Task { await runtime.unregisterCallOwner(callId) } }
        let value = try await runtime.call("library.probe", .object(fields), timeout: .seconds(180))
        guard let result = value["result"].string, let checkedAt = value["checkedAt"].int64Value, let rawSteps = value["steps"].array else { throw NovelError.invalidResponse }
        let steps = try rawSteps.map { step -> NovelSourceProbeStep in
            guard let operation = step["operation"].string, let status = step["state"].string else { throw NovelError.invalidResponse }
            return NovelSourceProbeStep(operation: operation, state: status, error: step["error"] == .null ? nil : step["error"].string)
        }
        return NovelSourceDetection(result: result, checkedAt: checkedAt, steps: steps)
    }
    public func search(_ source: NovelSource, keyword: String, page: Int) async throws -> [NovelBook] {
        let value = try await invoke(source, action: "search", payload: .object(["keyword": .string(keyword), "page": .number(Double(page))]))
        return try books(value["books"], source: source)
    }
    public func kinds(_ source: NovelSource) async throws -> [NovelExploreKind] {
        let value = try await invoke(source, action: "exploreKinds")
        guard let items = value["kinds"].array else { throw NovelError.invalidResponse }
        let kinds: [NovelExploreKind] = items.compactMap {
            guard case .object = $0 else { return nil }
            let title = $0["title"].string ?? "", url = $0["url"].string ?? ""
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .init(title: title, url: url)
        }
        guard items.isEmpty || !kinds.isEmpty else { throw NovelError.invalidResponse }
        return kinds
    }
    public func explore(_ source: NovelSource, url: String, page: Int) async throws -> [NovelBook] {
        let value = try await invoke(source, action: "explore", payload: .object(["url": .string(url), "page": .number(Double(page))]))
        return try books(value["books"], source: source)
    }
    private func books(_ value: RuntimeValue, source: NovelSource) throws -> [NovelBook] {
        guard let items = value.array else { throw NovelError.invalidResponse }
        let books: [NovelBook] = items.compactMap { item in
            guard let book = try? NovelBook.parse(item, source: source) else { return nil }
            guard !book.bookUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !book.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return book
        }
        guard items.isEmpty || !books.isEmpty else { throw NovelError.invalidResponse }
        return books
    }
    public func detail(_ book: NovelBook, source: NovelSource) async throws -> NovelBook {
        let value = try await invoke(source, action: "bookInfo", payload: payload(book))
        return try NovelBook.parse(value["book"], source: source, id: book.id, fallback: book)
    }
    public func chapters(_ book: NovelBook, source: NovelSource) async throws -> NovelCatalog {
        let value = try await invoke(source, action: "toc", payload: payload(book))
        guard let values = value["chapters"].array else { throw NovelError.invalidResponse }
        let updated = value["book"] == .null ? book : try NovelBook.parse(value["book"], source: source, id: book.id, fallback: book)
        return try .init(book: updated, chapters: values.enumerated().map { try NovelChapter.parse($0.element, index: $0.offset) })
    }
    public func content(_ book: NovelBook, source: NovelSource, chapter: NovelChapter, nextChapterURL: String?) async throws -> NovelChapterResponse {
        var fields = payload(book, chapter: chapter)
        if case .object(var object) = fields {
            object["nextChapterUrl"] = .string(nextChapterURL ?? ""); fields = .object(object)
        }
        let value = try await invoke(source, action: "content", payload: fields)
        guard let blocks = value["blocks"].array else { throw NovelError.invalidResponse }
        let resolved = value["chapter"] == .null ? chapter : try NovelChapter.parse(value["chapter"], index: chapter.index, fallback: chapter)
        return try .init(chapter: resolved, content: .init(title: value["title"].string ?? chapter.name,
            blocks: RuntimeValue.array(blocks).decoding([NovelBlock].self), imageStyle: value["imageStyle"].string ?? ""))
    }
    public func payload(_ book: NovelBook, chapter: NovelChapter? = nil) -> RuntimeValue {
        var fields: RuntimeObject = ["book": book.wire, "bookUrl": .string(book.bookUrl),
                                    "tocUrl": .string(book.tocUrl), "variable": book.variable]
        if let chapter { fields["chapter"] = chapter.wire; fields["chapterUrl"] = .string(chapter.chapterUrl) }
        return .object(fields)
    }
    private static func isReleaseTransportEnded(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let novelError = error as? NovelError, novelError == .closed { return true }
        if let httpError = error as? RuntimeHTTPError {
            switch httpError {
            case .closed, .cancelled, .connectionFailed:
                return true
            default:
                return false
            }
        }
        return false
    }
    public func readImage(source: NovelSource, book: NovelBook, url: String, kind: String) async throws -> Data {
        let receipt = try await runtime.call("library.image", .object(["installationId": .string(source.id),
            "revision": .number(Double(source.revision)), "url": .string(url), "bookUrl": .string(book.bookUrl), "kind": .string(kind)]),
            channel: .image)
        guard let reference = receipt["reference"].string else { throw NovelError.invalidResponse }
        let result: Result<Data, Error>
        do { result = .success(try await runtime.image(reference)) }
        catch { result = .failure(error) }
        let releaseTask = Task {
            try await runtime.call("library.releaseImage", .object(["reference": .string(reference)]), channel: .image)
        }
        let releaseResult = await releaseTask.result
        switch result {
        case .failure(let readError):
            switch releaseResult {
            case .success(let value) where value["released"] == .bool(true):
                break
            case .success:
                DebugRuntime.logError(.novel, sub: "image", event: "release.after_read_error",
                                      error: NovelError.invalidResponse, level: .warn)
            case .failure(let releaseError):
                DebugRuntime.logError(.novel, sub: "image", event: "release.after_read_error",
                                      error: releaseError, level: .warn)
            }
            throw readError
        case .success(let data):
            switch releaseResult {
            case .success(let value) where value["released"] == .bool(true):
                return data
            case .success:
                throw NovelError.imageReleaseFailed
            case .failure(let releaseError):
                if Self.isReleaseTransportEnded(releaseError) {
                    DebugRuntime.logError(.novel, sub: "image", event: "release.transport_ended",
                                          error: releaseError, level: .warn)
                    return data
                }
                throw NovelError.imageReleaseFailed
            }
        }
    }
    public func exportCookies() async throws -> RuntimeValue {
        let value = try await runtime.call("library.exportCookies", .object([:]))
        guard case .array = value["items"] else { throw NovelError.invalidResponse }
        return value["items"]
    }
    @discardableResult
    public func replaceCookies(_ items: RuntimeValue) async throws -> SettingsTransferGroupResult {
        guard case .array = items else { throw NovelError.invalidInput("Cookie 数据无效") }
        let receipt = try await runtime.call("library.replaceCookies", .object(["items": items]))
        guard let applied = receipt["applied"].intValue, let removed = receipt["cleared"].intValue,
              let unchanged = receipt["unchanged"].intValue, let skipped = receipt["skipped"].intValue,
              let mode = receipt["mode"].string else { throw NovelError.invalidResponse }
        return .init(domain: "novel", group: "cookies", applied: applied, removed: removed,
            unchanged: unchanged, unadopted: skipped, explicitlyCleared: mode == "cleared",
            touched: applied + removed > 0)
    }
}

extension NovelSourceClient {
    public func exportCookiesTransferFields() async throws -> Any {
        try JSONObject.decodeValue(RuntimeJSON.encode(try await exportCookies()))
    }
    public func importCookiesTransferFields(_ items: [Any]) async throws -> SettingsTransferGroupResult {
        try await replaceCookies(RuntimeJSON.decode(JSONObject.encode(items)))
    }
}
