import Foundation
import CryptoKit
import MeowRuntime
import MeowStorage

/// Typed account rows are the credential authority. This cache holds only online
/// display outcomes, bound to the exact native record, and is never persisted.
actor PanSettingsStore {
    private struct Verified {
        let signature: Data
        let account: PanAccount
    }
    private let repository: FilmSettingsRepository
    private var verified: [PanProviderID: Verified] = [:]

    init(repository: FilmSettingsRepository) { self.repository = repository }

    func accounts() async throws -> [PanAccount] {
        let byProvider = try await readMap()
        return PanProviderID.allCases.map { id in
            let record = byProvider[id.rawValue]
            let account = Self.snapshot(record, id)
            let sig = Self.signature(record, id)
            guard let prior = verified[id], prior.signature == sig else {
                verified[id] = nil
                return account
            }
            return prior.account
        }
    }

    func editableCredentials(for provider: PanProviderID) async throws -> [String: String] {
        let record = try await readMap()[provider.rawValue]
        let definition = PanProvider.all.first { $0.id == provider }!
        return Dictionary(uniqueKeysWithValues: definition.credentialFields.compactMap { field in
            guard let value = Self.fieldValue(record, field)?.stringValue else { return nil }
            return (field.rawValue, value)
        })
    }

    func replace(_ provider: PanProviderID, credentials: RuntimeValue) async throws -> PanAccount {
        guard let supplied = credentials.objectValue else { throw RuntimeHTTPError.remote("INVALID_REQUEST") }
        guard let definition = PanProvider.all.first(where: { $0.id == provider }) else {
            throw RuntimeHTTPError.remote("INVALID_REQUEST")
        }
        let fields = definition.credentialFields
        let allowed = Set(fields.map(\.rawValue))
        guard supplied.keys.allSatisfy(allowed.contains) else { throw RuntimeHTTPError.remote("INVALID_REQUEST") }
        let filtered = RuntimeValue.object(RuntimeObject(uniqueKeysWithValues: fields.compactMap { field in
            supplied[field.rawValue].map { (field.rawValue, $0) }
        }))
        try Self.validateCredentials(provider, filtered)
        let cookie = allowed.contains("cookie") ? supplied["cookie"]?.stringValue : nil
        let username = allowed.contains("username") ? supplied["username"]?.stringValue : nil
        let password = allowed.contains("password") ? supplied["password"]?.stringValue : nil
        let authorization = allowed.contains("authorization") ? supplied["authorization"]?.stringValue : nil
        let refreshedAtMs = allowed.contains("refreshedAt") ? supplied["refreshedAt"]?.panInteger : nil
        let updated: [FilmPanAccountRecord]
        do {
            let expected = try await repository.readPanRevisions(provider: provider.rawValue)
            updated = try await repository.replacePan(
                provider: provider.rawValue,
                expectedAccountRevision: expected.accountRevision,
                expectedRowRevision: expected.rowRevision,
                cookie: cookie,
                username: username,
                password: password,
                authorization: authorization,
                refreshedAtMs: refreshedAtMs,
                notify: false
            ).accounts
        } catch { throw Self.storageError(error) }
        let record = updated.first { $0.provider == provider.rawValue }
        return Self.snapshot(record, provider)
    }

    func signature(_ provider: PanProviderID) async throws -> Data {
        let byProvider = try await readMap()
        return Self.signature(byProvider[provider.rawValue], provider)
    }

    /// The runtime's success is not sufficient: its credential CAS must already
    /// be visible in these same rows, at the receipt's revision and fields.
    func accept(_ account: PanAccount) async throws -> PanAccount {
        if let error = account.errorCode { throw RuntimeHTTPError.remote(error.rawValue) }
        guard let fields = account.fields else { throw PanAccountError.unconfirmed }
        let byProvider = try await readMap()
        let record = byProvider[account.provider.rawValue]
        let current = Self.snapshot(record, account.provider)
        guard current.revision == account.revision else { throw RuntimeHTTPError.remote("STALE_ACCOUNT") }
        guard current.configured == account.configured, let currentFields = current.fields,
              Set(currentFields) == Set(fields) else {
            throw PanAccountError.unconfirmed
        }
        let signature = Self.signature(record, account.provider)
        verified[account.provider] = Verified(signature: signature, account: account)
        return account
    }

    func expire(_ provider: PanProviderID, expected: Data) async throws {
        let byProvider = try await readMap()
        let record = byProvider[provider.rawValue]
        guard Self.signature(record, provider) == expected else { throw RuntimeHTTPError.remote("STALE_ACCOUNT") }
        let current = Self.snapshot(record, provider)
        guard current.configured == true, let revision = current.revision, let fields = current.fields else { return }
        let account = PanAccount(provider: provider, revision: revision, fields: fields, status: .expired)
        verified[provider] = Verified(signature: expected, account: account)
    }

    private func readMap() async throws -> [String: FilmPanAccountRecord] {
        do {
            let accounts = try await repository.readPanAccounts().accounts
            return Dictionary(uniqueKeysWithValues: accounts.map { ($0.provider, $0) })
        } catch { throw Self.storageError(error) }
    }

    private static func storageError(_ error: Error) -> Error {
        if let error = error as? SQLiteStorageError {
            switch error {
            case .conflict: return PanAccountError.storageConflict
            case .invalidSchema, .corrupt, .invalidValue: return PanAccountError.corruptStorage
            case .closed: return PanAccountError.storageClosed
            default: return PanAccountError.storageFailed
            }
        }
        guard let error = error as? FilmSettingsStorageError else { return error }
        switch error {
        case .conflict: return PanAccountError.storageConflict
        case .invalidData, .corruptStorage: return PanAccountError.corruptStorage
        case .invalidPanCredentials: return PanAccountError.invalidCredentials
        case .closed: return PanAccountError.storageClosed
        case .storageFailure: return PanAccountError.storageFailed
        }
    }

    public static func validateCredentials(_ provider: PanProviderID, _ credentials: RuntimeValue) throws {
        guard let fields = credentials.objectValue else { throw PanAccountError.invalidCredentials }
        guard let definition = PanProvider.all.first(where: { $0.id == provider }) else {
            throw RuntimeHTTPError.remote("INVALID_REQUEST")
        }
        let allowed = definition.credentialFields
        for (name, value) in fields {
            guard let field = allowed.first(where: { $0.rawValue == name }) else {
                throw RuntimeHTTPError.remote("INVALID_REQUEST")
            }
            if field.isNumber {
                guard value.panInteger != nil else { throw PanAccountError.invalidCredentials }
            } else {
                guard let text = value.stringValue, !text.utf8.contains(0),
                      field == .password || !text.utf8.contains(where: { $0 == 13 || $0 == 10 }) else {
                    throw PanAccountError.invalidCredentials
                }
            }
        }
    }

    private static func fieldValue(_ record: FilmPanAccountRecord?, _ field: PanCredentialField) -> RuntimeValue? {
        guard let record else { return nil }
        switch field {
        case .cookie: return record.cookie.map(RuntimeValue.string)
        case .username: return record.username.map(RuntimeValue.string)
        case .password: return record.password.map(RuntimeValue.string)
        case .authorization: return record.authorization.map(RuntimeValue.string)
        case .refreshedAt: return record.refreshedAtMs.map { .number(Double($0)) }
        }
    }

    static func snapshot(_ record: FilmPanAccountRecord?, _ provider: PanProviderID) -> PanAccount {
        let allowed = PanProvider.all.first { $0.id == provider }!.credentialFields
        let fields = allowed.compactMap { field -> String? in
            guard let val = fieldValue(record, field) else { return nil }
            if let text = val.stringValue { return (field == .password ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)).isEmpty ? nil : field.rawValue }
            return (val.panInteger ?? 0) > 0 ? field.rawValue : nil
        }.sorted()
        return PanAccount(provider: provider, revision: record?.accountRevision ?? 0,
                          fields: fields, status: fields.isEmpty ? .signedOut : .unverified)
    }

    /// Binds the cached online outcome to the account identity rather than its
    /// credential bytes: Node rotates cookies/tokens under the same
    /// `accountRevision`, and that must not demote a verified `signedIn` account.
    private static func signature(_ record: FilmPanAccountRecord?, _ provider: PanProviderID) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data(provider.rawValue.utf8))
        var rev = (record?.accountRevision ?? 0).littleEndian
        withUnsafeBytes(of: &rev) { hasher.update(bufferPointer: $0) }
        let configured = snapshot(record, provider).configured == true
        hasher.update(data: Data([configured ? UInt8(1) : UInt8(0)]))
        return Data(hasher.finalize())
    }
}
