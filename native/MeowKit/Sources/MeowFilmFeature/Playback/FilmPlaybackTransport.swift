import Foundation
import MeowRuntime
import MeowContracts
import MeowPlayback

/// Borrows one trusted App runtime. Neither a request nor observation owns close().
public struct FilmPlaybackTransport: Sendable {
    public typealias RuntimeClosure = @Sendable () async throws -> Void
    private let request: @Sendable (String, RuntimeValue) async throws -> RuntimeValue
    private let observation: @Sendable (
        UUID, Int64, @escaping @Sendable (FilmPlaybackSnapshot) async throws -> Void
    ) async throws -> Void
    let runtimeClosure: RuntimeClosure?
    let producer: @Sendable () async throws -> RuntimeHTTPClient?
    let borrowedProducer: @Sendable () async -> RuntimeHTTPClient?
    private let renewConnection: @Sendable () async -> Void

    public init(connectionProvider: @escaping @Sendable () async throws -> RuntimeHTTPClient,
                pinConnection: Bool = true) {
        let connection = FilmPlaybackConnection(provider: connectionProvider, pinned: pinConnection)
        renewConnection = { await connection.renew() }
        producer = { try await connection.client() }
        borrowedProducer = { await connection.currentBorrowed() }
        request = { operation, parameters in
            try await runtimeRead(idempotent: ["session.snapshot", "search.snapshot", "play.danmaku", "data.metadata.entry", "library.get", "history.get", "rules.group.preview", "rules.preview"].contains(operation)) {
                let client = try await connection.client()
                let timeout: RuntimeCallTimeout = switch operation {
                case "play.resolve", "play.prefetch": .seconds(75)
                case "session.command", "play.block", "session.open", "browse.inspect": .seconds(45)
                default: .standard
                }
                return try await client.call(module: .film, operation: operation, parameters: parameters, timeout: timeout)
            }
        }
        observation = { sessionID, after, receive in
            let client = try await connection.client()
            let events = try client.events(moduleID: "film", sessionID: sessionID, after: after)
            do {
                for try await value in events { try await receive(FilmPlaybackSnapshot(value: value)) }
                await events.cancel()
                throw FilmPlaybackError(code: "OBSERVATION_CLOSED")
            } catch {
                await events.cancel()
                throw error
            }
        }
        runtimeClosure = {
            let client = try await connection.observedClient()
            try await client.waitUntilClosed()
        }
    }

    func call(_ operation: String, parameters: RuntimeValue = .object([:])) async throws -> RuntimeValue {
        try await perform { try await request(operation, parameters) }
    }

    @discardableResult
    func upstreamActivated(sessionID: UUID, occurrenceID: String) async throws -> FilmPlaybackSnapshot {
        let value = try await call("session.command", parameters: .object([
            "sessionId": .string(sessionID.uuidString.lowercased()),
            "action": .string("upstream.activated"),
            "occurrenceId": .string(occurrenceID),
        ]))
        let snapshot = try FilmPlaybackSnapshot(value: value)
        guard snapshot.sessionID == sessionID else { throw FilmPlaybackError.invalidResponse }
        return snapshot
    }

    func invalidateRoute(sessionID: UUID, routeKey: String) async throws {
        _ = try await call("session.command", parameters: .object([
            "sessionId": .string(sessionID.uuidString.lowercased()),
            "action": .string("route.invalidate"),
            "routeKey": .string(routeKey),
        ]))
    }


    /// Called only after the previous executor and native media have drained.
    /// Release/feedback calls stay pinned until that boundary.
    public func renew() async { await renewConnection() }

    func snapshots(sessionID: UUID, after: Int64,
                   receive: @escaping @Sendable (FilmPlaybackSnapshot) async throws -> Void) async throws {
        try await perform {
            try await observation(sessionID, after, receive)
            throw FilmPlaybackError(code: "OBSERVATION_CLOSED")
        }
    }

    private func perform<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        do { return try await operation() }
        catch { throw FilmPlaybackError.from(error) }
    }
}

/// A pinned session shares its live client, but cannot reuse a revoked connection.
private actor FilmPlaybackConnection {
    private let provider: @Sendable () async throws -> RuntimeHTTPClient
    private let pinned: Bool
    private var borrowed: RuntimeHTTPClient?

    init(provider: @escaping @Sendable () async throws -> RuntimeHTTPClient, pinned: Bool) {
        self.provider = provider
        self.pinned = pinned
    }

    func client() async throws -> RuntimeHTTPClient {
        if let borrowed {
            if !borrowed.isClosed { return borrowed }
            self.borrowed = nil
        }
        let client = try await provider()
        if let borrowed, !borrowed.isClosed { return borrowed }
        borrowed = client
        return client
    }

    func observedClient() async throws -> RuntimeHTTPClient {
        if pinned, let borrowed { return borrowed }
        return try await client()
    }

    func currentBorrowed() -> RuntimeHTTPClient? { borrowed }
    func renew() { borrowed = nil }
}

