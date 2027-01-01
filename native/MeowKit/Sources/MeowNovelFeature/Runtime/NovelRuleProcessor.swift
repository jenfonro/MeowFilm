import Foundation
import MeowRuntime

public struct NovelSourceCandidateMatch: Equatable, Sendable {
    public var installationId: String
    public var bookUrl: String
    public var identityName: String
    public var identityAuthor: String
    public var identityKey: String
    public var sameBook: Bool
    public var sameSource: Bool
    public var needsConfirmation: Bool
}

public struct NovelSourceCandidatesResult: Equatable, Sendable {
    public var targetName: String
    public var targetAuthor: String
    public var targetKey: String
    public var candidates: [NovelSourceCandidateMatch]
}

/// Borrows the novel runtime owner. Node executes pure rules; closing this
/// consumer drains its accepted calls.
public actor NovelRuleProcessor {
    private let runtime: NovelRuntime
    private var pending: [UUID: Task<RuntimeValue, Error>] = [:]
    private var closed = false
    private var closing: Task<Void, Never>?
    public init(runtime: NovelRuntime) { self.runtime = runtime }
    public func invoke(_ fields: [String: RuntimeValue]) async throws -> RuntimeValue {
        guard !closed else { throw NovelError.closed }
        try Task.checkCancellation()
        let request = RuntimeValue.object(["request": .object(RuntimeObject(fields))])
        let id = UUID(), runtime = runtime
        let task = Task { try await runtime.call("rules.process", request, timeout: .unlimited) }
        pending[id] = task
        defer { pending[id] = nil }
        let output: RuntimeValue
        do {
            output = try await task.value
        } catch let error as RuntimeHTTPError {
            switch error {
            case .cancelled, .remote("CANCELLED"): throw CancellationError()
            case .closed, .remote("CLOSED"): throw NovelError.runtimeClosed
            case .connectionFailed(let code): throw NovelError.runtimeConnectionFailed(code)
            case .timeout: throw NovelError.ruleExecution("TIMEOUT")
            case .invalidRequest: throw NovelError.ruleExecution("INVALID_REQUEST")
            case .invalidResponse: throw NovelError.invalidResponse
            case .remote(let code): throw NovelError.ruleExecution(code)
            }
        } catch let error as RuntimeLaunchError {
            throw NovelError.runtimeLaunchFailed(error.localizedDescription)
        }
        guard !closed else { throw NovelError.closed }
        return output
    }
    public func identity(_ book: NovelBook) async throws -> String {
        let output = try await invoke(["operation": .string("identity"), "book": book.wire])
        guard let key = output["key"].string, output["name"].string != nil, output["author"].string != nil else { throw NovelError.invalidResponse }
        return key
    }
    public func sourceCandidatesBatch(_ books: [NovelBook], for current: NovelBook) async throws -> NovelSourceCandidatesResult {
        let output = try await invoke([
            "operation": .string("sourceCandidates"),
            "books": .array(books.map(\.wire)),
            "target": current.wire,
        ])
        let target = output["targetIdentity"]
        guard let targetName = target["name"].string,
              let targetAuthor = target["author"].string,
              let targetKey = target["key"].string,
              let list = output["candidates"].array else { throw NovelError.invalidResponse }
        let matches: [NovelSourceCandidateMatch] = try list.map { item in
            let book = item["book"]
            let identity = item["identity"]
            guard let inst = book["installationId"].string,
                  let url = book["bookUrl"].string,
                  let name = identity["name"].string,
                  let author = identity["author"].string,
                  let key = identity["key"].string,
                  let sameBook = item["sameBook"].bool,
                  let sameSource = item["sameSource"].bool,
                  let needsConfirmation = item["needsConfirmation"].bool else { throw NovelError.invalidResponse }
            return NovelSourceCandidateMatch(
                installationId: inst,
                bookUrl: url,
                identityName: name,
                identityAuthor: author,
                identityKey: key,
                sameBook: sameBook,
                sameSource: sameSource,
                needsConfirmation: needsConfirmation
            )
        }
        return NovelSourceCandidatesResult(targetName: targetName, targetAuthor: targetAuthor, targetKey: targetKey, candidates: matches)
    }
    public func sourceCandidates(_ results: [NovelSearchBook], for current: NovelBook) async throws -> [NovelSearchBook] {
        guard !results.isEmpty else { return [] }
        let batch = try await sourceCandidatesBatch(results.flatMap(\.candidates), for: current)
        let matchedKeys = Set(batch.candidates.filter(\.sameBook).map { $0.installationId + "\n" + $0.bookUrl })
        var seen = Set<String>()
        var flattened: [NovelSearchBook] = []
        for group in results {
            for candidate in group.candidates {
                let key = candidate.installationId + "\n" + candidate.bookUrl
                guard matchedKeys.contains(key), seen.insert(key).inserted else { continue }
                flattened.append(NovelSearchBook(book: candidate, candidates: [candidate], groupKey: key))
            }
        }
        return flattened
    }
    public func cleanSearch(text: String, rules: [NovelSearchPurifyRule]) async throws -> String {
        guard !closed else { throw NovelError.closed }
        try Task.checkCancellation()
        guard rules.contains(where: \.isEnabled) else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let output = try await invoke(["operation": .string("cleanSearch"), "text": .string(text),
                                       "rules": try .encoding(rules)])
        guard let cleaned = output["text"].string else { throw NovelError.invalidResponse }
        return cleaned
    }

    public func searchDisplay(query: String, books: [NovelBook], sources: [NovelSource],
                              cleanRules: [NovelSearchPurifyRule], rawMode: Bool, previousPosters: [String: String])
        async throws -> (cards: [NovelSearchCard], lockedPosters: [String: String]) {
        let minimalSources: RuntimeValue = .array(sources.map { .object(["installationId": .string($0.installationId)]) })
        let output = try await invoke([
            "operation": .string("searchDisplay"), "query": .string(query), "books": .array(books.map(\.wire)),
            "sources": minimalSources, "cleanRules": try .encoding(cleanRules),
            "rawMode": .bool(rawMode), "previousPosters": try .encoding(previousPosters)
        ])
        guard let values = output["cards"].array else { throw NovelError.invalidResponse }
        let sourceByID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func book(_ item: RuntimeValue) throws -> NovelBook {
            guard let id = item["installationId"].string, let source = sourceByID[id] else { throw NovelError.invalidResponse }
            return try NovelBook.parse(item, source: source)
        }
        let cards = try values.map { value -> NovelSearchCard in
            guard let key = value["displayKey"].string, let title = value["title"].string,
                  let author = value["author"].string, let poster = value["poster"].string,
                  let badge = value["badge"].string, let subtitle = value["subtitle"].string,
                  let count = value["sourceCount"].number.flatMap(Int.init(exactly:)),
                  let candidates = value["candidates"].array else { throw NovelError.invalidResponse }
            return try .init(displayKey: key, title: title, author: author, poster: poster, badge: badge,
                             subtitle: subtitle, sourceCount: count, primaryBook: book(value["primaryBook"]),
                             candidates: candidates.map(book))
        }
        return (cards, try output["lockedPosters"].decoding([String: String].self))
    }

    public func merge(_ books: [NovelBook], sources: [NovelSource]) async throws -> [NovelSearchBook] {
        let output = try await invoke(["operation": .string("merge"), "books": .array(books.map(\.wire))])
        guard let values = output["books"].array else { throw NovelError.invalidResponse }
        let sourceByID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return try values.map { value in
            func book(_ item: RuntimeValue) throws -> NovelBook {
                guard let id = item["installationId"].string, let source = sourceByID[id] else { throw NovelError.invalidResponse }
                return try NovelBook.parse(item, source: source)
            }
            guard let key = value["groupKey"].string, let candidates = value["candidates"].array else { throw NovelError.invalidResponse }
            return try .init(book: book(value), candidates: candidates.map(book), groupKey: key)
        }
    }
    public func match(_ chapters: [NovelChapter], anchor: NovelAnchor) async throws -> Int? {
        let output = try await invoke(["operation": .string("matchChapter"), "chapters": .array(chapters.map(\.wire)),
                                       "anchor": try .encoding(anchor)])
        guard output["requiresSelection"].bool == false, let index = output["index"].number,
              index >= 0, index < Double(chapters.count) else { return nil }
        return Int(index)
    }
    public func transform(_ content: NovelContent, book: NovelBook, source: NovelSource,
                          rules: [NovelRule], conversion: String) async throws -> NovelContent {
        guard !closed else { throw NovelError.closed }
        try Task.checkCancellation()
        if !rules.contains(where: \.isEnabled) && conversion == "none" {
            return content
        }
        let minimalSource: RuntimeValue = .object([
            "installationId": .string(source.installationId),
            "sourceUrl": .string(source.sourceUrl),
        ])
        let output = try await invoke(["operation": .string("transform"), "title": .string(content.title),
            "blocks": try .encoding(content.blocks), "book": book.wire, "source": minimalSource,
            "rules": try .encoding(rules), "conversion": .string(conversion)])
        guard let title = output["title"].string else { throw NovelError.invalidResponse }
        return try NovelContent(title: title, blocks: output["blocks"].decoding([NovelBlock].self), imageStyle: content.imageStyle)
    }

    public func matchesURL(_ url: String, pattern: String) async throws -> Bool {
        let output = try await invoke(["operation": .string("matchUrl"), "pattern": .string(pattern), "url": .string(url)])
        guard let matched = output.bool else { throw NovelError.invalidResponse }
        return matched
    }

    public func close() async {
        if let closing { await closing.value; return }
        closed = true
        let accepted = Array(pending.values)
        let task = Task { for task in accepted { _ = await task.result } }
        closing = task
        await task.value
    }
}
