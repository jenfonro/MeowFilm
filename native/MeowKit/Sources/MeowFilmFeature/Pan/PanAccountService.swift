import Foundation
import MeowContracts
import MeowDebug
import MeowRuntime

public enum PanLoginProgress: String, Sendable, Equatable {
    case pending, scanned, confirmed, expired, cancelled
    public var title: String {
        switch self {
        case .pending: return "等待扫码"
        case .scanned: return "已扫码，等待确认"
        case .confirmed: return "已确认"
        case .expired: return "二维码已过期"
        case .cancelled: return "登录已取消"
        }
    }
}

public struct PanLoginChallenge: Equatable, Sendable {
    public enum Payload: Equatable, Sendable { case url(String), image(Data, mediaType: String) }
    public let sessionID: String
    public let provider: PanProviderID
    public let payload: Payload
    public let expiresAt: Date
    init(_ value: RuntimeValue) throws {
        guard let sessionID = value["sessionId"].stringValue, !sessionID.isEmpty,
              let provider = value["provider"].stringValue.flatMap(PanProviderID.init(rawValue:)),
              value["status"] == .string("pending"),
              let expiresAt = value["expiresAt"].panInteger,
              let challenge = value.objectValue?["challenge"],
              let type = challenge["type"].stringValue,
              let url = challenge["url"].stringValue else { throw PanAccountError.invalidResponse }
        self.sessionID = sessionID; self.provider = provider
        self.expiresAt = Date(timeIntervalSince1970: Double(expiresAt) / 1000)
        switch type {
        case "url":
            guard !url.isEmpty else { throw PanAccountError.invalidQRCode }
            payload = .url(url)
        case "image":
            guard let comma = url.firstIndex(of: ",") else { throw PanAccountError.invalidQRCode }
            let header = String(url[..<comma]), suffix = ";base64"
            guard header.hasPrefix("data:image/"), header.hasSuffix(suffix),
                  let data = Data(base64Encoded: String(url[url.index(after: comma)...])), !data.isEmpty else {
                throw PanAccountError.invalidQRCode
            }
            payload = .image(data, mediaType: String(header.dropFirst(5).dropLast(suffix.count)))
        default: throw PanAccountError.invalidQRCode
        }
    }
}

public struct PanLoginReceipt: Sendable {
    public let sessionID: String
    public let progress: PanLoginProgress
    public let account: PanAccount?
    init(_ value: RuntimeValue) throws {
        guard let fields = value.objectValue,
              let id = fields["sessionId"]?.stringValue,
              let progress = fields["status"]?.stringValue.flatMap(PanLoginProgress.init(rawValue:)) else {
            throw PanAccountError.invalidResponse
        }
        sessionID = id; self.progress = progress
        account = try fields["account"].map(PanAccount.init)
        if let error = account?.errorCode { throw RuntimeHTTPError.remote(error.rawValue) }
        if progress == .confirmed, account?.status != .signedIn { throw PanAccountError.unconfirmed }
    }
}

public struct PanAccountMutationReceipt: Sendable {
    public let account: PanAccount
    public let runtimeDelivery: RuntimeSettingsDelivery
    public init(account: PanAccount, runtimeDelivery: RuntimeSettingsDelivery) {
        self.account = account; self.runtimeDelivery = runtimeDelivery
    }
}

