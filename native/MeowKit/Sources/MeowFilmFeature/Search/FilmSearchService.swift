import Foundation
import MeowRuntime
#if os(iOS) || os(macOS)
import MeowDebug

/// Owns consumer admission and display lifetimes; the borrowed Node runtime owns
/// live video sources, search sessions, rules and all content/cache state.
@MainActor
public final class FilmSearchService {
    let transport: FilmSearchTransport
    private(set) var currentSourceSignature: String?
    private var current: FilmSearchSession?
    private final class WeakSession {
        weak var value: FilmSearchSession?
        init(_ value: FilmSearchSession) { self.value = value }
    }
    private var sessions: [WeakSession] = []
    private var retirements: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var closed = false
    private var closing: Task<Void, Never>?
    private var sourceObservation: Task<Void, Never>?

    public init(transport: FilmSearchTransport) {
        self.transport = transport
    }

    public convenience init(sources: FilmSourceService,
                            connection: @escaping @Sendable () async throws -> RuntimeHTTPClient) {
        self.init(sources: sources, transport: FilmSearchTransport(connection: connection))
    }

    convenience init(sources: FilmSourceService, transport: FilmSearchTransport) {
        self.init(transport: transport)
        sourceObservation = Task { [weak self] in
            for await _ in await sources.snapshots() {
                guard !Task.isCancelled else { return }
                let snapshot = await sources.snapshot
                guard !Task.isCancelled else { return }
                self?.sourcesChanged(snapshot)
            }
        }
    }

    nonisolated static func signature(for snapshot: FilmSourceSnapshot) -> String {
        snapshot.videos
            .sorted { $0.order < $1.order }
            .compactMap { source -> String? in
                guard !source.isBuiltin, source.options.enabled, source.options.searchEnabled, source.actions.contains("search"),
                      let cat = snapshot.cats.first(where: { $0.installationId == source.key.installationId }),
                      cat.enabled && cat.state == "ready" && cat.generation > 0 else { return nil }
                return "\(cat.installationId):\(cat.generation):\(source.key.siteKey):\(source.order)"
            }
            .joined(separator: "|")
    }

    private func sourcesChanged(_ snapshot: FilmSourceSnapshot) {
        let sig = Self.signature(for: snapshot)
        currentSourceSignature = sig
        let stale = sessions.compactMap(\.value).filter { $0.hasDifferentSources(sig) }
        if !stale.isEmpty {
            DebugRuntime.log(.search, sub: "service", event: "sources.changed", level: .debug,
                             data: .object(["releasedCount": .int(stale.count)]))
        }
        for session in stale { session.configurationChanged(signature: sig) }
    }

    // ECMAScript whitespace (not U+0085) and Unicode 15.0 Cf, as in normalizeWorkKey.
    private nonisolated static let queryWhitespace = CharacterSet(
        charactersIn: "\u{9}\u{a}\u{b}\u{c}\u{d} \u{a0}\u{1680}" +
            "\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200a}" +
            "\u{2028}\u{2029}\u{202f}\u{205f}\u{3000}\u{feff}"
    )

    private nonisolated static func isQueryFormat(_ value: UInt32) -> Bool {
        switch value {
        case 0xad, 0x600...0x605, 0x61c, 0x6dd, 0x70f, 0x890...0x891, 0x8e2, 0x180e,
             0x200b...0x200f, 0x202a...0x202e, 0x2060...0x2064, 0x2066...0x206f, 0xfeff,
             0xfff9...0xfffb, 0x110bd, 0x110cd, 0x13430...0x1343f, 0x1bca0...0x1bca3,
             0x1d173...0x1d17a, 0xe0001, 0xe0020...0xe007f: return true
        default: return false
        }
    }