extension FilmPlaybackError {
    public static func isCancelled(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let playback = error as? FilmPlaybackError,
           playback.code == "CANCELLED" || playback.code == "MEDIA_CANCELLED" { return true }
        if let http = error as? RuntimeHTTPError,
           http == .cancelled || http == .remote("CANCELLED") || http == .remote("MEDIA_CANCELLED") { return true }
        if let videoError = error as? PlaybackVideoError, videoError == .cancelled || videoError == .staleAttempt { return true }
        return false
    }
    public static func from(_ error: Error, defaultCode: String = "FAILED") -> FilmPlaybackError {
        if let error = error as? FilmPlaybackError { return error }
        if let error = error as? RuntimeHTTPError {
            switch error {
            case .closed: return .closed
            case .connectionFailed: return .init(code: "RUNTIME_CONNECTION_FAILED", detail: error.localizedDescription)
            case .cancelled: return .init(code: "CANCELLED")
            case .timeout: return .init(code: "TIMEOUT")
            case .invalidRequest: return .init(code: "INVALID_REQUEST")
            case .invalidResponse: return .invalidResponse
            case .remote(let code): return .init(code: code)
            }
        }
        if let error = error as? RuntimeLaunchError {
            return .init(code: "RUNTIME_LAUNCH_FAILED", detail: error.localizedDescription)
        }
        if let error = error as? FilmSettingsStorageError {
            switch error {
            case .invalidData: return .init(code: "INVALID_DATA", detail: error.localizedDescription)
            case .invalidPanCredentials: return .init(code: "INVALID_PAN_CREDENTIALS", detail: error.localizedDescription)
            case .conflict: return .init(code: "STORAGE_CONFLICT", detail: error.localizedDescription)
            case .corruptStorage: return .init(code: "CORRUPT_STORAGE", detail: error.localizedDescription)
            case .closed: return .init(code: "STORAGE_CLOSED", detail: error.localizedDescription)
            case .storageFailure: return .init(code: "STORAGE_ERROR", detail: error.localizedDescription)
            }
        }
        if let error = error as? PlaybackVideoError {
            return switch error {
        case .cancelled, .staleAttempt: .init(code: "CANCELLED")
        case .invalidInput: .init(code: "MEDIA_INPUT_INVALID")
        case .inputFailed: .init(code: "MEDIA_READ_FAILED")
        case .unsupportedFormat: .init(code: "MEDIA_FORMAT_UNSUPPORTED")
        case .decodingFailed: .init(code: "MEDIA_DECODING_FAILED")
        case .outputFailed: .init(code: "MEDIA_OUTPUT_FAILED")
        case .seekFailed: .init(code: "MEDIA_SEEK_FAILED")
        case .timedOut: .init(code: "TIMEOUT")
        case .decryptionFailed: .init(code: "MEDIA_DECRYPTION_FAILED")
        case .resourceReleaseFailed: .init(code: "MEDIA_RELEASE_FAILED")
        case .pictureInPictureUnavailable: .init(code: "PICTURE_IN_PICTURE_UNAVAILABLE")
        case .pictureInPictureFailed: .init(code: "PICTURE_IN_PICTURE_FAILED")
        case .urlExpired: .init(code: "MEDIA_URL_EXPIRED", detail: "上游视频已失效")
        }
        }
        if let error = error as? FilmSearchError {
            switch error {
            case .closed: return .closed
            case .observationClosed: return .init(code: "SEARCH_OBSERVATION_CLOSED")
            case .invalidResponse: return .invalidResponse
            case .unavailable: return .init(code: "HOST_UNAVAILABLE")
            }
        }
        if let error = error as? FilmHomeError {
            return .init(code: "HOME_LOAD_FAILED", detail: error.localizedDescription)
        }
        if let error = error as? FilmSourceError { return .init(code: error.code, detail: error.errorDescription) }
        if error is CancellationError { return .init(code: "CANCELLED") }
        return .init(code: defaultCode)
    }
    public static func isStaleSession(_ error: Error) -> Bool { from(error).code == "STALE_SESSION" }
}
