import Foundation
import MeowRuntime

/// Borrows the App's HTTP client for execution and actual installation status.
public struct CatScriptTransport: Sendable {
    private static let probeTimeout: TimeInterval = 180
    private let request: @Sendable (String, RuntimeValue) async throws -> RuntimeValue

    public init(connectionProvider: @escaping @Sendable () async throws -> RuntimeHTTPClient) {
        request = { operation, parameters in
            try await runtimeRead(idempotent: ["probe", "sources.list", "status"].contains(operation)) {
                let client = try await connectionProvider()
                let timeout: RuntimeCallTimeout = operation == "probe" ? .seconds(Self.probeTimeout) : .standard
                return try await client.call(module: .cat, operation: operation, parameters: parameters, timeout: timeout)
            }
        }
    }

    func call(_ operation: String, _ params: [String: RuntimeValue] = [:]) async throws -> RuntimeValue {
        try await perform { try await request(operation, .object(RuntimeObject(params))) }
    }

    private func perform(_ operation: () async throws -> RuntimeValue) async throws -> RuntimeValue {
        try Task.checkCancellation()
        do {
            let result = try await operation()
            try Task.checkCancellation()
            return result
        } catch let error as RuntimeHTTPError {
            switch error {
            case .cancelled: throw CancellationError()
            case .timeout: throw FilmSourceError(code: "TIMEOUT")
            case .closed: throw FilmSourceError(code: "HOST_CLOSED")
            case .connectionFailed(let code):
                throw FilmSourceError(code: "RUNTIME_CONNECTION_FAILED", message: "本地运行器连接中断（错误码 \(code)）")
            case .invalidRequest: throw FilmSourceError(code: "INVALID_ARGUMENT")
            case .invalidResponse: throw FilmSourceError(code: "INVALID_RESPONSE")
            case .remote(let code):
                if code == "CANCELLED" { throw CancellationError() }
                throw FilmSourceError(code: code)
            }
        } catch let error as RuntimeLaunchError {
            throw FilmSourceError(code: "RUNTIME_LAUNCH_FAILED", message: error.localizedDescription)
        }
    }
}

/// Delegates cat source probing to the shared Node owner (`cat.script.probe`).
struct FilmSourceProbe {
    private static let validResults: Set<String> = ["valid", "search_error", "category_error", "invalid", "skipped"]
    private static let staleCancellationCodes: Set<String> = [
        "CANCELLED", "STALE_SESSION", "DISABLED", "STARTING",
    ]

    let transport: CatScriptTransport
    let cat: FilmCatSource
    let site: FilmVideoSource

    init(transport: CatScriptTransport, cat: FilmCatSource, site: FilmVideoSource) {
        self.transport = transport; self.cat = cat; self.site = site
    }

    func run() async throws -> FilmSourceDetection {
        try Task.checkCancellation()
        let response: RuntimeValue
        do {
            response = try await transport.call("probe", [
                "installationId": .string(cat.installationId),
                "generation": .number(Double(cat.generation)),
                "siteId": .string(site.key.siteKey),
                "siteName": .string(site.name),
                "siteApi": .string(site.api),
                "actions": .array(site.actions.map(RuntimeValue.string)),
            ])
        } catch let error as FilmSourceError where Self.staleCancellationCodes.contains(error.code) {
            throw CancellationError()
        }
        try Task.checkCancellation()
        return try Self.decode(response)
    }

    private static func decode(_ value: RuntimeValue) throws -> FilmSourceDetection {
        guard case .object(let fields) = value,
              let result = fields["result"]?.filmText, validResults.contains(result),
              let checkedAt = fields["checkedAt"]?.filmInteger,
              case .bool(let playbackResolved)? = fields["playbackResolved"],
              let rawSteps = fields["steps"]?.filmArray else {
            throw FilmSourceError(code: "INVALID_RESPONSE")
        }
        let steps: [FilmSourceProbeStep] = try rawSteps.map { entry in
            guard case .object(let step) = entry,
                  let operation = step["operation"]?.filmText, !operation.isEmpty,
                  let status = step["status"]?.filmText, !status.isEmpty else {
                throw FilmSourceError(code: "INVALID_RESPONSE")
            }
            let reason: String?
            if let rawReason = step["reason"], rawReason != .null {
                guard let text = rawReason.filmText else { throw FilmSourceError(code: "INVALID_RESPONSE") }
                reason = text
            } else {
                reason = nil
            }
            return FilmSourceProbeStep(operation, status, reason)
        }
        return FilmSourceDetection(
            result: result,
            checkedAt: Int64(checkedAt),
            playbackResolved: playbackResolved,
            steps: steps
        )
    }
}