    nonisolated static func queryKey(_ query: String) -> String {
        let normalized = query.precomposedStringWithCompatibilityMapping.lowercased()
        let separators = CharacterSet(charactersIn: #".-_,，:：;；!！?？·•/\|《》「」『』【】()（）[]{}"#)
        let key = normalized.unicodeScalars.filter {
            !isQueryFormat($0.value) && !queryWhitespace.contains($0) && !separators.contains($0)
        }
        return key.isEmpty ? normalized : String(String.UnicodeScalarView(key))
    }

    public func session(for keyword: String, reusing retained: FilmSearchSession? = nil) throws -> FilmSearchSession {
        guard !closed else { throw FilmSearchError.closed }
        let query = keyword.trimmingCharacters(in: Self.queryWhitespace)
        let key = Self.queryKey(query)
        let previous = ([retained, current].compactMap { $0 } + sessions.compactMap(\.value)).first { candidate in
            candidate.belongs(to: self) && (candidate.snapshot.queryKey == key || candidate.snapshot.query == query)
        }
        let reusable = previous.flatMap { candidate in
            !candidate.invalidated && (currentSourceSignature.map { !candidate.hasDifferentSources($0) } ?? true) ? candidate : nil
        }
        let session = reusable ?? FilmSearchSession(query: query, service: self, presentation: previous?.snapshot)
        sessions.removeAll { $0.value == nil }
        if reusable == nil { sessions.append(WeakSession(session)) }
        else { session.display(query) }
        if current !== session {
            current?.cancel()
            current = session
        }
        return session
    }

    func ownsWork(for session: FilmSearchSession) -> Bool { !closed && current === session }

    public func runtimeDidBecomeAvailable() {
        guard !closed else { return }
        current?.runtimeDidBecomeAvailable()
    }

    public var hasActiveBackgroundWork: Bool {
        sessions.compactMap(\.value).contains(where: \.hasActiveWork)
    }

    public func waitForBackgroundWorkSettlement() async {
        let active = sessions.compactMap(\.value).filter(\.hasActiveWork)
        for session in active { await session.drain() }
    }

    public func pauseForBackgroundExpiration() {
        for session in sessions.compactMap(\.value) where session.hasActiveWork {
            session.pauseForBackgroundExpiration()
        }
    }

    public func applicationWillEnterForeground() {
        for session in sessions.compactMap(\.value) { session.applicationWillEnterForeground() }
    }

    /// Accepted settings changes revoke old queries without starting a new one.
    public func metadataSettingsChanged() {
        guard !closed else { return }
        let active = sessions.compactMap(\.value)
        if !active.isEmpty {
            DebugRuntime.log(.search, sub: "service", event: "metadata.changed", level: .debug,
                             data: .object(["releasedCount": .int(active.count)]))
        }
        for session in active { session.configurationChanged(signature: currentSourceSignature) }
    }

    func release(_ session: FilmSearchSession) {
        if current === session { current = nil }
        let release = session.release()
        let id = ObjectIdentifier(session)
        retirements[id] = Task { [weak self] in
            await release.value
            self?.retirements[id] = nil
        }
    }

    public func close() async {
        if let closing { await closing.value; return }
        closed = true
        sourceObservation?.cancel()
        let sourceObservation = sourceObservation
        let accepted = sessions.compactMap(\.value).map { $0.release() }
        let retired = Array(retirements.values)
        let task = Task {
            await sourceObservation?.value
            for task in accepted { await task.value }
            for task in retired { await task.value }
        }
        closing = task
        await task.value
        current = nil; sessions.removeAll(); retirements.removeAll()
    }

    nonisolated deinit {
        MainActor.assumeIsolated {
            self.sourceObservation?.cancel()
            for session in self.sessions.compactMap(\.value) { _ = session.release() }
        }
    }
}
#endif

/// One borrowed runtime epoch for requests, observation and final release.
public struct FilmSearchTransport: Sendable {
    private let request: @Sendable (String, RuntimeValue) async throws -> RuntimeValue
    private let observation: @Sendable (
        UUID, Int64, @escaping @Sendable (FilmSearchSnapshot) async throws -> Void
    ) async throws -> Void
    private let connectionProvider: @Sendable () async throws -> RuntimeHTTPClient
    let producer: @Sendable () async throws -> RuntimeHTTPClient?
    let borrowedProducer: @Sendable () async -> RuntimeHTTPClient?

    public init(connection: @escaping @Sendable () async throws -> RuntimeHTTPClient) {
        connectionProvider = connection
        let transport = FilmPlaybackTransport(connectionProvider: connection)
        producer = transport.producer
        borrowedProducer = transport.borrowedProducer
        request = { try await transport.call($0, parameters: $1) }
        observation = { id, after, receive in
            guard let client = try await transport.producer() else { throw FilmSearchError.unavailable }
            let events = try client.events(moduleID: "film", sessionID: id, after: after)
            do {
                for try await value in events { try await receive(FilmSearchSnapshot(value: value)) }
                await events.cancel()
                throw FilmSearchError.observationClosed
            } catch {
                await events.cancel()
                throw error
            }
        }
    }

    func renewed() -> Self {
        Self(connection: connectionProvider)
    }

    func call(_ operation: String, _ fields: RuntimeObject = [:]) async throws -> RuntimeValue {
        try Task.checkCancellation()
        return try await request(operation, .object(fields))
    }

    func snapshots(sessionID: UUID, after: Int64,
                   receive: @escaping @Sendable (FilmSearchSnapshot) async throws -> Void) async throws {
        try await observation(sessionID, after, receive)
        throw FilmSearchError.observationClosed
    }
}