/// Local settings never borrow the runtime. Only upstream operations use its
/// HTTP connection; newly acquired credentials return through the native CAS.
public struct PanAccountService: Sendable {
    private let request: @Sendable (String, RuntimeValue, RuntimeCallTimeout) async throws -> RuntimeValue
    private let settings: PanSettingsStore
    private let notifySettingsChanged: @Sendable (RuntimeSettingsChange) async -> RuntimeSettingsDelivery
    public init(settingsRepository: FilmSettingsRepository,
                connection: @escaping @Sendable () async throws -> RuntimeHTTPClient,
                notifySettingsChanged: @escaping @Sendable (RuntimeSettingsChange) async -> RuntimeSettingsDelivery = { _ in .runtimeNotStarted }) {
        settings = PanSettingsStore(repository: settingsRepository)
        self.notifySettingsChanged = notifySettingsChanged
        request = { operation, parameters, timeout in
            do {
                return try await runtimeRead(idempotent: operation == "refresh") {
                    let client = try await connection()
                    return try await client.call(module: .pan, operation: operation, parameters: parameters, timeout: timeout)
                }
            } catch let error as RuntimeHTTPError where error.disconnected &&
                        (operation == "login.start" || operation == "login.poll") {
                // Confirm recovery without replaying a challenge against another binding.
                _ = try await connection()
                throw PanAccountError.challengeExpired
            }
        }
    }
    public static func validateCredentials(_ provider: PanProviderID, _ credentials: RuntimeValue) throws {
        try PanSettingsStore.validateCredentials(provider, credentials)
    }
    public func providers() -> [PanProvider] { PanProvider.all }
    public func accounts() async throws -> [PanAccount] { try await settings.accounts() }
    public func editableCredentials(for provider: PanProviderID) async throws -> [String: String] {
        try await settings.editableCredentials(for: provider)
    }
    public func replace(_ provider: PanProviderID, credentials: RuntimeValue) async throws -> PanAccountMutationReceipt {
        let account = try await settings.replace(provider, credentials: credentials)
        let delivery = await notifySettingsChanged(.panAccounts(providers: [provider.rawValue]))
        return PanAccountMutationReceipt(account: account, runtimeDelivery: delivery)
    }
    public func clear(_ provider: PanProviderID) async throws -> PanAccountMutationReceipt {
        let account = try await settings.replace(provider, credentials: .object([:]))
        let delivery = await notifySettingsChanged(.panAccounts(providers: [provider.rawValue]))
        return PanAccountMutationReceipt(account: account, runtimeDelivery: delivery)
    }
    public func refresh(_ provider: PanProviderID) async throws -> PanAccount {
        let before = try await settings.signature(provider)
        do {
            let value = try await request("refresh", input(provider), .standard)
            guard value["refreshed"] == .bool(true), let state = value.objectValue?["account"] else {
                throw PanAccountError.invalidResponse
            }
            return try await settings.accept(account(state, provider: provider))
        } catch {
            if panAuthenticationFailed(error) {
                do { try await settings.expire(provider, expected: before) }
                catch {
                    DebugRuntime.logError(.storage, sub: "pan", event: "refresh.expire.error", error: error,
                                          data: .object(["provider": .string(provider.rawValue)]))
                }
            }
            throw error
        }
    }
    public func start(_ provider: PanProviderID) async throws -> PanLoginChallenge {
        let value = try await request("login.start", input(provider), .standard)
        do {
            let challenge = try PanLoginChallenge(value)
            guard challenge.provider == provider else { throw PanAccountError.invalidResponse }
            return challenge
        } catch {
            if let id = value["sessionId"].stringValue {
                do { try await cancel(id) }
                catch {
                    DebugRuntime.logError(.storage, sub: "pan", event: "login.start.cancel.error", error: error)
                }
            }
            throw error
        }
    }
    public func poll(_ id: String, provider: PanProviderID) async throws -> PanLoginReceipt {
        // Baidu's /channel/unicast long-poll holds for up to 40s in Node; extend the RPC budget to 45s.
        let value = try await request("login.poll", session(id), provider == .baidu ? .seconds(45) : .standard)
        let receipt = try PanLoginReceipt(value)
        guard receipt.sessionID == id, receipt.account.map({ $0.provider == provider }) ?? true else {
            throw PanAccountError.invalidResponse
        }
        if receipt.progress == .confirmed, let account = receipt.account { _ = try await settings.accept(account) }
        return receipt
    }
    public func cancel(_ id: String) async throws { _ = try await request("login.cancel", session(id), .standard) }
    private func input(_ provider: PanProviderID) -> RuntimeValue { .object(["provider": .string(provider.rawValue)]) }
    private func session(_ id: String) -> RuntimeValue { .object(["sessionId": .string(id)]) }
    private func account(_ value: RuntimeValue, provider: PanProviderID) throws -> PanAccount {
        let account = try PanAccount(value)
        guard account.provider == provider else { throw PanAccountError.invalidResponse }
        return account
    }
}
