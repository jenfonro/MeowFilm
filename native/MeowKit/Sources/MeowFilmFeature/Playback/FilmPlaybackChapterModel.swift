import Combine
import Foundation
import MeowContracts
import MeowRuntime

public struct FilmPlaybackSegment: Equatable, Sendable {
    public enum Kind: String, Sendable { case intro, outro }
    public let kind: Kind
    public let start: Double
    public let end: Double
    public var title: String { kind == .intro ? "跳过片头" : "跳过片尾" }

    public init(kind: Kind, start: Double, end: Double) {
        self.kind = kind; self.start = start; self.end = end
    }
}

@MainActor
public final class FilmPlaybackChapterModel: ObservableObject {
    @Published public private(set) var segments: [FilmPlaybackSegment] = []
    @Published public private(set) var error: FilmPlaybackError?
    private struct Input: Equatable {
        let sessionID: UUID
        let occurrenceID: String
        let chapters: [PlaybackVideoChapter]
    }
    private let transport: FilmPlaybackTransport
    private var input: Input?
    private(set) var task: Task<Void, Never>?

    public init(transport: FilmPlaybackTransport) { self.transport = transport }
    deinit { task?.cancel() }

    public func update(sessionID: UUID?, occurrenceID: String?, chapters: [PlaybackVideoChapter], enabled: Bool) {
        let next: Input?
        if enabled, let sessionID, let occurrenceID {
            next = Input(sessionID: sessionID, occurrenceID: occurrenceID, chapters: chapters)
        } else { next = nil }
        guard next != input else { return }
        let previousTask = task
        previousTask?.cancel()
        input = next
        segments = []; error = nil
        guard let next else {
            task = Task { await previousTask?.value }
            return
        }
        guard !next.occurrenceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              chapters.allSatisfy({ $0.start.isFinite && $0.start >= 0 && $0.end.isFinite && $0.end > $0.start }) else {
            error = .init(code: "INVALID_REQUEST")
            task = Task { await previousTask?.value }
            return
        }
        let transport = transport
        task = Task { [weak self] in
            await previousTask?.value
            guard !Task.isCancelled, let self, self.input == next else { return }
            guard !chapters.isEmpty else { return }
            do {
                let value = try await transport.call("play.chapters", parameters: .object([
                    "sessionId": .string(next.sessionID.uuidString.lowercased()),
                    "occurrenceId": .string(next.occurrenceID),
                    "chapters": .array(chapters.map {
                        .object(["title": .string($0.title), "start": .number($0.start), "end": .number($0.end)])
                    }),
                ]))
                try Task.checkCancellation()
                let result = try Self.decode(value, chapters: chapters)
                guard !Task.isCancelled, self.input == next else { return }
                self.segments = result
            } catch {
                guard !Task.isCancelled, self.input == next else { return }
                if !(error is CancellationError) { self.error = error as? FilmPlaybackError ?? .init(code: "UPSTREAM_ERROR") }
            }
        }
    }

    func invalidate() async {
        input = nil; segments = []; error = nil
        let activeTask = task
        activeTask?.cancel()
        await activeTask?.value
        if input == nil { task = nil }
    }

    func drain() async { await task?.value }

    private static func decode(_ value: RuntimeValue, chapters: [PlaybackVideoChapter]) throws -> [FilmPlaybackSegment] {
        let fields = try value.filmRequiredObject()
        let rows = try fields.filmArray("segments")
        guard rows.count <= chapters.count else { throw FilmPlaybackError.invalidResponse }
        var result: [FilmPlaybackSegment] = []
        for row in rows {
            let fields = try row.filmRequiredObject()
            guard let kind = FilmPlaybackSegment.Kind(rawValue: try fields.filmString("kind")) else {
                throw FilmPlaybackError.invalidResponse
            }
            let start = try fields.filmNumber("start"), end = try fields.filmNumber("end")
            guard end > start, chapters.contains(where: { $0.start == start && $0.end == end }) else {
                throw FilmPlaybackError.invalidResponse
            }
            let segment = FilmPlaybackSegment(kind: kind, start: start, end: end)
            guard !result.contains(segment) else { throw FilmPlaybackError.invalidResponse }
            result.append(segment)
        }
        return result
    }
}
